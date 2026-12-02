//
//  StreamShaders.metal
//  StreamKit
//
//  Created by Jiawen Sun on 2026/09/28.
//

#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex VertexOut streamVertex(uint vid [[vertex_id]]) {
    float2 positions[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
    VertexOut out;
    out.position = float4(positions[vid], 0, 1);
    out.uv = float2((positions[vid].x + 1) * 0.5, 1 - (positions[vid].y + 1) * 0.5);
    return out;
}

struct ColorConversion {
    float3x3 matrix;
    float3 offset;
};

fragment float4 streamYUVFragment(VertexOut in [[stage_in]],
                                  texture2d<float> luma [[texture(0)]],
                                  texture2d<float> chroma [[texture(1)]],
                                  constant ColorConversion &conversion [[buffer(0)]]) {
    constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
    float y = luma.sample(linearSampler, in.uv).r;
    float2 cbcr = chroma.sample(linearSampler, in.uv).rg;
    float3 rgb = conversion.matrix * (float3(y, cbcr) - conversion.offset);
    return float4(saturate(rgb), 1);
}

fragment float4 streamRGBFragment(VertexOut in [[stage_in]],
                                  texture2d<float> source [[texture(0)]]) {
    constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
    return float4(source.sample(linearSampler, in.uv).rgb, 1);
}

// 锐化合并版最终渲染：在采样的同时就地做 RCAS（和独立锐化核同一套数学），省掉一整屏的中间纹理往返。
// 目标纹理和源纹理是 1:1 像素（放大/转换后的尺寸 == 输出尺寸），直接按目标像素坐标取邻域
struct RcasParams {
    float stops;
    float width;
    float height;
    float pad;
};

fragment float4 streamRGBRCASFragment(VertexOut in [[stage_in]],
                                      texture2d<float, access::read> source [[texture(0)]],
                                      constant RcasParams &params [[buffer(0)]]) {
    uint2 size = uint2(params.width, params.height);
    float2 coords = in.uv * float2(params.width, params.height);
    uint2 pix = min(uint2(coords), size - 1);
    // 官方邻域记号：b = 上、d = 左、e = 中心、f = 右、h = 下
    float3 b = source.read(uint2(pix.x, pix.y > 0 ? pix.y - 1 : 0)).rgb;
    float3 d = source.read(uint2(pix.x > 0 ? pix.x - 1 : 0, pix.y)).rgb;
    float3 e = source.read(pix).rgb;
    float3 f = source.read(uint2(min(pix.x + 1, size.x - 1), pix.y)).rgb;
    float3 h = source.read(uint2(pix.x, min(pix.y + 1, size.y - 1))).rgb;

    // 亮度 ×2（官方系数 B/2 + (R/2 + G)）
    float bL = b.b * 0.5 + (b.r * 0.5 + b.g);
    float dL = d.b * 0.5 + (d.r * 0.5 + d.g);
    float eL = e.b * 0.5 + (e.r * 0.5 + e.g);
    float fL = f.b * 0.5 + (f.r * 0.5 + f.g);
    float hL = h.b * 0.5 + (h.r * 0.5 + h.g);

    // 压噪：邻域均值与中心的差，按局部范围归一；平坦区的噪声让权重收敛到一半
    float nz = 0.25 * bL + 0.25 * dL + 0.25 * fL + 0.25 * hL - eL;
    float nzRange = max(max(max(bL, dL), max(eL, fL)), hL)
        - min(min(min(bL, dL), min(eL, fL)), hL);
    nz = saturate(abs(nz) / max(nzRange, 1e-4));
    nz = -0.5 * nz + 1.0;

    // 环 min/max（不含中心）
    float3 mn4 = min(min(b, d), min(f, h));
    float3 mx4 = max(max(b, d), max(f, h));

    // 过冲限幅：lobe 不得超过「从中心到本地极值还要走多远」，分母夹住非零，纯黑/纯白邻域不出 NaN
    float hitMinR = min(mn4.r, e.r) / max(4.0 * mx4.r, 1e-4);
    float hitMinG = min(mn4.g, e.g) / max(4.0 * mx4.g, 1e-4);
    float hitMinB = min(mn4.b, e.b) / max(4.0 * mx4.b, 1e-4);
    float hitMaxR = (1.0 - max(mx4.r, e.r)) / min(4.0 * mn4.r - 4.0, -1e-4);
    float hitMaxG = (1.0 - max(mx4.g, e.g)) / min(4.0 * mn4.g - 4.0, -1e-4);
    float hitMaxB = (1.0 - max(mx4.b, e.b)) / min(4.0 * mn4.b - 4.0, -1e-4);
    float lobe = max(
        max(max(-hitMinR, hitMaxR), max(-hitMinG, hitMaxG)),
        max(-hitMinB, hitMaxB)
    );
    // 官方限幅常量 0.25 − 1/16 = 0.1875；stops 转线性（每档减半）
    lobe = max(-0.1875, min(lobe, 0.0)) * exp2(-params.stops);
    lobe *= nz;

    float rcpL = 1.0 / (4.0 * lobe + 1.0);
    float3 sharpened = (lobe * (b + d + h + f) + e) * rcpL;
    // 只锐亮度：把「锐化产生的亮度差」原样加回三个通道，Cb/Cr 数学上零变化。
    // 4:2:0 串流的色度渗漏本来就有，逐通道锐化会把它放大成红/绿彩边
    // （对照作者 Windows 端 XFlow 项目的 2026-11-29 实测：RCAS 在红/灰台阶上把色度改了最多 7 级）
    float sharpenedL = sharpened.b * 0.5 + (sharpened.r * 0.5 + sharpened.g);
    return float4(saturate(e + (sharpenedL - eL) * 0.5), 1);
}

