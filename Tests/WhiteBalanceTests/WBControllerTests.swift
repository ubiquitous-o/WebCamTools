import XCTest
@testable import WhiteBalance

final class WBControllerTests: XCTestCase {
    private let range = 2300...6500
    /// 実機（Anker C200）の記録から求めた感度。1 mired あたりの logRB の変化。
    private let measuredSensitivity = 0.0083

    /// 模擬カメラ。肌の logRB は色温度設定の mired に比例して動く、と仮定する。
    /// - skinAt5000K: 色温度 5000K 設定のときの肌の logRB（場面の光で決まる）
    private func skin(at kelvin: Int, sensitivity: Double, skinAt5000K: Double) -> Double {
        skinAt5000K + sensitivity * (1e6 / 5000 - 1e6 / Double(kelvin))
    }

    private struct Run {
        var history: [Int]
        var last: WBController.Output
        var final: Int { history.last! }

        /// 色温度の動きが途中で逆向きになった回数
        var reversals: Int {
            var count = 0, previous = 0
            for (a, b) in zip(history, history.dropFirst()) where a != b {
                let direction = b > a ? 1 : -1
                if previous != 0 && direction != previous { count += 1 }
                previous = direction
            }
            return count
        }
    }

    /// - noise: 測定に足すゆらぎ。回数から決まる値を返す。
    private func simulate(
        sensitivity: Double, skinAt5000K: Double, start: Int, steps: Int = 200, bias: Double = 0,
        noise: (Int) -> Double = { _ in 0 }
    ) -> Run {
        var controller = WBController()
        var kelvin = start
        var history = [kelvin]
        var last = WBController.Output(kelvin: nil, error: 0, limit: nil)
        for i in 0..<steps {
            let measured = skin(at: kelvin, sensitivity: sensitivity, skinAt5000K: skinAt5000K) + noise(i)
            last = controller.update(logRB: measured, currentKelvin: kelvin, range: range, bias: bias)
            if let next = last.kelvin { kelvin = next }
            history.append(kelvin)
        }
        return Run(history: history, last: last)
    }

    private func assertSettled(_ run: Run, file: StaticString = #filePath, line: UInt = #line) {
        let tail = run.history.suffix(30)
        XCTAssertEqual(Set(tail).count, 1, "最後の30回で色温度が動いている: \(Array(tail))", file: file, line: line)
    }

    /// 続けて同じ測定値を与える。1枚では動かないので、動くまで何回か必要。
    private func feed(_ controller: inout WBController, _ logRB: Double, kelvin: Int, times: Int) -> WBController.Output {
        var out = WBController.Output(kelvin: nil, error: 0, limit: nil)
        for _ in 0..<times {
            out = controller.update(logRB: logRB, currentKelvin: kelvin, range: range)
            if out.kelvin != nil { break }
        }
        return out
    }

    // MARK: - 基本の動き

    func testBlueSkinMovesWarmerAndSettles() {
        let run = simulate(sensitivity: 0.004, skinAt5000K: 0.30, start: 5000)
        assertSettled(run)
        XCTAssertGreaterThan(run.final, 5000)
        XCTAssertEqual(skin(at: run.final, sensitivity: 0.004, skinAt5000K: 0.30), 0.45, accuracy: 0.05)
        XCTAssertNil(run.last.limit)
    }

    func testWarmSkinMovesCoolerAndSettles() {
        let run = simulate(sensitivity: 0.004, skinAt5000K: 0.75, start: 5000)
        assertSettled(run)
        XCTAssertLessThan(run.final, 5000)
        XCTAssertEqual(skin(at: run.final, sensitivity: 0.004, skinAt5000K: 0.75), 0.45, accuracy: 0.05)
    }

    func testGoesTheRightWay() {
        var controller = WBController()
        let blue = feed(&controller, 0.10, kelvin: 5000, times: 3)
        XCTAssertGreaterThan(blue.kelvin ?? 0, 5000, "青い肌なら色温度を上げる")

        controller = WBController()
        let warm = feed(&controller, 0.80, kelvin: 5000, times: 3)
        XCTAssertLessThan(warm.kelvin ?? 9999, 5000, "赤い肌なら色温度を下げる")
    }

