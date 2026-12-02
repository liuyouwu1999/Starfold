//
//  FramePanTests.swift
//  StreamKitTests
//
//  Created by fork:frame-interpolation on 2026/11/25.
//
//  位移场的判定（纯逻辑，不用显卡）：哪些块可信、怎么聚成镜头位移、外推的可信块下限
//

import Testing

@testable import StreamKit

struct FramePanTests {
    @Test
    func cameraPanWhenMostBlocksFollowTheCameraThenTheRestTakeTheMedianShift() throws {
        // Given: 镜头一甩，各块都朝同一个方向挪了 300 像素（上下差一两个像素）。左上角一块压着不动的界面估歪了，
        //        右下角一块是自己在动的物体
        let pan = FramePan(
            shifts: (0..<FramePan.blockCount).map { index in
                switch index {
                case 0: FramePan.Shift(x: 40, y: -10, explained: 0.9)
                case FramePan.blockCount - 1: FramePan.Shift(x: -60, y: 400, explained: 1)
                default:
                    FramePan.Shift(x: -300, y: index.isMultiple(of: 3) ? 3 : 2, explained: 0.95)
                }
            }
        )

        // When
        let camera = pan.cameraPan()

        // Then: 中位数是 (-300, 2)；不跟着走的两块换成它，其余的保留自己量到的
        let moves = try #require(camera?.shifts.map(move))
        #expect(moves[0] == move(-300, 2))
        #expect(moves[FramePan.blockCount - 1] == move(-300, 2))
        #expect(moves[1] == move(-300, 2))
        #expect(moves[3] == move(-300, 3))
        #expect(abs(try #require(camera).largestShift - 300) < 0.05)
    }

    @Test(arguments: [39, 40])
    func cameraPanWhenOnlyThatManyBlocksFollowTheCameraThenIsNilBelowTheFloor(followers: Int) {
        // Given: 甩得很快，画面边上有一圈是从画面外新进来的，量不出位移（解释比例 0）；量得出的都朝一个方向
        let pan = FramePan(
            shifts: (0..<FramePan.blockCount).map { index in
                FramePan.Shift(x: -300, y: 0, explained: index < followers ? 1 : 0)
            }
        )

        // When / Then: 跟着镜头走的块不到下限（120 块的 1/3 = 40）就不算（证据太少）
        #expect((pan.cameraPan() == nil) == (followers == 39))
    }

    @Test(arguments: [37, 39])
    func cameraPanWhenConfidentBlocksDisagreeWithTheFollowersThenNeedsTwiceAsMany(disagreeing: Int)
    {
        // Given: 76 块跟着镜头走，另有几块可信、但挪得完全不一样（画面里有个很大的东西在自己的方向上动）
        let pan = FramePan(
            shifts: (0..<FramePan.blockCount).map { index in
                switch index {
                case ..<76: FramePan.Shift(x: -300, y: 0, explained: 1)
                case 76..<(76 + disagreeing): FramePan.Shift(x: 500, y: -400, explained: 1)
                default: FramePan.Shift(x: 0, y: 0, explained: 0)
                }
            }
        )

        // When / Then: 反对的最多是赞成的的一半（76 ≥ 2×37 过、76 < 2×39 不过）
        #expect((pan.cameraPan() == nil) == (disagreeing == 39))
    }

    @Test
    func cameraPanWhenBlocksMoveInDifferentDirectionsThenIsNil() {
        // Given: 一半往左、一半往右（比如画面里有个很大的东西在动）：没有一个统一的「镜头的位移」
        let pan = FramePan(
            shifts: (0..<FramePan.blockCount).map { index in
                FramePan.Shift(x: index < FramePan.blockCount / 2 ? -300 : 300, y: 0, explained: 1)
            }
        )

        // When / Then
        #expect(pan.cameraPan() == nil)
    }