fragment float4 streamToneMapPQFragment(VertexOut in [[stage_in]],
                                        texture2d<float> source [[texture(0)]]) {
    constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
    float3 linear = pow(saturate(source.sample(linearSampler, in.uv).rgb), 2.4);
    float luminance = dot(linear, float3(0.2126, 0.7152, 0.0722));
    float highlight = smoothstep(0.6, 1.0, luminance);
    float3 nits = linear * 203.0 * (1.0 + (600.0 / 203.0 - 1.0) * highlight * highlight);
    const float3x3 toBT2020 = float3x3(float3(0.6274, 0.0691, 0.0164),
                                       float3(0.3293, 0.9195, 0.0880),
                                       float3(0.0433, 0.0114, 0.8956));
    float3 normalized = max(toBT2020 * nits / 10000.0, 0.0);
    const float m1 = 0.1593017578125, m2 = 78.84375, c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875;
    float3 p = pow(normalized, m1);
    return float4(pow((c1 + c2 * p) / (1.0 + c3 * p), m2), 1);
}

// 超分后的锐化：AMD FSR1 的 RCAS 官方数学（亮度单 lobe、过冲限幅、压噪项）。
// 与旧的 CAS 式内核比，RCAS 的三个鲁棒性来源：
// - 自适应权重在亮度上算一次、RGB 共用（逐通道各算会在边缘产生彩色镶边）；
// - lobe 被「到局部极值的距离」硬限幅（hitMin/hitMax），过冲不会越过本地范围（防光晕的关键）；
// - 压噪项 nz 抑制平坦区的高频噪声（H.264 压缩源的块纹）。
// 第四点（本项目加的）：输出阶段只把「锐化产生的亮度差」加回三个通道（luma-only），
// 色度（Cb/Cr）数学上零变化——4:2:0 视频的色度渗漏不会被锐化放大成彩边。
// stops 是「减锐档数」：0 = 最锐，每 +1 锐度减半（CPU 从用户档位映射）。
kernel void streamSharpen(texture2d<float, access::read> source [[texture(0)]],
                          texture2d<float, access::write> destination [[texture(1)]],
                          constant float &stops [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
    uint width = source.get_width();
    uint height = source.get_height();
    if (gid.x >= width || gid.y >= height) {
        return;
    }
    // 官方邻域记号：b = 上、d = 左、e = 中心、f = 右、h = 下
    float3 b = source.read(uint2(gid.x, gid.y > 0 ? gid.y - 1 : 0)).rgb;
    float3 d = source.read(uint2(gid.x > 0 ? gid.x - 1 : 0, gid.y)).rgb;
    float3 e = source.read(gid).rgb;
    float3 f = source.read(uint2(min(gid.x + 1, width - 1), gid.y)).rgb;
    float3 h = source.read(uint2(gid.x, min(gid.y + 1, height - 1))).rgb;

    // 亮度 ×2（官方系数 B/2 + (R/2 + G)）
    float bL = b.b * 0.5 + (b.r * 0.5 + b.g);
    float dL = d.b * 0.5 + (d.r * 0.5 + d.g);
    float eL = e.b * 0.5 + (e.r * 0.5 + e.g);
    float fL = f.b * 0.5 + (f.r * 0.5 + f.g);
    float hL = h.b * 0.5 + (h.r * 0.5 + h.g);

    // 压噪：邻域均值与中心的差，按局部范围归一；平坦区的噪声让权重收敛到一半
    float nz = 0.25 * bL + 0.25 * dL + 0.25 * fL + 0.25 * hL - eL;
    float nzRange = max(max(max(bL, dL), max(eL, fL)), hL)
        - min(min(min(bL, dL), min(eL, fL)), hL);
    nz = saturate(abs(nz) / max(nzRange, 1e-4));
    nz = -0.5 * nz + 1.0;

    // 环 min/max（不含中心）
    float3 mn4 = min(min(b, d), min(f, h));
    float3 mx4 = max(max(b, d), max(f, h));

    // 过冲限幅：lobe 不得超过「从中心到本地极值还要走多远」，分母夹住非零，纯黑/纯白邻域不出 NaN
    float hitMinR = min(mn4.r, e.r) / max(4.0 * mx4.r, 1e-4);
    float hitMinG = min(mn4.g, e.g) / max(4.0 * mx4.g, 1e-4);
    float hitMinB = min(mn4.b, e.b) / max(4.0 * mx4.b, 1e-4);
    float hitMaxR = (1.0 - max(mx4.r, e.r)) / min(4.0 * mn4.r - 4.0, -1e-4);
    float hitMaxG = (1.0 - max(mx4.g, e.g)) / min(4.0 * mn4.g - 4.0, -1e-4);
    float hitMaxB = (1.0 - max(mx4.b, e.b)) / min(4.0 * mn4.b - 4.0, -1e-4);
    float lobe = max(
        max(max(-hitMinR, hitMaxR), max(-hitMinG, hitMaxG)),
        max(-hitMinB, hitMaxB)
    );
    // 官方限幅常量 0.25 − 1/16 = 0.1875；stops 转线性（每档减半）
    lobe = max(-0.1875, min(lobe, 0.0)) * exp2(-stops);
    lobe *= nz;

    float rcpL = 1.0 / (4.0 * lobe + 1.0);
    float3 sharpened = (lobe * (b + d + h + f) + e) * rcpL;
    // 只锐亮度（与 streamRGBRCASFragment 同一套数学，见那边的注释）
    float sharpenedL = sharpened.b * 0.5 + (sharpened.r * 0.5 + sharpened.g);
    destination.write(float4(saturate(e + (sharpenedL - eL) * 0.5), 1), gid);
}

// ---------------------------------------------------------------------------
// 镜头甩动时的中间帧（panMidpoint）：按量到的位移把前一张搬到正中间。
// 位移由 panBlockShift 分块量出，在这里按块中心双线性插值成位移场（位移的定义：这块内容从前一张到后一张挪了多少）。
// 输出位置 x 要的是「现在在 x 的内容」的位移，那块内容在前一张里位于 x - 位移 / 2，所以先按这个位置把位移场再取一次。
// 前一张按「位移的一半」重采样（双线性；只用前一张，不和后一张取平均——两张的位移稍有出入就是重影）。
// 前一张里取不到的边上一条（刚从画面外进来的）改取后一张在 x + 位移 / 2 处的内容，那正是它。
// 取样点被不动的界面挡住时也一样：界面的像素不能当画面搬过来（准星旁边会多出一个错位的影子），改从后一张取。
// 怎么知道被挡住了：前一张的 back 和后一张的 forward 是同一块画面，两张应该对得上；对不上的那一侧，如果周围是连成片的
// 不动像素（panIsOverlay），就是界面挡着。「不动」单独一小块不算：挪动着的画面里常有碰巧一样亮的地方；
// 天空这样本来就没起伏的地方两张又总是对得上、走不到这一步
// 两张在同一位置几乎一样的像素（不动的准星、界面）原样保留，并且连外面一圈一起保留：界面线条的边和背景混色，自己差得不小。
// 哪些像素「不动」先由 panStillMask 算成一张掩码：孤立的一个像素对得上多半是巧合（挪动着的画面里碰巧有两处一样亮），
// 至少要和上下左右某个邻居一起对得上才算。不这样筛的话，纹理多的画面里有几个百分点的像素会被错当成不动的。
// 一个线程管亮度平面上的一个像素，顺带算它左上角对着的那个色度像素（色度的分辨率是亮度的一半）。
// 亮度、色度平面的像素格式不同（一个分量、两个分量），着色器里都按 texture2d<float> 读，用 panPick 取出有的那几个分量。
// ---------------------------------------------------------------------------

struct PanMidpointCB {
    uint2 extent;   // 亮度平面的尺寸
    uint2 grid;     // 位移的分块：列数、行数
    float protect;  // 两张在同一位置差不到这么多（0...1）算不动的像素
    float tolerance;  // 前后两张在同一块画面上差不到这么多（0...1）算对得上
    uint pad;
};

// 位移场在 centre（前一张里的像素中心坐标）处的值
static inline float2 panMove(constant const float2* shifts, float2 centre, uint2 grid, uint2 extent) {
    // 块中心的网格坐标
    float2 cell = centre / float2(extent) * float2(grid) - 0.5;
    int2 lower = clamp(int2(floor(cell)), int2(0), int2(grid) - 2);
    float2 fraction = clamp(cell - float2(lower), 0.0, 1.0);
    float2 top = mix(shifts[lower.y * grid.x + lower.x], shifts[lower.y * grid.x + lower.x + 1], fraction.x);
    float2 bottom =
        mix(shifts[(lower.y + 1) * grid.x + lower.x], shifts[(lower.y + 1) * grid.x + lower.x + 1], fraction.x);
    return mix(top, bottom, fraction.y);
}

// 亮度平面只取亮度，色度平面取 (Cb, Cr)
template <typename T>
static inline T panPick(float4 value);
template <>
inline float panPick<float>(float4 value) { return value.r; }
template <>
inline float2 panPick<float2>(float4 value) { return value.rg; }

// 双线性取样。centre 是像素中心的坐标（像素 i 的中心在 i + 0.5）
template <typename T>
static inline T panSample(texture2d<float> plane, float2 centre, uint2 extent) {
    float2 base = clamp(centre - 0.5, float2(0.0), float2(extent) - 1.0);
    int2 lower = int2(floor(base));
    int2 upper = min(lower + 1, int2(extent) - 1);
    float2 fraction = base - float2(lower);
    // 先沿 x 把上下两行各混一次，再沿 y 把两行混起来
    T left =
        mix(panPick<T>(plane.read(uint2(lower))),
            panPick<T>(plane.read(uint2(int2(upper.x, lower.y)))), fraction.x);
    T right =
        mix(panPick<T>(plane.read(uint2(int2(lower.x, upper.y)))), panPick<T>(plane.read(uint2(upper))),
            fraction.x);
    return mix(left, right, fraction.y);
}

// 前后两张在 position 处几乎一样
static inline bool panMatches(texture2d<float> previousLuma, texture2d<float> currentLuma, int2 position,
                              uint2 extent, float protect) {
    uint2 inside = uint2(clamp(position, int2(0), int2(extent) - 1));
    return fabs(previousLuma.read(inside).r - currentLuma.read(inside).r) < protect;
}

// 「不动的像素」的掩码（1 = 不动）：自己和上下左右至少一个邻居，在前后两张里都几乎一样
kernel void panStillMask(
    texture2d<float> previousLuma [[texture(0)]],
    texture2d<float> currentLuma [[texture(1)]],
    texture2d<float, access::write> mask [[texture(2)]],
    constant PanMidpointCB& cb [[buffer(2)]],
    uint2 position [[thread_position_in_grid]])
{
    if (any(position >= cb.extent)) { return; }
    const int2 origin = int2(position);
    bool isStill =
        panMatches(previousLuma, currentLuma, origin, cb.extent, cb.protect)
        && (panMatches(previousLuma, currentLuma, origin + int2(-1, 0), cb.extent, cb.protect)
            || panMatches(previousLuma, currentLuma, origin + int2(1, 0), cb.extent, cb.protect)
            || panMatches(previousLuma, currentLuma, origin + int2(0, -1), cb.extent, cb.protect)
            || panMatches(previousLuma, currentLuma, origin + int2(0, 1), cb.extent, cb.protect));
    mask.write(isStill ? 1.0 : 0.0, position);
}

// 取样点（像素中心的坐标）落到的 2×2 个像素里有没有不动的
static inline bool panHitsStill(texture2d<float> mask, float2 centre, uint2 extent) {
    float2 base = clamp(centre - 0.5, float2(0.0), float2(extent) - 1.0);
    int2 lower = int2(floor(base));
    int2 upper = min(lower + 1, int2(extent) - 1);
    return mask.read(uint2(lower)).r > 0.5 || mask.read(uint2(int2(upper.x, lower.y))).r > 0.5
        || mask.read(uint2(int2(lower.x, upper.y))).r > 0.5 || mask.read(uint2(upper)).r > 0.5;
}

// centre 周围 ±6 像素的 9 个点里有几个是不动的。连成片的界面接近 9 个，碰巧一样亮的几个像素、细线条只有两三个
static inline int panStillNearby(texture2d<float> mask, float2 centre, uint2 extent) {
    int2 base = int2(round(centre - 0.5));
    int count = 0;
    for (int dy = -6; dy <= 6; dy += 6) {
        for (int dx = -6; dx <= 6; dx += 6) {
            uint2 point = uint2(clamp(base + int2(dx, dy), int2(0), int2(extent) - 1));
            count += mask.read(point).r > 0.5 ? 1 : 0;
        }
    }
    return count;
}

// 取样点是不是落在了界面上：那一点附近不动，而且周围 ±6 像素里至少 3 个点也不动。
// 细线条（准星）正好 3 个；碰巧一样亮的一小块（mosaic 那种 7×7 的格子）只有中间那 1 个。
// 只在「只有后一张可取」的时候用（前一张里没有这块画面）：那时没有另一张可以对照，只能看它自己像不像界面
static inline bool panIsOverlay(texture2d<float> mask, float2 centre, uint2 extent) {
    return panHitsStill(mask, centre, extent) && panStillNearby(mask, centre, extent) >= 3;
}

// position 和它周围 8 个像素里有没有不动的（掩码在亮度平面的 position 处）
static inline bool panIsProtected(texture2d<float> mask, int2 position, uint2 extent) {
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            if (mask.read(uint2(clamp(position + int2(dx, dy), int2(0), int2(extent) - 1))).r > 0.5) {
                return true;
            }
        }
    }
    return false;
}

