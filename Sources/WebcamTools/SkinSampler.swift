import CoreVideo
import Vision
import WhiteBalance

/// 肌の色の測定結果と、どこから取ったか
struct SkinSample: Sendable {
    enum Source: Sendable {
        case face
        case hand
    }

    let source: Source
    let color: SkinColor
}

/// 色を測った場所。プレビューに重ねて見せるためのもの。
struct SampleRegion: Equatable, Sendable {
    let source: SkinSample.Source
    /// 映像に対する位置。左上が原点で 0〜1。
    let rect: CGRect
    /// ホワイトバランスの基準に使ったか。肌に見えない色などで外したら false。
    let used: Bool
}

/// 1フレームの解析結果
struct SkinAnalysis: Sendable {
    /// 基準に使う肌の色。見つからなければ nil。
    let sample: SkinSample?
    /// 色を測った場所すべて。使わなかった場所も含む。
    let regions: [SampleRegion]
    /// 映像の大きさ（ピクセル）
    let frameSize: CGSize
}

/// 映像の1フレームから肌の色を測る。まず顔を探し、なければ手を探す。
/// 1つのキュー（映像のキュー）からだけ呼ぶこと。
final class SkinSampler {
    private let faceRequest = VNDetectFaceRectanglesRequest()
    private let handRequest: VNDetectHumanHandPoseRequest = {
        let request = VNDetectHumanHandPoseRequest()
        request.maximumHandCount = 2
        return request
    }()

    /// 顔として採用する最小の大きさ（画面に対する面積比）
    private static let minFaceArea = 0.004
    /// 手の検出は、手ではないものを拾うことがある（実機の記録で確認）。厳しめにする。
    private static let minHandConfidence: Float = 0.5
    private static let minJointConfidence: Float = 0.5
    /// 両手の色の差（logRB）がこれを超えたら、どちらも使わない
    private static let maxHandDisagreement = 0.15

    func analyze(_ pixelBuffer: CVPixelBuffer) -> SkinAnalysis {
        let width = Double(CVPixelBufferGetWidth(pixelBuffer))
        let height = Double(CVPixelBufferGetHeight(pixelBuffer))
        let frameSize = CGSize(width: width, height: height)
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA, width > 0, height > 0 else {
            return SkinAnalysis(sample: nil, regions: [], frameSize: frameSize)
        }
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        var regions: [SampleRegion] = []

        if let color = faceColor(handler, pixelBuffer, width, height, &regions) {
            return SkinAnalysis(sample: SkinSample(source: .face, color: color), regions: regions, frameSize: frameSize)
        }
        if let color = handColor(handler, pixelBuffer, width, height, &regions) {
            return SkinAnalysis(sample: SkinSample(source: .hand, color: color), regions: regions, frameSize: frameSize)
        }
        return SkinAnalysis(sample: nil, regions: regions, frameSize: frameSize)
    }

    // MARK: - 顔

    private func faceColor(
        _ handler: VNImageRequestHandler, _ pb: CVPixelBuffer, _ w: Double, _ h: Double,
        _ regions: inout [SampleRegion]
    ) -> SkinColor? {
        guard (try? handler.perform([faceRequest])) != nil,
              let face = faceRequest.results?.max(by: { area($0.boundingBox) < area($1.boundingBox) }),
              area(face.boundingBox) >= Self.minFaceArea
        else { return nil }

        // Vision の座標は左下が原点で 0〜1。顔の枠はおおよそ眉からあごまで。
        // 目の下から口の上までの帯（頬と鼻）だけ使う。髪・目・口・背景を避ける。
        let box = face.boundingBox
        let region = CGRect(
            x: box.minX + 0.20 * box.width,
            y: box.minY + 0.28 * box.height,
            width: 0.60 * box.width,
            height: 0.40 * box.height)
        let pixels = toPixels(region, w, h)
        let color = medianColor(pb, pixelRect: pixels).flatMap { $0.isPlausibleSkin ? $0 : nil }
        regions.append(SampleRegion(source: .face, rect: normalized(pixels, w, h), used: color != nil))
        return color
    }

    // MARK: - 手

