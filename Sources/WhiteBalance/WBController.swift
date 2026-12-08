import Foundation

/// 肌の色の測定値。r/g/b は 0〜255 の中央値。
public struct SkinColor: Equatable, Sendable {
    public let r: Double
    public let g: Double
    public let b: Double

    public init(r: Double, g: Double, b: Double) {
        self.r = r
        self.g = g
        self.b = b
    }

    /// 青〜アンバー軸の位置。大きいほど暖かい（赤が強く青が弱い）。
    /// 色温度の設定を変えると、ほぼこの値だけが動く。
    public var logRB: Double { log(max(r, 1) / max(b, 1)) }

    /// 肌としてありえる色か。色かぶりがあっても通るように判定する。
    ///
    /// 色温度のずれは赤と青を逆向きに動かし、緑はほぼ動かさない。
    /// だから肌の緑は、どんな色かぶりでも赤と青の間にいる。
    ///   - 緑が一番強い → 緑や黄緑の物体（マットなど）
    ///   - 緑が極端に弱い → マゼンタの物体
    ///   - 色が濃すぎる、ほぼ真っ黒な成分がある → 木や濃い色の物体、影
    public var isPlausibleSkin: Bool {
        let hi = max(r, b), lo = min(r, b)
        if g > hi * 1.03 { return false }
        if g < lo * 0.82 { return false }
        let top = max(hi, g), bottom = min(lo, g)
        if bottom < 8 { return false }
        if (top - bottom) / top > 0.85 { return false }
        return true
    }
}

/// 肌の色が目標に近づくように、色温度の設定を少しずつ動かす制御器。
///
/// カメラの色温度設定は「光源の色温度」の指定。上げると映像は暖かくなる。
/// 光の色の変化は色温度の逆数（mired = 1e6 / K）にほぼ比例するので、mired で動かす。
///
/// 実機（Anker C200）の記録からわかったこと：
///   - 肌の logRB は 1 mired あたり約 0.008 動く
///   - 手の検出は、たまに手ではない場所の色を拾う
/// これを踏まえて、次の3つを守る。
///   1. 設定を変える前の測定値は、変えた後の判断に混ぜない
///   2. 1枚だけでは動かない。続けて2枚が同じことを言ったら動く
///   3. 目標の近くでは止まる。小さなゆらぎでは動き出さない
public struct WBController: Sendable {
    public enum Limit: Equatable, Sendable {
        case upper // 上限に張りついた。まだ青い
        case lower // 下限に張りついた。まだ赤い
    }

    public struct Output: Equatable, Sendable {
        /// 新しい色温度。変える必要がなければ nil。
        public let kelvin: Int?
        /// 目標との差。正なら「もっと暖かくしたい」。
        public let error: Double
        /// 範囲の端に当たって、これ以上直せないとき
        public let limit: Limit?
    }

    /// 自然な光の下での肌の logRB。ColorChecker の肌色パッチで 0.40〜0.53。
    public var target = 0.45
    /// 止まっている状態から動き出す差
    public var engage = 0.05
    /// 動いている状態から止まる差。engage より小さくして、目標の真ん中近くで止める。
    public var release = 0.025
    /// 誤差1あたり何 mired 動かすか。実機の感度 0.008/mired に対して、1回で誤差の約6割を詰める。
    public var gain = 70.0
    /// 1回の更新で動かす上限（mired）
    public var maxStep = 18.0
    /// 続けて2枚の測定がこの差以内なら「同じことを言っている」とみなす
    public var agreement = 0.10
    /// 止まっている間、何枚の平均で判断するか
    public var window = 4

    /// 今の色温度設定になってからの測定値
    private var samples: [Double] = []
    private var lastKelvin: Int?
    private var adjusting = false

    public init() {}

    /// 基準を見失ったときに呼ぶ。古い測定値を捨てる。
    public mutating func reset() {
        samples.removeAll()
        lastKelvin = nil
        adjusting = false
    }

    /// - Parameters:
    ///   - logRB: 肌の測定値。今の色温度設定が映像に反映された後のもの。
    ///   - currentKelvin: 今の色温度設定
    ///   - range: カメラが受けつける範囲
    ///   - bias: 好みの補正。正で暖かめ。
    public mutating func update(logRB: Double, currentKelvin: Int, range: ClosedRange<Int>, bias: Double = 0) -> Output {
        // 設定が変わったら（自分で変えた場合も、外から変えられた場合も）、前の測定値は使えない
        if lastKelvin != currentKelvin {
            samples.removeAll()
            lastKelvin = currentKelvin
        }
        samples.append(logRB)
        if samples.count > window { samples.removeFirst(samples.count - window) }

        let goal = target + bias
        guard samples.count >= 2 else { return Output(kelvin: nil, error: goal - logRB, limit: nil) }

        // 直近2枚が食い違うなら、どちらかが外れ値。新しい方から数え直す。
        if abs(samples[samples.count - 1] - samples[samples.count - 2]) > agreement {
            samples = [logRB]
            return Output(kelvin: nil, error: goal - logRB, limit: nil)
        }

        let value = samples.reduce(0, +) / Double(samples.count)
        let error = goal - value
        guard abs(error) > (adjusting ? release : engage) else {
            adjusting = false
            return Output(kelvin: nil, error: error, limit: nil)
        }

        let step = max(-maxStep, min(maxStep, gain * error))
        let mired = 1e6 / Double(currentKelvin) - step // 暖かくする = 色温度を上げる = mired を下げる
        var kelvin = Int((1e6 / mired / 10).rounded()) * 10
        kelvin = max(range.lowerBound, min(range.upperBound, kelvin))

        if kelvin == currentKelvin {
            // 動かしたいのに動かせないのは、範囲の端にいるとき
            adjusting = false
            let limit: Limit? =
                currentKelvin >= range.upperBound && error > 0 ? .upper
                : currentKelvin <= range.lowerBound && error < 0 ? .lower
                : nil
            return Output(kelvin: nil, error: error, limit: limit)
        }

        adjusting = true
        samples.removeAll()
        lastKelvin = kelvin
        return Output(kelvin: kelvin, error: error, limit: nil)
    }
}