kernel void panMidpoint(
    texture2d<float> previousLuma [[texture(0)]],
    texture2d<float> previousChroma [[texture(1)]],
    texture2d<float> currentLuma [[texture(2)]],
    texture2d<float> currentChroma [[texture(3)]],
    texture2d<float, access::write> midpointLuma [[texture(4)]],
    texture2d<float, access::write> midpointChroma [[texture(5)]],
    texture2d<float> stillMask [[texture(6)]],
    constant const float2* shifts [[buffer(1)]],
    constant PanMidpointCB& cb [[buffer(2)]],
    uint2 position [[thread_position_in_grid]])
{
    if (any(position >= cb.extent)) { return; }
    const uint2 grid = cb.grid;
    const bool isProtected = panIsProtected(stillMask, int2(position), cb.extent);
    const float2 centre = float2(position) + 0.5;

    // 位移：先按输出位置取一次，再按「这块内容在前一张里的位置」取一次
    float2 first = panMove(shifts, centre, grid, cb.extent);
    float2 move = panMove(shifts, centre - 0.5 * first, grid, cb.extent);
    const float2 back = centre - 0.5 * move;
    const bool isCovered = all(back >= 0.5) && all(back <= float2(cb.extent) - 0.5);
    // 两个来源：前一张里的 back、后一张里的 forward，是同一块画面
    const float2 forward = centre + 0.5 * move;
    const bool isForwardCovered = all(forward >= 0.5) && all(forward <= float2(cb.extent) - 0.5);

    // 不动的像素（受保护）、或者两个来源都用不了的，原样留着
    float luma = previousLuma.read(position).r;
    bool takesCurrent = false;
    if (!isProtected) {
        if (!isCovered) {
            // 前一张里没有这块画面（刚从画面外进来的）：用后一张的。后一张那儿是界面的话就没办法了，原样留着
            takesCurrent = !panIsOverlay(stillMask, forward, cb.extent);
            luma = takesCurrent ? panSample<float>(currentLuma, forward, cb.extent) : previousLuma.read(position).r;
        } else {
            float fromPrevious = panSample<float>(previousLuma, back, cb.extent);
            float fromCurrent = panSample<float>(currentLuma, forward, cb.extent);
            // 两张对得上就用前一张。对不上：哪一侧是界面，就用另一侧。
            // 这里只看那一点是不是不动，不要求连成片：两张本来就该是同一块画面，对不上就说明有一侧不是画面，
            // 是哪一侧由「哪一侧不动」决定。碰巧一样亮的那一小块被当成界面也不要紧：换过来的另一张是同一块画面
            takesCurrent = false;
            if (isForwardCovered && fabs(fromPrevious - fromCurrent) > cb.tolerance) {
                bool isPreviousStill = panHitsStill(stillMask, back, cb.extent);
                bool isCurrentStill = panHitsStill(stillMask, forward, cb.extent);
                if (isPreviousStill != isCurrentStill) {
                    takesCurrent = isPreviousStill;
                } else if (isPreviousStill) {
                    // 两边都不动：哪边不动的地方连得更大片，哪边更像挡住画面的那个
                    takesCurrent =
                        panStillNearby(stillMask, back, cb.extent) > panStillNearby(stillMask, forward, cb.extent);
                }
            }
            luma = takesCurrent ? fromCurrent : fromPrevious;
        }
    }
    midpointLuma.write(luma, position);

    // 色度：位置是亮度的左边和上面各一半，位移也减半
    if (any(position % 2u != 0u)) { return; }
    const uint2 chromaExtent = cb.extent / 2u;
    const uint2 chromaPosition = position / 2u;
    if (any(chromaPosition >= chromaExtent)) { return; }
    const float2 chromaCentre = float2(chromaPosition) + 0.5;
    const float2 chromaBack = chromaCentre - 0.25 * move;

    float2 chroma;
    // 色度没有自己的掩码：对应的 2×2 个亮度像素里有一个受保护，它就受保护
    bool isChromaProtected = false;
    for (int dy = 0; dy <= 1 && !isChromaProtected; ++dy) {
        for (int dx = 0; dx <= 1; ++dx) {
            if (stillMask.read(position + uint2(dx, dy)).r > 0.5) {
                isChromaProtected = true;
                break;
            }
        }
    }
    if (isChromaProtected) {
        chroma = previousChroma.read(chromaPosition).rg;
    } else if (takesCurrent) {
        chroma = panSample<float2>(currentChroma, chromaCentre + 0.25 * move, chromaExtent);
    } else if (isCovered) {
        chroma = panSample<float2>(previousChroma, chromaBack, chromaExtent);
    } else {
        chroma = previousChroma.read(chromaPosition).rg;
    }
    midpointChroma.write(float4(chroma, 0.0, 0.0), chromaPosition);
}

