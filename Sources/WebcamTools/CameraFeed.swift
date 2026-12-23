import AVFoundation
import AppKit
import Combine
import SwiftUI
import WhiteBalance
import os

/// カメラの映像を扱う。役割は2つ。
///   1. パネルのライブプレビュー
///   2. 自作オートWB（スマートWB）のための映像解析
///
/// カメラを開くのは次のときだけ。常駐中にランプがつきっぱなしにはならない。
///   - パネルのプレビューが見えている
///   - スマートWBがONで、他のアプリ（Zoomなど）がカメラを使っている
///
/// macOSは複数アプリでのカメラ共有を許すので、他のアプリの使用中でも映像を取れる。
///
/// 他のアプリの使用は CameraUse（CoreMediaIO）で見る。これは自分の使用も数えるので、
///   - 始まり: 自分が閉じているときに「どこかで動いている」なら、他のアプリが使っている
///   - 終わり: 裏で動いている間は、ときどき自分だけ一瞬閉じて、まだ動いているかを確かめる
final class CameraFeed: NSObject, ObservableObject {
    enum Status: Equatable {
        case idle
        case starting
        case running
        case denied
        case notFound
        case failed(String)
    }

    @Published private(set) var status: Status = .idle
    /// スマートWBの今の様子。パネルに出す。
    @Published private(set) var wbStatus = ""
    /// スマートWBが色を測った場所。プレビューに重ねて見せる。
    @Published private(set) var regions: [SampleRegion] = []
    /// 映像の大きさ。領域をプレビュー上の位置に直すのに使う。
    @Published private(set) var frameSize = CGSize(width: 16, height: 9)
    let session = AVCaptureSession()
    let previewLayer: AVCaptureVideoPreviewLayer

    private static let analysisInterval: CFTimeInterval = 0.5
    private static let pollInterval: TimeInterval = 2
    /// 裏で動いている間、他のアプリがまだ使っているかを確かめる間隔。
    /// 他のアプリがやめてから、長くてこの時間だけランプがついたままになる。
    private static let probeInterval: TimeInterval = 10
    /// 自分が閉じてから「どこも使っていない」に変わるまで待つ上限。
    /// 実機の記録では、閉じた直後（0.00秒）にもう変わっていた。余裕を見てこの長さ。
    /// 他のアプリが使い続けている間は、確かめるたびにこの時間だけ測定が止まる。
    private static let probeWait: TimeInterval = 0.25
    /// 色温度を変えてから、映像に反映されるまで待つ時間。
    /// 実機の記録では、変更の約0.5秒後のフレームにはまだ半分ほどしか反映されていなかった。
    private static let settleTime: TimeInterval = 0.7
    /// 基準を何回続けて見失ったら「基準なし」とするか
    private static let missLimit = 4
    /// 色温度が上限・下限に張りついたまま何回測ったら、カメラに設定を適用し直すか。
    /// 張りつきは、本当に範囲が足りないときにも、カメラが設定を効かせていないときにも起きる。
    /// 映像からは区別できないので、適用し直して確かめる。
    private static let limitKick = 10
    /// その適用し直しの最短間隔。本当に範囲が足りないときに、何度も繰り返さないため。
    private static let limitKickInterval: TimeInterval = 300

    private let model: CameraModel
    private let sessionQueue = DispatchQueue(label: "local.webcamtools.session")
    private let videoQueue = DispatchQueue(label: "local.webcamtools.video")
    private let output = AVCaptureVideoDataOutput()
    private let log = AutoWBLog.shared

    // メインスレッドで使うもの
    private var panelVisible = false
    private var wanted = false
    private var device: AVCaptureDevice?
    private var controller = WBController()
    private var misses = 0
    /// 色温度が上限・下限に張りついたまま、続けて測った回数
    private var atLimit = 0
    private var lastChange = Date.distantPast
    /// 他のアプリが使っているかを確かめている最中。この間、自分のカメラは閉じている。
    private var probing = false
    private var lastProbe = Date.distantPast
    /// 許可がなくて裏で動けない状態か。記録を1回だけにするために覚える。
    private var lastBlocked = false
    private var timer: Timer?
    private var cancellables: Set<AnyCancellable> = []

    // 映像のキューで使うもの
    private let sampler = SkinSampler()
    private var lastAnalysis: CFTimeInterval = 0
    private let analysisEnabled = OSAllocatedUnfairLock(initialState: false)