    func testLeavesGoodSkinAlone() {
        var controller = WBController()
        let out = feed(&controller, 0.46, kelvin: 5200, times: 10)
        XCTAssertNil(out.kelvin)
        XCTAssertNil(out.limit)
    }

    func testStepSizeIsLimited() {
        var controller = WBController()
        let out = feed(&controller, -1.0, kelvin: 5000, times: 3)
        // 18 mired が上限。5000K(200 mired) → 182 mired = 5495K 付近
        XCTAssertEqual(out.kelvin ?? 0, 5495, accuracy: 10)
    }

    func testPositiveBiasSettlesWarmer() {
        let neutral = simulate(sensitivity: 0.004, skinAt5000K: 0.30, start: 5000)
        let warmer = simulate(sensitivity: 0.004, skinAt5000K: 0.30, start: 5000, bias: 0.10)
        XCTAssertGreaterThan(warmer.final, neutral.final)
    }

    // MARK: - 範囲の端

    func testPinsAtUpperLimitWhenStillBlue() {
        let run = simulate(sensitivity: 0.004, skinAt5000K: 0.05, start: 5000)
        XCTAssertEqual(run.final, 6500)
        XCTAssertEqual(run.last.limit, .upper)
    }

    func testPinsAtLowerLimitWhenStillWarm() {
        let run = simulate(sensitivity: 0.004, skinAt5000K: 1.60, start: 5000, steps: 400)
        XCTAssertEqual(run.final, 2300)
        XCTAssertEqual(run.last.limit, .lower)
    }

    // MARK: - 行きすぎ・ふらつきの防止（実機の記録で見つかった問題）

    func testNoReversalAtMeasuredCameraSensitivity() {
        // 実機の最初の場面を再現。4500K設定で肌の logRB が 0.03（とても青い）。
        let skinAt5000K = 0.03 - measuredSensitivity * (1e6 / 5000 - 1e6 / 4500)
        let run = simulate(sensitivity: measuredSensitivity, skinAt5000K: skinAt5000K, start: 4500)
        assertSettled(run)
        XCTAssertEqual(run.reversals, 0, "色温度が行きすぎて戻っている: \(run.history.filter { $0 != 4500 }.prefix(20))")
        XCTAssertEqual(
            skin(at: run.final, sensitivity: measuredSensitivity, skinAt5000K: skinAt5000K), 0.45, accuracy: 0.05)
    }

    func testSettlesWithoutReversalAcrossSensitivities() {
        // カメラの効き具合が違っても暴れないこと。鈍いカメラから、実機の1.4倍敏感なカメラまで。
        for sensitivity in [0.002, 0.004, 0.0083, 0.012] {
            let run = simulate(sensitivity: sensitivity, skinAt5000K: 0.30, start: 4000, steps: 400)
            assertSettled(run)
            XCTAssertEqual(run.reversals, 0, "sensitivity=\(sensitivity)")
            if run.last.limit == nil {
                XCTAssertEqual(
                    skin(at: run.final, sensitivity: sensitivity, skinAt5000K: 0.30), 0.45, accuracy: 0.05,
                    "sensitivity=\(sensitivity)")
            }
        }
    }

    func testSingleOutlierIsIgnored() {
        // 実機の記録にあった外れ値。手ではない濃い茶色を拾って logRB=4.19 になった。
        var controller = WBController()
        let stream: [Double] = [0.45, 0.46, 0.44, 4.19, 0.45, 0.46, 0.44, 0.45]
        for value in stream {
            let out = controller.update(logRB: value, currentKelvin: 5800, range: range)
            XCTAssertNil(out.kelvin, "外れ値1枚で色温度を動かしてはいけない（測定値 \(value)）")
        }
    }

    func testOutlierWhileBlueDoesNotSendItTheWrongWay() {
        // 青い肌を直している途中に外れ値が1枚混ざっても、逆向きには動かない
        var controller = WBController()
        var kelvin = 5000
        for value in [0.20, 0.20, 4.19, 0.25, 0.25] {
            let out = controller.update(logRB: value, currentKelvin: kelvin, range: range)
            if let next = out.kelvin {
                XCTAssertGreaterThan(next, kelvin, "測定値 \(value) で冷たい方へ動いた")
                kelvin = next
            }
        }
        XCTAssertGreaterThan(kelvin, 5000)
    }