// 甩头时的中间帧（外推版）：后一张真实帧已经到屏，中间帧按量到的位移把「当前帧」继续向前推半个间隔
// （预测：内容以当前速度继续走）。相比 panMidpoint 的双向采样：
// - 不产生时间回退——双向版的内容比后一帧旧半格，排在后一帧之后上屏就是每两帧一次的往复抖动
//   （真机实测「疯狂抖动」，转视角时最明显）；外推版的内容在当前帧之后，永远向前；
// - 从当前帧直接算，不用等下一对帧，永远不会迟到。
// 不动的界面（准星/小地图，掩码来自前后两张真实帧的对比）原样保留；内容走出画面外的像素保留当前帧
kernel void panExtrapolate(
    texture2d<float> previousLuma [[texture(0)]],
    texture2d<float> previousChroma [[texture(1)]],
    texture2d<float> currentLuma [[texture(2)]],
    texture2d<float> currentChroma [[texture(3)]],
    texture2d<float, access::write> midpointLuma [[texture(4)]],
    texture2d<float, access::write> midpointChroma [[texture(5)]],
    texture2d<float> stillMask [[texture(6)]],
    constant const float2* shifts [[buffer(1)]],
    constant PanMidpointCB& cb [[buffer(2)]],
    uint2 position [[thread_position_in_grid]])
{
    if (any(position >= cb.extent)) { return; }
    const bool isProtected = panIsProtected(stillMask, int2(position), cb.extent);
    const float2 centre = float2(position) + 0.5;
    const uint2 grid = cb.grid;

    // 位移：先按输出位置取一次，再按「这块内容在前一张里的位置」取一次（和 panMidpoint 同一套场）
    float2 first = panMove(shifts, centre, grid, cb.extent);
    float2 move = panMove(shifts, centre - 0.5 * first, grid, cb.extent);
    // 内容在当前帧之后会走到 centre - 0.5*move（sample 往回取，内容向前走）
    const float2 back = centre - 0.5 * move;
    const bool isBackCovered = all(back >= 0.5) && all(back <= float2(cb.extent) - 0.5);

    float luma = currentLuma.read(position).r;
    if (!isProtected && isBackCovered && !panHitsStill(stillMask, back, cb.extent)) {
        luma = panSample<float>(currentLuma, back, cb.extent);
    }
    midpointLuma.write(luma, position);

    // 色度：位置是亮度的左边和上面各一半，位移也减半
    if (any(position % 2u != 0u)) { return; }
    const uint2 chromaExtent = cb.extent / 2u;
    const uint2 chromaPosition = position / 2u;
    if (any(chromaPosition >= chromaExtent)) { return; }
    const float2 chromaCentre = float2(chromaPosition) + 0.5;
    const float2 chromaBack = chromaCentre - 0.25 * move;

    float2 chroma;
    // 色度没有自己的掩码：对应的 2×2 个亮度像素里有一个受保护，它就受保护
    bool isChromaProtected = false;
    for (int dy = 0; dy <= 1 && !isChromaProtected; ++dy) {
        for (int dx = 0; dx <= 1 && !isChromaProtected; ++dx) {
            if (stillMask.read(position + uint2(dx, dy)).r > 0.5) {
                isChromaProtected = true;
                break;
            }
        }
    }
    if (isChromaProtected) {
        chroma = currentChroma.read(chromaPosition).rg;
    } else {
        const bool isChromaCovered =
            all(chromaBack >= 0.5) && all(chromaBack <= float2(chromaExtent) - 0.5);
        const bool isChromaSampleStill =
            panHitsStill(stillMask, chromaBack * 2.0, cb.extent);
        chroma = (isChromaCovered && !isChromaSampleStill)
            ? panSample<float2>(currentChroma, chromaBack, chromaExtent)
            : currentChroma.read(chromaPosition).rg;
    }
    midpointChroma.write(float4(chroma, 0.0, 0.0), chromaPosition);
}

