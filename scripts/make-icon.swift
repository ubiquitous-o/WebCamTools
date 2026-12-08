#!/usr/bin/env swift
// アプリのアイコン（ウェブカメラの絵）を描く。
// 絵はこのスクリプトがコードで描く。元になる画像ファイルはない。
// 背景は色温度の目盛り（青 → 白 → アンバー）。
//
// 使い方（プロジェクトのルートで実行する）:
//   swift scripts/make-icon.swift
//   → Resources/AppIcon.icns（アプリ用）と docs/icon.png（README用）を作り直す
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
        green: CGFloat((hex >> 8) & 0xff) / 255,
        blue: CGFloat(hex & 0xff) / 255,
        alpha: alpha)
}

// MARK: - 描画の部品

func gradient(_ colors: [CGColor], _ locations: [CGFloat]? = nil) -> CGGradient {
    if let locations {
        return CGGradient(colorsSpace: sRGB, colors: colors as CFArray, locations: locations)!
    }
    return CGGradient(colorsSpace: sRGB, colors: colors as CFArray, locations: nil)!
}

func circle(_ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat) -> CGPath {
    CGPath(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2), transform: nil)
}

extension CGContext {
    /// 形を、上から下（または任意の向き）のグラデーションで塗る。
    func fill(_ path: CGPath, _ colors: [CGColor], locations: [CGFloat]? = nil,
              from: CGPoint? = nil, to: CGPoint? = nil) {
        let box = path.boundingBoxOfPath
        saveGState()
        addPath(path)
        clip()
        drawLinearGradient(
            gradient(colors, locations),
            start: from ?? CGPoint(x: box.midX, y: box.minY),
            end: to ?? CGPoint(x: box.midX, y: box.maxY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        restoreGState()
    }

    /// 形の下に落ちる影だけを描く。scale は 1024 の座標から実ピクセルへの倍率。
    func dropShadow(_ path: CGPath, blur: CGFloat, dy: CGFloat, alpha: CGFloat, scale: CGFloat,
                    color: UInt32 = 0x000000) {
        saveGState()
        // 影のずれは座標変換の影響を受けない。ビットマップは上向きが正なので、下へ落とすには負。
        setShadow(offset: CGSize(width: 0, height: -dy * scale), blur: blur * scale, color: rgb(color, alpha))
        addPath(path)
        setFillColor(rgb(color))
        fillPath()
        restoreGState()
    }
}

// MARK: - アイコン本体

/// 1024×1024 の座標（左上が原点、下向きが正）で描いて、size ピクセルの画像にする。
func renderIcon(size: Int) -> CGImage {
    let ctx = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
        space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(size) / 1024
    ctx.translateBy(x: 0, y: CGFloat(size))
    ctx.scaleBy(x: scale, y: -scale)
    ctx.setAllowsAntialiasing(true)
    ctx.interpolationQuality = .high

    // 背景の板。macOS のアイコンの決まりに合わせて、824×824 の角丸四角を中央に置く。
    // 色は左上の青から右下のアンバーへ。色温度の目盛りと同じ並び。
    let plateRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let plate = CGPath(roundedRect: plateRect, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.dropShadow(plate, blur: 24, dy: 12, alpha: 0.30, scale: scale)
    ctx.fill(plate, [rgb(0x4C9DFF), rgb(0xF6F1EC), rgb(0xFFAA4D)], locations: [0, 0.5, 1],
             from: CGPoint(x: plateRect.minX, y: plateRect.minY),
             to: CGPoint(x: plateRect.maxX, y: plateRect.maxY))
    // 板の上のふちに、細い明るい線を入れて厚みを出す
    ctx.saveGState()
    ctx.addPath(plate)
    ctx.clip()
    ctx.addPath(CGPath(roundedRect: plateRect.offsetBy(dx: 0, dy: 5), cornerWidth: 185, cornerHeight: 185, transform: nil))
    ctx.addPath(CGPath(rect: plateRect.insetBy(dx: -10, dy: -10), transform: nil))
    ctx.setFillColor(rgb(0xFFFFFF, 0.35))
    ctx.fillPath(using: .evenOdd)
    ctx.restoreGState()

    let cx: CGFloat = 512
    let cy: CGFloat = 427      // カメラの頭の中心
    let headR: CGFloat = 228

    // 台座
    let base = CGPath(
        roundedRect: CGRect(x: cx - 170, y: 770, width: 340, height: 56),
        cornerWidth: 28, cornerHeight: 28, transform: nil)
    ctx.dropShadow(base, blur: 18, dy: 10, alpha: 0.28, scale: scale)
    ctx.fill(base, [rgb(0xF4F5F7), rgb(0xC3C8D0)])

    // 首
    let neck = CGMutablePath()
    neck.move(to: CGPoint(x: cx - 44, y: 600))
    neck.addLine(to: CGPoint(x: cx + 44, y: 600))
    neck.addLine(to: CGPoint(x: cx + 66, y: 784))
    neck.addLine(to: CGPoint(x: cx - 66, y: 784))
    neck.closeSubpath()
    ctx.fill(neck, [rgb(0xC9CED6), rgb(0xAEB5BF)], from: CGPoint(x: cx, y: 640), to: CGPoint(x: cx, y: 784))

    // 頭（丸い本体）。ふちと正面でグラデーションの向きを逆にして、丸みを出す
    let head = circle(cx, cy, headR)
    ctx.dropShadow(head, blur: 30, dy: 16, alpha: 0.32, scale: scale)
    ctx.fill(head, [rgb(0xFFFFFF), rgb(0xC6CBD4)])
    ctx.fill(circle(cx, cy, headR - 16), [rgb(0xE9ECF0), rgb(0xFFFFFF)])

    // レンズまわりの黒い輪
    let bezel = circle(cx, cy, 160)
    ctx.fill(bezel, [rgb(0x30343D), rgb(0x0C0E12)])
    ctx.addPath(bezel)
    ctx.setStrokeColor(rgb(0x000000, 0.25))
    ctx.setLineWidth(4)
    ctx.strokePath()

    // レンズのガラス
    ctx.saveGState()
    ctx.addPath(circle(cx, cy, 116))
    ctx.clip()
    ctx.drawRadialGradient(
        gradient([rgb(0x3A82F0), rgb(0x143E96), rgb(0x050D22)], [0, 0.55, 1]),
        startCenter: CGPoint(x: cx - 26, y: cy - 34), startRadius: 0,
        endCenter: CGPoint(x: cx, y: cy), endRadius: 116,
        options: [.drawsAfterEndLocation])
    ctx.restoreGState()
    ctx.addPath(circle(cx, cy, 116))
    ctx.setStrokeColor(rgb(0x000000, 0.6))
    ctx.setLineWidth(5)
    ctx.strokePath()

    // レンズの中の輪と瞳
    ctx.addPath(circle(cx, cy, 78))
    ctx.setStrokeColor(rgb(0xFFFFFF, 0.14))
    ctx.setLineWidth(4)
    ctx.strokePath()
    ctx.addPath(circle(cx, cy, 46))
    ctx.setFillColor(rgb(0x03050A))
    ctx.fillPath()

    // 光の映り込み
    var tilt = CGAffineTransform(translationX: cx - 44, y: cy - 50).rotated(by: -0.55)
    ctx.addPath(CGPath(ellipseIn: CGRect(x: -34, y: -19, width: 68, height: 38), transform: &tilt))
    ctx.setFillColor(rgb(0xFFFFFF, 0.82))
    ctx.fillPath()
    ctx.addPath(circle(cx + 40, cy + 44, 10))
    ctx.setFillColor(rgb(0xFFFFFF, 0.32))
    ctx.fillPath()

    // 動作中のランプ
    let lamp = circle(cx, cy - 193, 11)
    ctx.dropShadow(lamp, blur: 10, dy: 0, alpha: 0.9, scale: scale, color: 0x35D07F)
    ctx.addPath(lamp)
    ctx.setFillColor(rgb(0x35D07F))
    ctx.fillPath()

    return ctx.makeImage()!
}

// MARK: - 書き出し

func writePNG(_ image: CGImage, to path: String) {
    let url = URL(fileURLWithPath: path)
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        fatalError("書き出せない: \(path)")
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("書き出せない: \(path)") }
}

func writeICNS(to output: String) {
    let iconset = ".build/AppIcon.iconset"
    for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
        let suffix = scale == 2 ? "@2x" : ""
        writePNG(renderIcon(size: points * scale), to: "\(iconset)/icon_\(points)x\(points)\(suffix).png")
    }
    let iconutil = Process()
    iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    iconutil.arguments = ["-c", "icns", "-o", output, iconset]
    do {
        try iconutil.run()
    } catch {
        fatalError("iconutil を起動できない: \(error)")
    }
    iconutil.waitUntilExit()
    guard iconutil.terminationStatus == 0 else { fatalError("iconutil が失敗した") }
    print("OK: \(output)")
}

writeICNS(to: "Resources/AppIcon.icns")

// README 用。128ポイントで表示するので、高解像度の画面向けに倍の256ピクセルで作る。
writePNG(renderIcon(size: 256), to: "docs/icon.png")
print("OK: docs/icon.png")