    init(model: CameraModel) {
        self.model = model
        previewLayer = AVCaptureVideoPreviewLayer(session: session)
        previewLayer.videoGravity = .resizeAspect
        previewLayer.backgroundColor = NSColor.black.cgColor
        super.init()

        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: videoQueue)

        // 他のアプリがカメラを使い始めた/やめたを定期的に見る
        let t = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in self?.evaluate() }
        RunLoop.main.add(t, forMode: .common)
        timer = t

        model.$smartWB.map { _ in () }
            .merge(with: model.$connected.map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.evaluate() }
            .store(in: &cancellables)

        // 扱うカメラが変わったら、映像も開き直す
        model.$selected.map { $0?.uniqueID }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.cameraChanged() }
            .store(in: &cancellables)
    }

    private func cameraChanged() {
        stop()
        device = nil
        controller.reset()
        misses = 0
        atLimit = 0
        setRegions([])
        evaluate()
    }

    /// プレビューのビューが、見えた/隠れたを知らせてくる
    func setVisible(_ visible: Bool) {
        guard panelVisible != visible else { return }
        panelVisible = visible
        // パネルを閉じたら、次の判断ですぐ確かめる
        if !visible { lastProbe = .distantPast }
        evaluate()
    }

    // MARK: - カメラを開くか閉じるかの判断

    private func evaluate() {
        let smart = model.smartWB && model.connected
        analysisEnabled.withLock { $0 = smart }
        if !smart {
            controller.reset()
            misses = 0
            atLimit = 0
            setWBStatus("")
            setRegions([])
        }

        if panelVisible {
            // 確かめている最中なら、終わったときに開き直す
            start(reason: "パネル表示")
            return
        }

        // ここからは裏の動き。スマートWBのためだけにカメラを開く。
        // 許可がないときに裏から許可ダイアログを出さない。パネルを開いたときだけ聞く。
        let authorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        let blocked = smart && !authorized
        if blocked != lastBlocked {
            lastBlocked = blocked
            if blocked { log.event("カメラの許可がない。裏では動けない。プレビューを一度開くと聞かれる") }
        }
        guard smart, authorized else {
            stop()
            setRegions([])
            if smart { setWBStatus("カメラの許可が必要。プレビューを一度開く") }
            return
        }
        guard !probing else { return }

        if wanted {
            if Date().timeIntervalSince(lastProbe) >= Self.probeInterval { probe() }
        } else if let device = currentDevice(), CameraUse.isRunningSomewhere(uniqueID: device.uniqueID) {
            // 自分は閉じている。それでも動いているなら、他のアプリが使っている。
            lastProbe = Date()
            start(reason: "他のアプリがカメラを使用中")
        } else {
            setWBStatus("待機中。カメラが使われると動く")
        }
    }

    /// 他のアプリがまだカメラを使っているかを確かめる。
    /// 自分のカメラを一度閉じて、それでも動いていれば開き直す。動いていなければ閉じたままにする。
    private func probe() {
        guard wanted, !probing, let device = currentDevice() else { return }
        probing = true
        let uniqueID = device.uniqueID
        let session = session
        sessionQueue.async { [weak self] in
            session.stopRunning()
            session.beginConfiguration()
            session.inputs.forEach { session.removeInput($0) }
            session.commitConfiguration()

            // 閉じた直後は、まだ「動いている」と答えるかもしれない。変わるまで少し待つ。
            let began = Date()
            var othersUsing = true
            repeat {
                if !CameraUse.isRunningSomewhere(uniqueID: uniqueID) {
                    othersUsing = false
                    break
                }
                Thread.sleep(forTimeInterval: 0.05)
            } while Date().timeIntervalSince(began) < Self.probeWait
            let waited = Date().timeIntervalSince(began)

            DispatchQueue.main.async {
                self?.probeFinished(othersUsing: othersUsing, waited: waited)
            }
        }
    }

    private func probeFinished(othersUsing: Bool, waited: TimeInterval) {
        probing = false
        lastProbe = Date()
        // 確かめている間に止められた（スマートWBを切った、カメラが変わった）
        guard wanted else { return }
        if panelVisible || othersUsing {
            // 開き直した直後の映像は、明るさが落ち着いていない。少し待ってから測る。
            lastChange = Date()
            run()
        } else {
            wanted = false
            status = .idle
            setRegions([])
            setWBStatus("待機中。カメラが使われると動く")
            log.event(String(format: "他のアプリの使用なし（%.2f秒で確認）。カメラを閉じたままにする", waited))
        }
    }

    private func currentDevice() -> AVCaptureDevice? {
        if let device, device.isConnected { return device }
        device = findDevice()
        return device
    }

    private func start(reason: String) {
        guard !wanted else { return }
        wanted = true
        log.event("カメラを開く（\(reason)）")
        // 確かめている最中は、ここで開かない。終わったときに probeFinished が決める。
        guard !probing else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            run(reassert: true)
        case .notDetermined:
            status = .starting
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.wanted else { return }
                    if granted { self.run(reassert: true) } else { self.status = .denied }
                }
            }
        default:
            status = .denied
        }
    }

    private func stop() {
        guard wanted else { return }
        wanted = false
        status = .idle
        log.event("カメラを閉じる")
        let session = session
        sessionQueue.async {
            session.stopRunning()
            session.beginConfiguration()
            session.inputs.forEach { session.removeInput($0) }
            session.commitConfiguration()
        }
    }

    /// reassert: 開けたら、カメラに設定を適用し直す。止まっていた映像を自分が動かすときに使う。
    /// 確かめのために一瞬閉じて開き直すとき（probe）は、映像は止まっていないので要らない。
    private func run(reassert: Bool = false) {
        guard let device = currentDevice() else {
            status = .notFound
            return
        }
        status = .starting
        let session = session
        let output = output
        sessionQueue.async { [weak self] in
            var failure: String?
            do {
                let input = try AVCaptureDeviceInput(device: device)
                session.beginConfiguration()
                session.inputs.forEach { session.removeInput($0) }
                if session.canAddInput(input) {
                    session.addInput(input)
                    // 小さなプレビューと色の測定には 720p で十分
                    if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
                    if !session.outputs.contains(output), session.canAddOutput(output) {
                        session.addOutput(output)
                    }
                } else {
                    failure = "カメラを開けない"
                }
                session.commitConfiguration()
                if failure == nil { session.startRunning() }
            } catch {
                failure = error.localizedDescription
            }
            DispatchQueue.main.async {
                guard let self, self.wanted else { return }
                self.status = failure.map { .failed($0) } ?? .running
                if let failure { self.log.event("カメラを開けなかった: \(failure)") }
                if failure == nil, reassert { self.model.reassert(reason: "カメラを開いた") }
                // プレビューは左右反転しない。測定に使う映像と同じ向きにして、領域の表示位置を合わせる。
                if let connection = self.previewLayer.connection, connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = false
                }
            }
        }
    }

    private func findDevice() -> AVCaptureDevice? {
        guard let uniqueID = model.selected?.uniqueID else { return nil }
        return AVCaptureDevice(uniqueID: uniqueID)
    }

    // MARK: - スマートWB

    /// 肌の測定結果を受けて、色温度を動かす。メインスレッド。
    private func handle(_ analysis: SkinAnalysis) {
        guard model.smartWB, model.connected,
              let kelvin = model.values[Ctl.wbTemp], let range = model.ranges[Ctl.wbTemp]
        else { return }
        setRegions(analysis.regions)
        if frameSize != analysis.frameSize { frameSize = analysis.frameSize }
        let sample = analysis.sample
        // 変えた直後のフレームは、まだ古い設定の色かもしれない。
        // 色温度を変えた直後も、設定を適用し直した直後も同じ。
        guard Date().timeIntervalSince(max(lastChange, model.lastReassert)) > Self.settleTime else { return }

        guard let sample else {
            misses += 1
            if misses >= Self.missLimit {
                controller.reset()
                setWBStatus("基準なし（顔も手も見えない）。\(kelvin)K を保持")
                log.sample("基準なし K=\(kelvin)")
            }
            return
        }
        misses = 0

        let out = controller.update(
            logRB: sample.color.logRB, currentKelvin: kelvin, range: range, bias: model.warmthBias)
        if let next = out.kelvin {
            model.setSmartTemperature(next)
            lastChange = Date()
        }

        atLimit = out.limit == nil ? 0 : atLimit + 1
        if atLimit >= Self.limitKick {
            atLimit = 0
            if model.reassert(reason: "色温度が端に張りついたまま", minInterval: Self.limitKickInterval) {
                controller.reset()
            }
        }

        let source = sample.source == .face ? "顔" : "手"
        var text = "\(source)を基準に調整中 · \(out.kelvin ?? kelvin)K"
        switch out.limit {
        case .upper: text += "（上限。まだ青い）"
        case .lower: text += "（下限。まだ赤い）"
        case nil: break
        }
        setWBStatus(text)

        let c = sample.color
        log.sample(
            String(
                format: "%@ rgb=(%.0f,%.0f,%.0f) logRB=%.3f error=%+.3f K=%d%@%@",
                source, c.r, c.g, c.b, c.logRB, out.error, kelvin,
                out.kelvin.map { " -> \($0)" } ?? "",
                out.limit == .upper ? " 上限" : out.limit == .lower ? " 下限" : ""),
            force: out.kelvin != nil)
    }

    private func setWBStatus(_ text: String) {
        if wbStatus != text { wbStatus = text }
    }

    private func setRegions(_ next: [SampleRegion]) {
        if regions != next { regions = next }
    }
}