// ---------------------------------------------------------------------------
// 逐像素竞选的外推（panSynthesize）：panExtrapolate 是「信整场位移，整场照搬」——
// 场错一寸、画面歪一尺（残影、撕裂都这么来的）。这里每个像素不直接信自己所在块的矢量：
// 候选 = 本块矢量 / 四个邻块的矢量 / 零矢量（本像素没动），逐个按光度代价验证——
// 按候选位移回到前一张采样，和当前帧这一像素对不上的候选出局。全都对不上（运动模糊最猛、
// 真切镜、量歪的场）就保持当前帧原样 = 定格语义，宁可不动也不搬错。
// 2026-11-30 自作者 Windows 端 XFlow 项目的 synth.hlsl 思想移植（选侧不混合、不可信退真实帧、
// 静止内容直通——任何重采样都和直通帧不同，静止像素被搬过就会闪烁）。
// ---------------------------------------------------------------------------

// 一个候选的光度代价：按位移回到前一张采样，和当前帧这一像素的差。回不到前一张里的候选没有证据，代价无穷大
static inline float panCandCost(float2 back, float currentLuma, texture2d<float> previousLuma,
                                uint2 extent) {
    const bool isCovered = all(back >= 0.5) && all(back <= float2(extent) - 0.5);
    if (!isCovered) { return 10.0; }
    return fabs(panSample<float>(previousLuma, back, extent) - currentLuma);
}

