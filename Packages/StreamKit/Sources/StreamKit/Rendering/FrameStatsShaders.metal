//
//  FrameStatsShaders.metal
//  StreamKit
//
//  30-in-60 去重统计与小位移搜索的计算着色器。
//  移植自作者 Windows 端 XFlow 项目的 HLSL_DETECT_DUPLICATE（经评审修正）：
//  - 直接读解码 CVPixelBuffer 的亮度平面（无需 RGB 转换与色彩系数）
//  - 中央 84% 64x64 采样网格，3x3 步长2 亮度盒滤波抗 H.264 量化噪
//  - 额外输出两帧亮度均值（切镜判定的增益补偿用）
//  - 独立的小位移穷举搜索核（运动门用，防低对比慢摇误杀）
//

#include <metal_stdlib>
using namespace metal;

// 出参布局：
// [0] = activeTiles   超过块级阈值的采样块数 (0..4096)
// [1] = sumDiffFixed  全帧亮度差和（16.16 定点）
// [2] = strongTiles   超过强阈值的采样块数
// [3] = maxLumaFixed  中央采样最高亮度（16 位定点）
// [4] = sumLumaCandFixed  候选帧亮度均值和（16 位定点，×4096 块）
// [5] = sumLumaPrevFixed  参考帧亮度均值和

struct DedupCB {
    uint2 extent;
    float tileThreshold;   // 块级阈值（随灵敏度缩放）
    float strongThreshold; // 强阈值（随灵敏度缩放，修复原版硬编码 0.048）
    uint pad0;
};

// 3x3 步长2 亮度盒滤波：等效 5x5 区域均值，滤除 H.264 P 帧 QP 细化蚊噪。
// 偏移用带符号整数算：center 靠近左/上边缘时，无符号的 -2 会回绕成一个巨大的数，被 clamp 到对侧边缘。
static inline float boxLuma3x3(texture2d<float> luma, uint2 center, uint2 extent) {
    float sum = 0.0;
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            int2 p = clamp(int2(center) + int2(dx * 2, dy * 2), int2(0), int2(extent) - 1);
            sum += luma.read(uint2(p)).r;
        }
    }
    return sum * (1.0 / 9.0);
}