extension CameraFeed: AVCaptureVideoDataOutputSampleBufferDelegate {
    /// 映像のキューで呼ばれる。毎フレーム来るが、解析するのは 0.5 秒に1回だけ。
    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        guard analysisEnabled.withLock({ $0 }) else { return }
        let now = CACurrentMediaTime()
        guard now - lastAnalysis >= Self.analysisInterval else { return }
        lastAnalysis = now
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let analysis = sampler.analyze(pixelBuffer)
        DispatchQueue.main.async { [weak self] in self?.handle(analysis) }
    }
}

/// スマートWBの動きと、カメラへの設定の書き込みを記録する。あとで様子を確認するため。
/// ~/Library/Logs/WebcamTools/autowb.log に書く。映像は記録しない。数値だけ。
final class AutoWBLog {
    /// アプリ全体で1つ。メインスレッドから使う。
    static let shared = AutoWBLog()

    private static let maxBytes = 2_000_000
    private static let sampleInterval: TimeInterval = 2

    private let url: URL
    private var lastSample = Date.distantPast
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private init() {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/WebcamTools", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("autowb.log")
        // 大きくなりすぎたら、起動時に空にする
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
           size > Self.maxBytes {
            try? Data().write(to: url)
        }
    }

    func event(_ text: String) {
        append(text)
    }