    func testSmallNoiseAroundTargetDoesNotMove() {
        // 実機で落ち着いていたときのゆらぎは ±0.03 ほど
        let run = simulate(sensitivity: measuredSensitivity, skinAt5000K: 0.45, start: 5000) { i in
            [0.03, -0.02, 0.01, -0.03, 0.02, 0.0][i % 6]
        }
        XCTAssertEqual(Set(run.history).count, 1, "ゆらぎだけで色温度が動いた")
    }

    func testNoisyApproachSettles() {
        let run = simulate(sensitivity: measuredSensitivity, skinAt5000K: 0.25, start: 5000) { i in
            [0.02, -0.02, 0.01, -0.01, 0.015, -0.015][i % 6]
        }
        assertSettled(run)
        XCTAssertLessThanOrEqual(run.reversals, 1)
    }

    // MARK: - 測定値の扱い

    func testOneSampleIsNotEnough() {
        var controller = WBController()
        XCTAssertNil(controller.update(logRB: 0.10, currentKelvin: 5000, range: range).kelvin)
        XCTAssertNotNil(controller.update(logRB: 0.10, currentKelvin: 5000, range: range).kelvin)
    }

    func testExternalKelvinChangeDiscardsOldSamples() {
        // 色温度が外から変えられたら、前の設定での測定値は数えない
        var controller = WBController()
        XCTAssertNil(controller.update(logRB: 0.10, currentKelvin: 5000, range: range).kelvin)
        XCTAssertNil(controller.update(logRB: 0.10, currentKelvin: 5500, range: range).kelvin)
        XCTAssertNotNil(controller.update(logRB: 0.10, currentKelvin: 5500, range: range).kelvin)
    }

    func testResetForgetsOldSamples() {
        var controller = WBController()
        XCTAssertNil(controller.update(logRB: 0.10, currentKelvin: 5000, range: range).kelvin)
        controller.reset()
        XCTAssertNil(controller.update(logRB: 0.10, currentKelvin: 5000, range: range).kelvin, "リセット後は数え直し")
        XCTAssertNotNil(controller.update(logRB: 0.10, currentKelvin: 5000, range: range).kelvin)
    }

    // MARK: - 肌色の判定

    func testSkinPlausibility() {
        // ColorChecker の肌色パッチ
        XCTAssertTrue(SkinColor(r: 194, g: 150, b: 130).isPlausibleSkin)
        XCTAssertTrue(SkinColor(r: 115, g: 82, b: 68).isPlausibleSkin)
        // 青かぶりした肌、赤かぶりした肌も通す
        XCTAssertTrue(SkinColor(r: 165, g: 150, b: 153).isPlausibleSkin)
        XCTAssertTrue(SkinColor(r: 223, g: 150, b: 110).isPlausibleSkin)
        // 実機で顔・手として正しく測れていた値
        XCTAssertTrue(SkinColor(r: 142, g: 124, b: 138).isPlausibleSkin)
        XCTAssertTrue(SkinColor(r: 157, g: 129, b: 99).isPlausibleSkin)
        XCTAssertTrue(SkinColor(r: 216, g: 178, b: 135).isPlausibleSkin)
        // 緑のカッティングマット、マゼンタの物は落とす
        XCTAssertFalse(SkinColor(r: 60, g: 140, b: 120).isPlausibleSkin)
        XCTAssertFalse(SkinColor(r: 200, g: 60, b: 180).isPlausibleSkin)
        // 実機の記録にあった、手ではない場所の色
        XCTAssertFalse(SkinColor(r: 166, g: 171, b: 120).isPlausibleSkin, "緑が一番強い。肌ではない")
        XCTAssertFalse(SkinColor(r: 66, g: 38, b: 0).isPlausibleSkin, "濃すぎる茶色。肌ではない")
    }

    func testLogRBOfReferenceSkinIsNearTarget() {
        let light = SkinColor(r: 194, g: 150, b: 130).logRB
        let dark = SkinColor(r: 115, g: 82, b: 68).logRB
        XCTAssertEqual(light, 0.40, accuracy: 0.01)
        XCTAssertEqual(dark, 0.53, accuracy: 0.01)
        XCTAssertEqual(WBController().target, (light + dark) / 2, accuracy: 0.03)
    }
}