// 单线程组 256 线程（16x16），每线程 4x4=16 块，共 64x64=4096 块。
// 采样中央 84%（避开四角网络状态图标闪烁——与 Windows 端原版相同的几何）。
kernel void frameDiffStats(
    texture2d<float> candidateLuma [[texture(0)]],
    texture2d<float> previousLuma [[texture(1)]],
    device uint* outStats [[buffer(0)]],
    constant DedupCB& cb [[buffer(1)]],
    uint3 gtid [[thread_position_in_threadgroup]],
    uint flatIdx [[thread_index_in_threadgroup]]
) {
    const uint2 extent = cb.extent;
    const float2 minUv = float2(0.08, 0.08);
    const float2 spanUv = float2(0.84, 0.84);

    uint activeCount = 0;
    uint diffAccum = 0;
    uint strongCount = 0;
    uint maxLumaFixed = 0;
    uint sumCandFixed = 0;
    uint sumPrevFixed = 0;

    for (uint sy = 0; sy < 4; ++sy) {
        for (uint sx = 0; sx < 4; ++sx) {
            uint gx = gtid.x * 4 + sx;
            uint gy = gtid.y * 4 + sy;
            float2 uv = minUv + (float2(gx, gy) + 0.5) * (spanUv / 64.0);
            uint2 pt = uint2(uv * float2(extent));

            float lc = boxLuma3x3(candidateLuma, pt, extent);
            float lp = boxLuma3x3(previousLuma, pt, extent);
            float d = abs(lc - lp);
            if (d > cb.tileThreshold) { activeCount += 1; }
            if (d > cb.strongThreshold) { strongCount += 1; }
            diffAccum += uint(d * 65536.0);
            maxLumaFixed = max(maxLumaFixed, uint(saturate(lc) * 65535.0));
            sumCandFixed += uint(saturate(lc) * 65535.0);
            sumPrevFixed += uint(saturate(lp) * 65535.0);
        }
    }

    // 组内树归约（256 线程 → 1）
    threadgroup uint gsActive[256];
    threadgroup uint gsDiff[256];
    threadgroup uint gsStrong[256];
    threadgroup uint gsMaxLuma[256];
    threadgroup uint gsSumCand[256];
    threadgroup uint gsSumPrev[256];
    gsActive[flatIdx] = activeCount;
    gsDiff[flatIdx] = diffAccum;
    gsStrong[flatIdx] = strongCount;
    gsMaxLuma[flatIdx] = maxLumaFixed;
    gsSumCand[flatIdx] = sumCandFixed;
    gsSumPrev[flatIdx] = sumPrevFixed;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint stride = 128; stride > 0; stride >>= 1) {
        if (flatIdx < stride) {
            gsActive[flatIdx] += gsActive[flatIdx + stride];
            gsDiff[flatIdx] += gsDiff[flatIdx + stride];
            gsStrong[flatIdx] += gsStrong[flatIdx + stride];
            gsMaxLuma[flatIdx] = max(gsMaxLuma[flatIdx], gsMaxLuma[flatIdx + stride]);
            gsSumCand[flatIdx] += gsSumCand[flatIdx + stride];
            gsSumPrev[flatIdx] += gsSumPrev[flatIdx + stride];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    if (flatIdx == 0) {
        outStats[0] = gsActive[0];
        outStats[1] = gsDiff[0];
        outStats[2] = gsStrong[0];
        outStats[3] = gsMaxLuma[0];
        outStats[4] = gsSumCand[0];
        outStats[5] = gsSumPrev[0];
    }
}

// ---------------------------------------------------------------------------
// 小位移穷举搜索（去重判定里的「运动门」用）
// 候选帧相对参考帧整体平移了一个量时，采样点上的平均亮度差有多小。哪个平移最好、比不平移好多少，由 CPU 侧比较。
// 假设按 hy 在外、hx 在内平铺：半像素步长，每轴 [-r..r] 像素，共 side×side 个（side = 4r+1），正中间那个是「不平移」；
// 最后 3 个是对照：不平移，但套用半像素假设的滤波窗（依次是只沿 x、只沿 y、两个方向）。
//
// 落在半像素上的平移量处在两个像素之间，两帧都得插值。这里对两帧套同一个「相邻两点取平均」的滤波窗
// （参考帧多错开半像素，等价于 1/4、1/2、1/4 的三点加权）。但平滑本身会缩小噪声造成的差——
// 画面只有噪声时，滤波越重的假设显得越好。所以半像素假设不和「不平移」比，而和套了同一个滤波窗的
// 「不平移」对照比（最后 3 个假设），噪声在两边被同等对待。
//
// 采样点取中央 84% 区域的 tiles×tiles 网格（与 frameDiffStats 同一个区域），离画面边缘 8%
// （1080p 下 150 像素以上），远大于搜索半径，所有假设读的都是画面内的像素。
// 插值在这里手算而不用采样器的线性过滤：要比的差可以小到千分之几，而 8 位纹理的过滤精度没有保证。
//
// 每个采样点的差值封顶在 8 个灰度级。画面里不动的字幕、界面文字对比度很高，落在它们上面的采样点只要画面一动，
// 差值就是文字的全部对比度，不封顶的话几十个这样的点就压过了低对比慢摇整个画面的帧差（实测解释比例掉到 0）。
//
// 采样点按棋盘交错分成两半（行号+列号的奇偶），每个假设对两半各累一个和、写出两个平均绝对差。
// 上千个假设里总有一个在噪声上碰巧得分偏低；真正的平移在两半上表现一致，碰巧的换一半数据就不成立了，
// CPU 侧取两半里较差的那个（见 FrameStatsCalculator.parseMotion）。
//
// 线程分工：每个线程组 256 线程，管 256/tiles 个假设 × tiles 行采样点，每线程累一行（tiles 个点），
// 组内按假设归约后每个假设写出两个平均绝对差（float 位型，偶数号是棋盘偶格）。一个假设一个线程的话
// 全核只有几百个线程，每个线程串行读上千次，GPU 吃不满（实测 1 毫秒以上）。
// ---------------------------------------------------------------------------

struct ShiftSadCB {
    uint2 extent;
    uint side;   // 每轴的平移假设数 = 4r+1（半像素步长）
    uint tiles;  // 采样网格每轴的点数
};

static inline float texelLuma(texture2d<float> luma, int2 p) {
    return luma.read(uint2(p)).r;
}

// 滤波窗落在整像素上：含半像素的那个方向取相邻两点平均
static inline float filtered(texture2d<float> luma, int2 p, bool halfX, bool halfY) {
    float value = texelLuma(luma, p);
    if (halfX) { value = 0.5 * (value + texelLuma(luma, p + int2(1, 0))); }
    if (halfY) {
        float below = texelLuma(luma, p + int2(0, 1));
        if (halfX) { below = 0.5 * (below + texelLuma(luma, p + int2(1, 1))); }
        value = 0.5 * (value + below);
    }
    return value;
}

// 滤波窗落在半像素上（含半像素的方向上）：相邻两个滤波窗的输出再平均一次
static inline float straddling(texture2d<float> luma, int2 p, bool halfX, bool halfY) {
    if (!halfX && !halfY) { return texelLuma(luma, p); }
    float value = filtered(luma, p, halfX, halfY);
    if (halfX && halfY) {
        return 0.25 * (
            value + filtered(luma, p + int2(1, 0), halfX, halfY)
            + filtered(luma, p + int2(0, 1), halfX, halfY) + filtered(luma, p + int2(1, 1), halfX, halfY)
        );
    }
    return 0.5 * (value + filtered(luma, p + (halfX ? int2(1, 0) : int2(0, 1)), halfX, halfY));
}

kernel void shiftSad(
    texture2d<float> candidateLuma [[texture(0)]],
    texture2d<float> previousLuma [[texture(1)]],
    device uint* outSad [[buffer(0)]],
    constant ShiftSadCB& cb [[buffer(1)]],
    uint3 positionInGroup [[thread_position_in_threadgroup]],
    uint3 groupPosition [[threadgroup_position_in_grid]]
) {
    // 线程组大小固定 256，采样网格每轴的点数必须能整除它（每个线程组管 256/tiles 个假设 × tiles 行）
    const uint threads = 256;
    const uint perGroup = threads / cb.tiles;
    const uint shiftCount = cb.side * cb.side;
    const uint count = shiftCount + 3;
    // 每个采样点差值的封顶（8 个灰度级）
    const float sampleCap = 8.0 / 255.0;

    uint index = groupPosition.x * perGroup + positionInGroup.x % perGroup;
    // 最后一个线程组里多出来的线程不对应任何假设，但要留下来参加下面的组内同步：
    // 提前退出的话，非 Apple 芯片的 GPU 上这些线程还算不算数是没有定义的
    bool isActive = index < count;

    // 每个假设：平移量（像素，半像素步长）、两个方向上滤波窗是否落在半像素上、是否是对照
    float2 shift = 0.0;
    bool isControl = isActive && index >= shiftCount;
    if (isActive && !isControl) {
        shift = 0.5 * float2(int(index % cb.side) - int(cb.side) / 2, int(index / cb.side) - int(cb.side) / 2);
    }
    bool halfX = shift.x != floor(shift.x) || (isControl && index != shiftCount + 1);
    bool halfY = shift.y != floor(shift.y) || (isControl && index != shiftCount);
    int2 referenceBase = int2(floor(-shift));

    const float2 minUv = float2(0.08, 0.08);
    const float2 spanUv = float2(0.84, 0.84);
    float2 uv = minUv + (float2(0.5, float(positionInGroup.x / perGroup) + 0.5) * (spanUv / float(cb.tiles)));
    int2 p = int2(floor(uv * float2(cb.extent)));
    int2 stepX = int2(int(floor(spanUv.x / float(cb.tiles) * float(cb.extent.x))), 0);

    float evenSum = 0.0;
    float oddSum = 0.0;
    if (isActive) {
        for (uint gx = 0; gx < cb.tiles; ++gx) {
            float difference;
            if (!halfX && !halfY) {
                difference = texelLuma(candidateLuma, p) - texelLuma(previousLuma, p + referenceBase);
            } else {
                difference = filtered(candidateLuma, p, halfX, halfY)
                    - (isControl ? filtered(previousLuma, p, halfX, halfY) : straddling(previousLuma, p + referenceBase, halfX, halfY));
            }
            float capped = min(abs(difference), sampleCap);
            if (gx % 2 == 0) { evenSum += capped; } else { oddSum += capped; }
            p += stepX;
        }
        // 奇数行上偶数列落在棋盘的奇格：两个和换过来，让 evenSum 始终是偶格的
        if ((positionInGroup.x / perGroup) % 2 == 1) {
            float swap = evenSum;
            evenSum = oddSum;
            oddSum = swap;
        }
    }

    // 组内归约：同一假设的 tiles 行加到第 0 行的线程上
    threadgroup float evenPartials[256];
    threadgroup float oddPartials[256];
    evenPartials[positionInGroup.x] = evenSum;
    oddPartials[positionInGroup.x] = oddSum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint offset = perGroup; offset < threads; offset <<= 1) {
        if ((positionInGroup.x / perGroup) % (2 * offset / perGroup) == 0) {
            evenPartials[positionInGroup.x] += evenPartials[positionInGroup.x + offset];
            oddPartials[positionInGroup.x] += oddPartials[positionInGroup.x + offset];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    if (isActive && positionInGroup.x < perGroup) {
        outSad[2 * index] = as_type<uint>(evenPartials[positionInGroup.x] / float(cb.tiles * cb.tiles));
        outSad[2 * index + 1] = as_type<uint>(oddPartials[positionInGroup.x] / float(cb.tiles * cb.tiles));
    }
}

// ---------------------------------------------------------------------------
// 整幅画面的快速移动（镜头甩动）：分块量位移
// 甩头快的时候 VideoToolbox 的中间帧会糊成重影，要改成按位移把前一张搬到正中间（panMidpoint，见 StreamShaders.metal），
// 位移由这个核量。画面分成 grid.x × grid.y 块，一个线程组（512 线程）管一块，量的是：
// 这一块的内容在前一张里的位置，到它在当前帧里的位置，挪了多少。
//
// 分两步：
//  1. 粗搜：这一块、和前一张里扩出去一圈的窗口，各缩成 1/factor（每 factor×factor 的像素取间隔 factor/4 的 4×4 个点平均），
//     存进线程组内存，在 ±range 格的范围里每 2 格穷举一遍平均绝对差。只比挪过去还落在两张画面里的格
//  2. 精搜：回到原尺寸，在这一块「两张都读得到」的区域里取 16×16 个采样点（3×3 步长 2 的盒滤波均值，滤掉压缩噪声），
//     在粗搜结果附近按 radius/2、radius/4、…、1 像素的步长各搜一轮，总偏移不离开 ±radius。
//     每轮 25 个假设（5×5），一个假设的 256 个采样点分 16 份、由 16 个线程各累一份
//
// 每块写 32 个 float：[0] 量到了没有（窗口太小、或者两张没有重叠时是 0）；[1][2] 位移（像素，整数）；
// [3] 不平移时的平均绝对差；[4..28] 最后一轮 25 个假设各自的平均绝对差（行在外、列在内，中心是上一轮的最佳），
// 出了 ±radius 没有比的记 -1；[29] 最后一轮哪个假设最好；[30] 当前帧这一块的起伏程度（相邻采样点差的平均）。
// CPU 侧拿 [4..28] 做亚像素拟合、拿 [3] 算解释比例（见 FrameStatsCalculator.parsePan）。
// ---------------------------------------------------------------------------

struct PanShiftCB {
    uint2 extent;  // 亮度平面的尺寸
    uint2 grid;    // 分块：列数、行数
    uint2 range;   // 粗搜的范围（缩小后的格数，偶数）
    uint factor;   // 粗搜的缩小倍数
    uint radius;   // 精搜的半径（像素）
    uint stride;   // 每块输出多少个 float
};

// 缩小后的一格：factor×factor 的像素里间隔 factor/4 的 4×4 个点取平均
static inline uchar panReducedLuma(texture2d<float> luma, uint2 cell, uint factor) {
    const uint step = factor / 4;
    float sum = 0.0;
    for (uint j = 0; j < 4; ++j) {
        for (uint i = 0; i < 4; ++i) {
            sum += luma.read(cell * factor + uint2(i * step, j * step) + uint2(step / 2)).r;
        }
    }
    return uchar((sum * (255.0 / 16.0)) + 0.5);
}

// 位置先钳到画面里再取盒滤波均值：位置是带符号的，盒滤波那个函数只收画面内的点
static inline float panBox(texture2d<float> luma, int2 position, uint2 extent) {
    return boxLuma3x3(luma, uint2(clamp(position, int2(0), int2(extent) - 1)), extent);
}

kernel void panBlockShift(
    texture2d<float> candidateLuma [[texture(0)]],
    texture2d<float> previousLuma [[texture(1)]],
    device float* outPan [[buffer(0)]],
    constant PanShiftCB& cb [[buffer(1)]],
    uint flatIdx [[thread_index_in_threadgroup]],
    uint3 groupPosition [[threadgroup_position_in_grid]]
) {
    // 线程组大小固定 512
    const uint threads = 512;
    // 线程组内存按上限开：块不超过 48×32 格、范围不超过 ±64 / ±40 格。CPU 侧挑缩小倍数来保证前者
    const uint widestBlock = 48;
    const uint tallestBlock = 32;
    threadgroup uchar candidate[tallestBlock * widestBlock];
    threadgroup uchar window[(tallestBlock + 2 * 40) * (widestBlock + 2 * 64)];
    // 粗搜时：前 threads 个是每个线程目前最好的得分，接着的 threads 个是对应的假设编号；
    // 精搜时：前 threads 个是每个线程累的「不平移」的差，接着的 400 个是 25 个假设 × 16 份的和
    threadgroup float scores[2 * threads];
    threadgroup float boxes[256];    // 精搜采样点上当前帧的盒滤波均值
    threadgroup float stage[25];     // 每一轮 25 个假设各自的平均绝对差

    const uint blockIndex = groupPosition.x;
    const uint2 reduced = cb.extent / cb.factor;
    const uint column = blockIndex % cb.grid.x;
    const uint row = blockIndex / cb.grid.x;
    const int2 origin = int2(int(column * reduced.x / cb.grid.x), int(row * reduced.y / cb.grid.y));
    const int2 size =
        int2(int((column + 1) * reduced.x / cb.grid.x), int((row + 1) * reduced.y / cb.grid.y)) - origin;
    const int reachX = int(cb.range.x);
    const int reachY = int(cb.range.y);
    const int windowWidth = size.x + 2 * reachX;

    // 1a. 两张缩小图存进线程组内存
    for (uint index = flatIdx; index < uint(size.x * size.y); index += threads) {
        candidate[index] =
            panReducedLuma(candidateLuma, uint2(origin + int2(int(index % uint(size.x)), int(index / uint(size.x)))), cb.factor);
    }
    for (uint index = flatIdx; index < uint(windowWidth * (size.y + 2 * reachY)); index += threads) {
        int2 cell = origin - int2(reachX, reachY) + int2(int(index % uint(windowWidth)), int(index / uint(windowWidth)));
        if (all(cell >= 0) && all(cell < int2(reduced))) {
            window[index] = panReducedLuma(previousLuma, uint2(cell), cb.factor);
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 1b. 粗搜：每 2 格一个假设
    const uint stepsX = uint(reachX) + 1;
    const uint stepsY = uint(reachY) + 1;
    float bestScore = 1e9;
    int bestIndex = 0;
    for (uint index = flatIdx; index < stepsX * stepsY; index += threads) {
        int2 offset = int2(int(index % stepsX), int(index / stepsX)) * 2 - int2(reachX, reachY);
        // 候选块里只有挪过去还落在前一张画面里的格能比；能比的不到一半就不比
        int2 first = max(-origin - offset, int2(0));
        int2 last = min(size, int2(reduced) - origin - offset);
        int count = (last.x - first.x) * (last.y - first.y);
        if (2 * count < size.x * size.y) { continue; }

        float sum = 0.0;
        for (int j = first.y; j < last.y; ++j) {
            for (int i = first.x; i < last.x; ++i) {
                float difference =
                    float(candidate[j * size.x + i]) - float(window[(j + reachY + offset.y) * windowWidth + (i + reachX + offset.x)]);
                sum += fabs(difference);
            }
        }
        float score = sum / float(count);
        if (score < bestScore) {
            bestScore = score;
            bestIndex = int(index);
        }
    }
    scores[flatIdx] = bestScore;
    scores[threads + flatIdx] = float(bestIndex);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 每个线程把 512 个得分都看一遍，各自算出同一个结果（不去动线程组内存，省一次同步）
    float best = scores[0];
    int bestStep = int(scores[threads]);
    for (uint other = 1; other < threads; ++other) {
        if (scores[other] < best) {
            best = scores[other];
            bestStep = int(scores[threads + other]);
        }
    }
    const bool isFound = best < 1e9;
    const int2 coarseCentre =
        (int2(bestStep % int(stepsX), bestStep / int(stepsX)) * 2 - int2(reachX, reachY)) * int(cb.factor);

    device float* result = outPan + blockIndex * cb.stride;
    const int radius = int(cb.radius);
    // 2a. 采样点只取「当前帧的这一块」和「前一张里挪过来之后」都读得到的地方（连盒滤波的 2 像素边一起算）
    int2 firstSample =
        max(origin * int(cb.factor) + 2, 2 - coarseCentre + radius);
    int2 lastSample =
        min((origin + size) * int(cb.factor) - 3, int2(cb.extent) - 3 - coarseCentre - radius);
    if (isFound == 0 || any(lastSample - firstSample < 8)) {
        // 线程组里所有线程走的是同一支，后面没有要同步的地方了
        if (flatIdx == 0) { result[0] = 0.0; }
        return;
    }
    const int2 span = lastSample - firstSample;

    // 2b. 当前帧在采样点上的盒滤波均值只算一次
    for (uint index = flatIdx; index < 256; index += threads) {
        int2 position =
            firstSample + (int2(int(index % 16), int(index / 16)) * 2 + 1) * span / 32;
        boxes[index] = panBox(candidateLuma, position, cb.extent);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 2c. 不平移时的差（解释比例的分母）
    float stillPart = 0.0;
    for (uint index = flatIdx; index < 256; index += threads) {
        int2 position =
            firstSample + (int2(int(index % 16), int(index / 16)) * 2 + 1) * span / 32;
        stillPart += fabs(boxes[index] - panBox(previousLuma, position, cb.extent));
    }
    scores[flatIdx] = stillPart;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float stillScore = 0.0;
    for (uint other = 0; other < threads; ++other) { stillScore += scores[other]; }
    stillScore /= 256.0;

    // 2d. 四轮精搜：步长 radius/2、radius/4、…、1，每轮在上一轮的最佳附近 ±2 步；总偏移不离开粗搜结果周围的 ±radius
    int2 fine = int2(0);
    int bestHypothesis = 12;
    for (uint round = 0; round < 4; ++round) {
        const int step = radius >> (round + 1);
        const int reach = 2 * step;
        const uint hypothesis = flatIdx % 25;
        if (flatIdx < 25 * 16) {
            int2 offset = fine + int2(int(hypothesis % 5), int(hypothesis / 5)) * step - int2(reach);
            float part = 0.0;
            if (all(abs(offset) <= radius)) {
                for (uint index = flatIdx / 25; index < 256; index += 16) {
                    int2 position =
                        firstSample + (int2(int(index % 16), int(index / 16)) * 2 + 1) * span / 32
                        + coarseCentre + offset;
                    part += fabs(boxes[index] - panBox(previousLuma, position, cb.extent));
                }
            } else {
                part = -1.0;
            }
            scores[threads + hypothesis * 16 + flatIdx / 25] = part;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (flatIdx < 25) {
            float total = 0.0;
            bool isInside = true;
            for (uint part = 0; part < 16; ++part) {
                float value = scores[threads + flatIdx * 16 + part];
                if (value < 0.0) { isInside = false; } else { total += value; }
            }
            stage[flatIdx] = isInside ? total / 256.0 : 1e9;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        float best = 1e9;
        bestHypothesis = 12;
        for (uint other = 0; other < 25; ++other) {
            // 得分打平保留先比到的。中间那个假设一定在范围里，不会出现一个都比不了的情况
            if (stage[other] < best) {
                best = stage[other];
                bestHypothesis = int(other);
            }
        }
        fine += (int2(bestHypothesis % 5, bestHypothesis / 5) - reach / step) * step;
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    if (flatIdx == 0) {
        // 当前帧这一块的起伏程度：相邻采样点差的平均。太平的块（天空、墙面）量不出位移；
        // 「不平移时的差」接近 0 的块要靠它区分是没动（有起伏却没差）还是本来就没起伏。
        // 采样网格 16×16，取每个点同右边、下面相邻点的差：15×15 个点、450 对，一个线程顺手算完
        float contrast = 0.0;
        for (uint index = 0; index < 225; ++index) {
            uint sample = (index / 15) * 16 + index % 15;
            contrast += fabs(boxes[sample] - boxes[sample + 1]) + fabs(boxes[sample] - boxes[sample + 16]);
        }
        result[0] = 1.0;
        result[30] = contrast / 450.0;
        result[1] = float(coarseCentre.x + fine.x);
        result[2] = float(coarseCentre.y + fine.y);
        result[3] = stillScore;
        result[29] = float(bestHypothesis);
    }
    if (flatIdx < 25) {
        result[4 + flatIdx] = stage[flatIdx] < 1e9 ? stage[flatIdx] : -1.0;
    }
}