// 本像素所在块（用于取邻块的原始矢量）：输出位置换算成网格坐标
static inline int2 panCell(float2 centre, uint2 grid, uint2 extent) {
    return clamp(int2(floor(centre / float2(extent) * float2(grid))), int2(0), int2(grid) - 1);
}

kernel void panSynthesize(
    texture2d<float> previousLuma [[texture(0)]],
    texture2d<float> previousChroma [[texture(1)]],
    texture2d<float> currentLuma [[texture(2)]],
    texture2d<float> currentChroma [[texture(3)]],
    texture2d<float, access::write> midpointLuma [[texture(4)]],
    texture2d<float, access::write> midpointChroma [[texture(5)]],
    texture2d<float> stillMask [[texture(6)]],
    constant const float2* shifts [[buffer(1)]],
    constant PanMidpointCB& cb [[buffer(2)]],
    uint2 position [[thread_position_in_grid]])
{
    if (any(position >= cb.extent)) { return; }
    const bool isProtected = panIsProtected(stillMask, int2(position), cb.extent);
    const float currentLumaValue = currentLuma.read(position).r;
    const float2 centre = float2(position) + 0.5;

    // 位移的候选（像素，前一张 → 当前帧）：本块、上下左右四邻的原始矢量、零（本像素没动）。
    // 平局偏向先到的：本块 > 邻块 > 零，靠微小的代价偏置实现
    const int2 cell = panCell(centre, cb.grid, cb.extent);
    const int2 offsets[5] = { int2(0, 0), int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1) };
    const float biases[5] = { 0.000, 0.004, 0.004, 0.004, 0.004 };
    float2 bestMove = float2(0.0);
    float bestCost = 10.0;
    for (int index = 0; index < 5; ++index) {
        const int2 neighbour = clamp(cell + offsets[index], int2(0), int2(cb.grid) - 1);
        const float2 move = shifts[neighbour.y * int(cb.grid.x) + neighbour.x];
        // 验证用整步位移：当前帧这一像素的内容在前一张里位于 centre - move（内容走了一整步），
        // 对得上才说明这个矢量解释得了这个像素。输出采样才是半步（中间帧的槽位在当前帧之后半步）
        const float cost =
            panCandCost(centre - move, currentLumaValue, previousLuma, cb.extent) + biases[index];
        if (cost < bestCost) {
            bestCost = cost;
            bestMove = move;
        }
    }
    // 零矢量也排进去：静止像素、原地变化（字幕换行）都靠它落回当前帧
    const float zeroCost = panCandCost(centre, currentLumaValue, previousLuma, cb.extent) + 0.008;
    if (zeroCost < bestCost) {
        bestCost = zeroCost;
        bestMove = float2(0.0);
    }

    float luma = currentLumaValue;
    // 所有候选都验证失败（模糊、遮挡、量歪的场）：不搬，定格当前帧
    if (bestCost < cb.tolerance && any(fabs(bestMove) > float2(0.2))) {
        const float2 back = centre - 0.5 * bestMove;
        const bool isCovered = all(back >= 0.5) && all(back <= float2(cb.extent) - 0.5);
        if (isCovered && !panHitsStill(stillMask, back, cb.extent)) {
            luma = panSample<float>(currentLuma, back, cb.extent);
        }
    }
    midpointLuma.write(luma, position);

    // 色度跟着本块的位移走（和 panExtrapolate 同一套：竞争只在亮度上做，色度是低频的）
    if (any(position % 2u != 0u)) { return; }
    const uint2 chromaExtent = cb.extent / 2u;
    const uint2 chromaPosition = position / 2u;
    if (any(chromaPosition >= chromaExtent)) { return; }
    const float2 chromaCentre = float2(chromaPosition) + 0.5;
    const float2 fieldMove = panMove(shifts, centre, cb.grid, cb.extent);
    const float2 chromaBack = chromaCentre - 0.25 * fieldMove;

    float2 chroma;
    bool isChromaProtected = isProtected;
    for (int dy = 0; dy <= 1 && !isChromaProtected; ++dy) {
        for (int dx = 0; dx <= 1 && !isChromaProtected; ++dx) {
            if (stillMask.read(position + uint2(dx, dy)).r > 0.5) {
                isChromaProtected = true;
                break;
            }
        }
    }
    if (isChromaProtected) {
        chroma = currentChroma.read(chromaPosition).rg;
    } else {
        const bool isChromaCovered =
            all(chromaBack >= 0.5) && all(chromaBack <= float2(chromaExtent) - 0.5);
        const bool isChromaSampleStill =
            panHitsStill(stillMask, chromaBack * 2.0, cb.extent);
        chroma = (isChromaCovered && !isChromaSampleStill)
            ? panSample<float2>(currentChroma, chromaBack, chromaExtent)
            : currentChroma.read(chromaPosition).rg;
    }
    midpointChroma.write(float4(chroma, 0.0, 0.0), chromaPosition);
}