    /// 測定の記録。変化があったとき以外は、数秒に1行に間引く。
    func sample(_ text: String, force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastSample) >= Self.sampleInterval else { return }
        lastSample = now
        append(text)
    }

    private func append(_ text: String) {
        guard let data = "\(formatter.string(from: Date())) \(text)\n".data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}

// MARK: - プレビューの表示

/// プレビューの枠。状態に応じたメッセージを重ねる。
struct PreviewPane: View {
    @EnvironmentObject private var feed: CameraFeed
    /// 表示の幅。高さは 16:9 で決まる。
    /// 大きさは固定にする。伸び縮みできる作りだと、パネルの中身が増えたときに
    /// 窓の高さが変わらず、代わりにプレビューが縮む。
    let width: CGFloat
    /// スマートWBが色を測っている場所を重ねて見せるか
    var showRegions = false

    var body: some View {
        ZStack {
            PreviewLayerView(layer: feed.previewLayer) { feed.setVisible($0) }
            if showRegions, feed.status == .running {
                RegionOverlay(regions: feed.regions, frameSize: feed.frameSize)
            }
            if let text = overlayText {
                Text(text)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                    .padding(8)
            }
        }
        .frame(width: width, height: (width * 9 / 16).rounded())
        .background(Color.black)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private var overlayText: String? {
        switch feed.status {
        case .running: return nil
        case .idle, .starting: return "カメラを開いてる…"
        case .denied:
            return "カメラの許可が必要\nシステム設定 → プライバシーとセキュリティ → カメラ で\nWebcamTools をONにする"
        case .notFound: return "カメラが見つからない"
        case .failed(let reason): return "プレビュー失敗\n\(reason)"
        }
    }
}

/// AVCaptureVideoPreviewLayer を載せるビュー。
/// 自分のウインドウが見えているかを監視して、表示/非表示を通知する。
/// スマートWBが色を測った場所を、プレビューの上に枠で描く。
/// 緑 = 基準に使っている。赤 = 測ったが使わなかった（肌に見えない色、両手の色の食い違いなど）。
/// 解析は0.5秒に1回なので、枠は映像より少し遅れて動く。
private struct RegionOverlay: View {
    let regions: [SampleRegion]
    let frameSize: CGSize