    @Test
    func cameraPanWhenTheEdgesMoveFasterThanTheCentreThenStillCountsAsOneCameraMove() throws {
        // Given: 转视角时画面边缘挪得比中间快（中间两列 200 像素，往外的两列 300，最外两列 380）
        let pan = FramePan(
            shifts: (0..<FramePan.blockCount).map { index in
                let column = index % FramePan.columns
                let distance = [380.0, 380, 300, 300, 200, 200, 200, 200, 300, 300, 380, 380][
                    column
                ]
                return FramePan.Shift(x: -distance, y: 0, explained: 1)
            }
        )

        // When
        let camera = pan.cameraPan()

        // Then: 各块保留自己量到的位移；每一块都到了搬移线以上
        #expect(try #require(camera).shifts.map(move) == pan.shifts.map(move))
        #expect(camera?.largestShift == 380)
        #expect(try #require(camera).largeMotionBlocks == FramePan.blockCount)
    }

    @Test(arguments: [109.0, 110.0])
    func largeMotionBlocksWhenTheWholePictureSlidesAtTheLimitThenCountsEveryBlock(shift: Double) {
        // Given: 整幅挪 shift 像素。largeMotionBlocks 是诊断字段，参考线卡在 110
        let pan = FramePan(
            shifts: (0..<FramePan.blockCount).map { _ in
                FramePan.Shift(x: -shift, y: 0, explained: 1)
            }
        )

        // When / Then
        #expect(
            (pan.largeMotionBlocks == FramePan.blockCount) == (shift == FramePan.interpolationLimit)
        )
    }

    @Test
    func cameraPanWhenABlockIsFarFasterThanTheRestThenIsReplacedAndDoesNotDecideTheSpeed() {
        // Given: 28 块挪 160 像素（够快），两块估歪了报成 900
        let pan = FramePan(
            shifts: (0..<FramePan.blockCount).map { index in
                FramePan.Shift(x: index < 2 ? -900 : -160, y: 0, explained: 1)
            }
        )

        // When
        let camera = pan.cameraPan()

        // Then: 歪的那两块离中位数太远，不算跟着镜头走，换成中位数；最快的位移是 160
        #expect(camera?.shifts[0].x == -160)
        #expect(camera?.shifts[0].y == 0)
        #expect(camera?.largestShift == 160)
    }

    @Test
    func confidentSummaryCountsBlocksThatExplainedEnoughAndTakesTheMedianMagnitude() {
        // Given: 两个可信的大位移、一个可信地没动（静止画面里的块投反对票用）、其余量不出来。
        //        解释比例恰好压在门槛（0.5）上的算可信
        var shifts = (0..<FramePan.blockCount).map { _ in FramePan.Shift(x: 0, y: 0, explained: 0.2)
        }
        shifts[0] = FramePan.Shift(x: -300, y: 40, explained: 0.9)  // 模长 ≈ 302.7
        shifts[1] = FramePan.Shift(x: -260, y: 0, explained: 0.5)
        shifts[2] = FramePan.Shift(x: 0, y: 0, explained: 1)

        // When / Then
        let pan = FramePan(shifts: shifts)
        #expect(pan.confidentCount == 3)
        #expect(abs(pan.confidentMedianShift - 260) < 0.01)
    }

    @Test
    func confidentSummaryWhenNoBlockIsConfidentThenIsZeroAndCountsNothing() {
        // Given / When
        let pan = FramePan(
            shifts: (0..<FramePan.blockCount).map { _ in FramePan.Shift(x: 0, y: 0, explained: 0) }
        )

        // Then: 没有可信块时中位数为 0——比任何正阈值都小的取值不会误触发拒绝插值
        #expect(pan.confidentCount == 0)
        #expect(pan.confidentMedianShift == 0)
    }

    @Test
    func cameraPanWhenTheWrongBlockCountComesInThenIsNil() {
        // Given: 着色器还没跑（或者画面太小没跑）时不会有位移；真给了数目不对的也不该按块数去取
        let pan = FramePan(shifts: [FramePan.Shift(x: -300, y: 0, explained: 1)])

        // When / Then
        #expect(pan.cameraPan() == nil)
    }
}

private extension FramePanTests {
    /// 只看位移的两个分量
    func move(_ shift: FramePan.Shift) -> SIMD2<Double> {
        move(shift.x, shift.y)
    }

    func move(_ x: Double, _ y: Double) -> SIMD2<Double> {
        SIMD2<Double>(x, y)
    }
}