    private func handColor(
        _ handler: VNImageRequestHandler, _ pb: CVPixelBuffer, _ w: Double, _ h: Double,
        _ regions: inout [SampleRegion]
    ) -> SkinColor? {
        guard (try? handler.perform([handRequest])) != nil, let hands = handRequest.results else { return nil }

        var candidates: [(rect: CGRect, color: SkinColor?)] = []
        for hand in hands where hand.confidence >= Self.minHandConfidence {
            guard let points = try? hand.recognizedPoints(.all),
                  let wrist = points[.wrist], wrist.confidence >= Self.minJointConfidence
            else { continue }
            let knuckleNames: [VNHumanHandPoseObservation.JointName] = [.indexMCP, .middleMCP, .ringMCP, .littleMCP]
            let knuckles = knuckleNames.compactMap { points[$0] }.filter { $0.confidence >= Self.minJointConfidence }
            guard knuckles.count >= 3 else { continue }

            // 手の甲（または手のひら）の中心 = 手首と指のつけ根の中間。ピクセル座標で計算する。
            let wristPx = CGPoint(x: wrist.location.x * w, y: (1 - wrist.location.y) * h)
            let knucklePx = knuckles.map { CGPoint(x: $0.location.x * w, y: (1 - $0.location.y) * h) }
            let kx = knucklePx.map(\.x).reduce(0, +) / Double(knucklePx.count)
            let ky = knucklePx.map(\.y).reduce(0, +) / Double(knucklePx.count)
            let center = CGPoint(x: (wristPx.x + kx) / 2, y: (wristPx.y + ky) / 2)
            let palmLength = hypot(kx - wristPx.x, ky - wristPx.y)
            // 手の中心の小さな範囲だけ。広く取ると机や袖が混ざる。
            let half = max(6, palmLength * 0.18)
            let rect = CGRect(x: center.x - half, y: center.y - half, width: half * 2, height: half * 2)

            let color = medianColor(pb, pixelRect: rect).flatMap { $0.isPlausibleSkin ? $0 : nil }
            candidates.append((rect, color))
        }

        let colors = candidates.compactMap(\.color)
        var result: SkinColor?
        switch colors.count {
        case 0:
            result = nil
        case 1:
            result = colors[0]
        default:
            // 両手が見えているなら、同じ色のはず。食い違うなら、どちらかは手ではない。信用しない。
            let a = colors[0], b = colors[1]
            if abs(a.logRB - b.logRB) <= Self.maxHandDisagreement {
                result = SkinColor(r: (a.r + b.r) / 2, g: (a.g + b.g) / 2, b: (a.b + b.b) / 2)
            }
        }

        for candidate in candidates {
            regions.append(
                SampleRegion(
                    source: .hand, rect: normalized(candidate.rect, w, h),
                    used: result != nil && candidate.color != nil))
        }
        return result
    }

    // MARK: - 画素の読み取り

    private func area(_ rect: CGRect) -> Double { rect.width * rect.height }

    /// Vision の正規化座標（左下原点）を、ピクセル座標（左上原点）に直す
    private func toPixels(_ rect: CGRect, _ w: Double, _ h: Double) -> CGRect {
        CGRect(x: rect.minX * w, y: (1 - rect.maxY) * h, width: rect.width * w, height: rect.height * h)
    }

    /// ピクセル座標（左上原点）を 0〜1 に直す
    private func normalized(_ rect: CGRect, _ w: Double, _ h: Double) -> CGRect {
        CGRect(x: rect.minX / w, y: rect.minY / h, width: rect.width / w, height: rect.height / h)
    }

    /// 範囲内の画素のRGB中央値。暗すぎ・明るすぎの画素は捨てる。
    /// 中央値なので、眼鏡・ひげ・影・指輪などが少し混ざっても影響を受けにくい。
    private func medianColor(_ pb: CVPixelBuffer, pixelRect: CGRect) -> SkinColor? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let width = CVPixelBufferGetWidth(pb), height = CVPixelBufferGetHeight(pb)
        let rowBytes = CVPixelBufferGetBytesPerRow(pb)

        let x0 = max(0, Int(pixelRect.minX)), x1 = min(width, Int(pixelRect.maxX))
        let y0 = max(0, Int(pixelRect.minY)), y1 = min(height, Int(pixelRect.maxY))
        guard x1 - x0 >= 8, y1 - y0 >= 8 else { return nil }

        // 多くても 48x48 点ほどに間引く
        let stepX = max(1, (x1 - x0) / 48), stepY = max(1, (y1 - y0) / 48)
        var rs: [UInt8] = [], gs: [UInt8] = [], bs: [UInt8] = []
        rs.reserveCapacity(2500)
        gs.reserveCapacity(2500)
        bs.reserveCapacity(2500)

        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var y = y0
        while y < y1 {
            let row = bytes + y * rowBytes
            var x = x0
            while x < x1 {
                let p = row + x * 4 // BGRA
                let b = p[0], g = p[1], r = p[2]
                let luma = (299 * Int(r) + 587 * Int(g) + 114 * Int(b)) / 1000
                if luma >= 40, luma <= 235, max(r, g, b) < 250 {
                    rs.append(r)
                    gs.append(g)
                    bs.append(b)
                }
                x += stepX
            }
            y += stepY
        }
        guard rs.count >= 40 else { return nil }
        return SkinColor(r: median(&rs), g: median(&gs), b: median(&bs))
    }

    private func median(_ values: inout [UInt8]) -> Double {
        values.sort()
        return Double(values[values.count / 2])
    }
}