    var body: some View {
        GeometryReader { geometry in
            // 映像は枠の中に縦横比を保って収まる。上下か左右に黒帯が出る場合がある。
            let video = AVMakeRect(
                aspectRatio: frameSize.width > 0 && frameSize.height > 0 ? frameSize : CGSize(width: 16, height: 9),
                insideRect: CGRect(origin: .zero, size: geometry.size))
            ForEach(Array(regions.enumerated()), id: \.offset) { _, region in
                let color = region.used ? Color.green : Color.red
                let rect = CGRect(
                    x: video.minX + region.rect.minX * video.width,
                    y: video.minY + region.rect.minY * video.height,
                    width: region.rect.width * video.width,
                    height: region.rect.height * video.height)
                Rectangle()
                    .stroke(color, lineWidth: 1.5)
                    .frame(width: rect.width, height: rect.height)
                    .overlay(alignment: .topLeading) {
                        Text(region.source == .face ? "顔" : "手")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 3)
                            .background(color)
                            .fixedSize()
                            .offset(y: -13)
                    }
                    .position(x: rect.midX, y: rect.midY)
            }
        }
        .allowsHitTesting(false)
    }
}

private struct PreviewLayerView: NSViewRepresentable {
    let layer: AVCaptureVideoPreviewLayer
    let onVisibilityChange: (Bool) -> Void

    func makeNSView(context: Context) -> PreviewNSView {
        let view = PreviewNSView(previewLayer: layer)
        view.onVisibilityChange = onVisibilityChange
        return view
    }

    func updateNSView(_ nsView: PreviewNSView, context: Context) {
        nsView.onVisibilityChange = onVisibilityChange
    }

    static func dismantleNSView(_ nsView: PreviewNSView, coordinator: ()) {
        nsView.tearDown()
    }
}

/// プレビューの層を、自分の層の「子」として載せるビュー。
///
/// 以前は、プレビューの層をビューの層そのものにしていた。その作りで、映像が枠の半分の
/// 大きさで真ん中に描かれることがあった（原因は特定できていない）。プレビューの層は
/// アプリに1つだけで、ビューは作り直されることがある。層の大きさと解像度をAppKit任せに
/// せず、ここで毎回自分で合わせる。
private final class PreviewNSView: NSView {
    var onVisibilityChange: ((Bool) -> Void)?
    private let previewLayer: AVCaptureVideoPreviewLayer
    private var observer: NSObjectProtocol?

    init(previewLayer: AVCaptureVideoPreviewLayer) {
        self.previewLayer = previewLayer
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) は使わない")
    }

    override func layout() {
        super.layout()
        fitPreviewLayer()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitPreviewLayer()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        fitPreviewLayer()
    }

    /// プレビューの層を自分の層に載せて、大きさと解像度を今のビューに合わせる
    private func fitPreviewLayer() {
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // 別のビューに載っていたら、こちらに移る（addSublayer は前の親から外す）
        if previewLayer.superlayer !== layer { layer.addSublayer(previewLayer) }
        previewLayer.setAffineTransform(.identity)
        previewLayer.contentsScale = window?.backingScaleFactor ?? layer.contentsScale
        previewLayer.frame = bounds
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeObserver()
        guard let window else {
            onVisibilityChange?(false)
            return
        }
        fitPreviewLayer()
        // メニューバーのパネルは閉じても破棄されず隠れるだけ。見えているかどうかで判断する。
        observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            // 開くたびに合わせ直す。ずれていても、次に開けば直る。
            self?.fitPreviewLayer()
            self?.report()
        }
        report()
    }

    func tearDown() {
        removeObserver()
        if previewLayer.superlayer === layer { previewLayer.removeFromSuperlayer() }
        onVisibilityChange?(false)
        onVisibilityChange = nil
    }

    private func report() {
        onVisibilityChange?(window?.occlusionState.contains(.visible) ?? false)
    }

    private func removeObserver() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }
}
