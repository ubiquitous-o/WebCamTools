import AVFoundation
import AppKit
import CUVC
import Combine
import ServiceManagement

/// コントロール名（CUVC の名前と一致させる）
enum Ctl {
    static let wbAuto = "white_balance_temperature_auto"
    static let wbTemp = "white_balance_temperature"
    static let aeMode = "auto_exposure_mode"
    static let exposure = "exposure_time_absolute"
    static let focusAuto = "focus_auto"
    static let focus = "focus_absolute"
    static let zoom = "zoom_absolute"
    static let brightness = "brightness"
    static let contrast = "contrast"
    static let saturation = "saturation"
    static let sharpness = "sharpness"
    static let gamma = "gamma"
    static let powerLine = "power_line_frequency"

    /// カメラのコントロールではない。スマートWB（自作オートWB）がONかどうかを、
    /// 他の設定と同じ辞書に入れて保存・プリセット化するためのキー。
    static let smartWB = "smart_wb"

    /// アプリが管理するコントロール。書き込む順番でもある（自動/手動の切り替えが先）。
    static let managed = [
        wbAuto, aeMode, focusAuto,
        wbTemp, exposure, focus,
        zoom, brightness, contrast, saturation, sharpness, gamma, powerLine,
    ]

    /// min/max を持つもの
    static let ranged: Set<String> = [
        wbTemp, exposure, focus, zoom, brightness, contrast, saturation, sharpness, gamma, powerLine,
    ]

    /// 自動モード中は書いても意味がないもの
    static let dependent: Set<String> = [wbTemp, exposure, focus]
}

/// ホワイトバランスの決め方
enum WBMode: Hashable {
    /// 自作オートWB。映像の肌の色を見て、アプリが色温度を動かす。
    case smart
    /// カメラ内蔵の自動WBに任せる。パネルからは選べない（内蔵の自動WBが苦手な場面のための
    /// アプリなので、選択肢から外した）。初めてつないだカメラや昔のプリセットで、この状態にはなりうる。
    case camera
    /// 色温度を手で決める
    case manual
}

/// つながっているUSBカメラ1台
struct CameraInfo: Identifiable, Hashable {
    let vendorID: Int32
    let productID: Int32
    let name: String
    /// AVFoundation での識別子。映像を開くときに使う。
    let uniqueID: String

    /// 設定とプリセットを分ける単位。機種（vendor:product）ごと。
    /// 同じ機種を買い替えても、設定はそのまま引き継がれる。
    var id: String { String(format: "%04x:%04x", vendorID, productID) }

    /// 今つながっている外付けカメラのうち、UVCのもの。
    /// UVCカメラの modelID は "UVC Camera VendorID_10522 ProductID_13161" の形。
    /// 内蔵カメラ、iPhone、仮想カメラ（OBSなど）はこの形ではないので入らない。
    static func discover() -> [CameraInfo] {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external], mediaType: .video, position: .unspecified)
        var seen: Set<String> = []
        var found: [CameraInfo] = []
        for device in session.devices {
            guard let ids = parseIDs(device.modelID) else { continue }
            let info = CameraInfo(
                vendorID: ids.vendor, productID: ids.product,
                name: device.localizedName, uniqueID: device.uniqueID)
            // 同じ機種が2台あっても、扱うのは1台目だけ
            if seen.insert(info.id).inserted { found.append(info) }
        }
        return found
    }

    static func parseIDs(_ modelID: String) -> (vendor: Int32, product: Int32)? {
        var vendor: Int32?, product: Int32?
        for part in modelID.split(separator: " ") {
            if part.hasPrefix("VendorID_") { vendor = Int32(part.dropFirst("VendorID_".count)) }
            if part.hasPrefix("ProductID_") { product = Int32(part.dropFirst("ProductID_".count)) }
        }
        guard let vendor, let product else { return nil }
        return (vendor, product)
    }
}

/// カメラ1機種ぶんの保存データ
private struct StoredCamera: Codable {
    var name: String
    var desired: [String: Int] = [:]
    var presets: [String: [String: Int]] = [:]
    var warmthBias: Double = 0
}

/// カメラの状態と「こうあってほしい設定」を持つ。
/// すべてメインスレッドで動く（タイマーもSwiftUIのコールバックもメイン）。
final class CameraModel: ObservableObject {
    private static let storeKey = "cameras.v1"
    private static let lastCameraKey = "lastCamera"
    private static let pollInterval: TimeInterval = 3
    /// スマートWBの「好み」の調整幅
    static let warmthBiasRange = -0.25...0.25

    /// 今つながっているUVCカメラ
    @Published private(set) var cameras: [CameraInfo] = []
    /// 今扱っているカメラ
    @Published private(set) var selected: CameraInfo?
    /// 選んだカメラを制御できているか
    @Published private(set) var connected = false
    /// スマートWB（自作オートWB）がONか
    @Published private(set) var smartWB = false
    /// スマートWBの好み。正で暖かめ、負で冷ため。カメラごと。
    @Published var warmthBias: Double = 0 {
        didSet { if warmthBias != oldValue { saveState() } }
    }
    @Published private(set) var values: [String: Int] = [:]
    @Published private(set) var ranges: [String: ClosedRange<Int>] = [:]
    /// 今のカメラのプリセット
    @Published private(set) var presets: [String: [String: Int]] = [:]
    @Published private(set) var launchAtLogin = false
    @Published var message: String?

    /// 全カメラの保存データ。キーは CameraInfo.id。
    private var store: [String: StoredCamera] = [:]
    /// 今のカメラについて、ユーザーが決めた設定。カメラがこれからずれたら書き戻す。
    private var desired: [String: Int] = [:]
    /// 書いても反映されなかったコントロール。ユーザーが触るまで書き戻しを止める。
    private var stuck: Set<String> = []
    private var camera: UVCCamera?
    /// このカメラが「自動露出」として使う値（UVCのビットマスク）
    private var aeAutoValue = 8
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private let log = AutoWBLog.shared
    /// カメラの既定値。効き目が消えたカメラは、この値で動いているとみなす。
    private var defaults: [String: Int] = [:]
    /// 前回見たとき、カメラの映像がどこかで動いていたか
    private var wasRunning = false
    /// 最後に設定を適用し直した時刻。直後の映像は色が落ち着いていない。
    private(set) var lastReassert = Date.distantPast

    init() {
        loadStore()
        launchAtLogin = SMAppService.mainApp.status == .enabled

        let t = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t

        // スリープ復帰でカメラが初期化されることがある。すぐ確認する。
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.stuck.removeAll()
            self?.tick()
        }

        tick()
    }

    // MARK: - 状態の読み出し

    var isWBAuto: Bool { values[Ctl.wbAuto] == 1 }
    var isExposureAuto: Bool { (values[Ctl.aeMode] ?? aeAutoValue) != 1 }
    var isFocusAuto: Bool { values[Ctl.focusAuto] == 1 }
    var presetNames: [String] { presets.keys.sorted() }
    var wbMode: WBMode { smartWB ? .smart : (isWBAuto ? .camera : .manual) }
    /// このカメラがそのコントロールを持っているか
    func has(_ name: String) -> Bool { values[name] != nil }

    // MARK: - カメラの選択

    /// 扱うカメラを切り替える。設定とプリセットもそのカメラのものに切り替わる。
    func select(_ info: CameraInfo) {
        guard info.id != selected?.id else { return }
        disconnect()
        selected = info
        UserDefaults.standard.set(info.id, forKey: Self.lastCameraKey)
        connect()
    }

    // MARK: - ユーザー操作

    func set(_ name: String, _ value: Int) {
        guard let camera else { return }
        var v = value
        if let r = ranges[name] { v = min(max(v, r.lowerBound), r.upperBound) }
        if desired[name] == v && values[name] == v { return }
        desired[name] = v
        stuck.remove(name)
        saveState()
        if camera.set(name, v) {
            values[name] = v
            message = nil
        } else {
            message = "書き込み失敗: \(name)"
        }
    }

    func setWBMode(_ mode: WBMode) {
        guard camera != nil else { return }
        let smart = mode == .smart
        desired[Ctl.smartWB] = smart ? 1 : 0
        saveState()
        // スマートWBはカメラ内蔵の自動を切って、アプリが色温度を書く
        setWBAuto(mode == .camera)
        if smartWB != smart { smartWB = smart }
    }

    /// スマートWBが決めた色温度を書く。スマートWBがONのときだけ効く。
    func setSmartTemperature(_ kelvin: Int) {
        guard smartWB, let camera else { return }
        var k = kelvin
        if let r = ranges[Ctl.wbTemp] { k = min(max(k, r.lowerBound), r.upperBound) }
        guard values[Ctl.wbTemp] != k else { return }
        desired[Ctl.wbTemp] = k
        stuck.remove(Ctl.wbTemp)
        saveState()
        if camera.set(Ctl.wbTemp, k) { values[Ctl.wbTemp] = k }
    }

    private func setWBAuto(_ on: Bool) {
        set(Ctl.wbAuto, on ? 1 : 0)
        if !on { forceWrite(Ctl.wbTemp) }
    }

    func setExposureAuto(_ on: Bool) {
        set(Ctl.aeMode, on ? aeAutoValue : 1)
        if !on { forceWrite(Ctl.exposure) }
    }

    func setFocusAuto(_ on: Bool) {
        set(Ctl.focusAuto, on ? 1 : 0)
        if !on { forceWrite(Ctl.focus) }
    }

    func resetToDefaults() {
        guard let camera else { return }
        for name in Ctl.managed where camera.supports(name) {
            switch name {
            case Ctl.wbAuto: desired[name] = 0 // 下でスマートWBにする
            case Ctl.focusAuto: desired[name] = 1
            case Ctl.aeMode: desired[name] = aeAutoValue
            case Ctl.powerLine: continue // 地域の電源周波数に合わせた設定。既定値に戻さない
            default:
                if let d = camera.get(name, CUVC_REQ_DEF) { desired[name] = d }
            }
        }
        // WBの既定はスマート。カメラ内蔵の自動WBはパネルから選べないので、そこには戻さない。
        desired[Ctl.smartWB] = 1
        commitDesired()
    }

    // MARK: - プリセット（カメラごと）

    func savePreset(_ name: String) {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, selected != nil else { return }
        var snapshot: [String: Int] = [:]
        for name in Ctl.managed {
            if let v = desired[name] ?? values[name] { snapshot[name] = v }
        }
        snapshot[Ctl.smartWB] = smartWB ? 1 : 0
        presets[key] = snapshot
        saveState()
    }

    func applyPreset(_ name: String) {
        guard let preset = presets[name] else { return }
        for (k, v) in preset { desired[k] = v }
        commitDesired()
    }

    func deletePreset(_ name: String) {
        presets[name] = nil
        saveState()
    }

    // MARK: - ログイン時に起動

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            message = nil
        } catch {
            message = "ログイン項目の設定に失敗: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: - カメラとの同期

    /// 定期的に呼ばれる。カメラの抜き差しを見て、接続中ならずれを直す。
    private func tick() {
        // ログイン項目は、システム設定やコマンドラインからも変えられる。表示を合わせる。
        let loginItem = SMAppService.mainApp.status == .enabled
        if loginItem != launchAtLogin { launchAtLogin = loginItem }

        let found = CameraInfo.discover()
        if found != cameras { cameras = found }

        // 今のカメラが抜かれた
        if let current = selected, !found.contains(where: { $0.id == current.id }) {
            disconnect()
            selected = nil
        }
        // 扱うカメラが決まってなければ選ぶ。前回使っていたカメラを優先。
        if selected == nil {
            let preferred = UserDefaults.standard.string(forKey: Self.lastCameraKey)
            selected = found.first { $0.id == preferred } ?? found.first
        }
        guard selected != nil else { return }

        guard camera != nil else {
            connect()
            return
        }
        guard let current = readAll() else {
            disconnect()
            return
        }
        // 映像が動き出した。止まっている間に設定の効き目が消えているかもしれない。
        let running = selected.map { CameraUse.isRunningSomewhere(uniqueID: $0.uniqueID) } ?? false
        let started = running && !wasRunning
        if running != wasRunning { log.event(running ? "映像が動き出した" : "映像が止まった") }
        wasRunning = running
        // 適用し直したときは、そこで読み直している。手元の current はもう古い。
        if started, reassert(reason: "映像が動き出した") { return }

        if hasDrift(current) {
            note("カメラの設定がずれた。書き戻す")
            apply()
            let after = readAll() ?? current
            markStuck(after)
            values = after
        } else if current != values {
            values = current
        }
    }

    private func connect() {
        guard let info = selected,
              let cam = UVCCamera(vendorID: info.vendorID, productID: info.productID)
        else { return }
        camera = cam

        var r: [String: ClosedRange<Int>] = [:]
        for name in Ctl.managed where Ctl.ranged.contains(name) {
            if let lo = cam.get(name, CUVC_REQ_MIN), let hi = cam.get(name, CUVC_REQ_MAX), lo < hi {
                r[name] = lo...hi
            }
        }

        guard let current = readAll() else {
            camera = nil
            return
        }

        // 自動露出に使う値を決める。今が自動ならその値、手動ならカメラの対応モードから選ぶ。
        if let mode = current[Ctl.aeMode], mode != 1 {
            aeAutoValue = mode
        } else if let modes = cam.get(Ctl.aeMode, CUVC_REQ_RES) {
            aeAutoValue = [8, 2, 4].first { modes & $0 != 0 } ?? 8
        }

        // このカメラの保存データを読む
        let saved = store[info.id]
        desired = saved?.desired ?? [:]
        presets = saved?.presets ?? [:]
        warmthBias = saved?.warmthBias ?? 0

        ranges = r
        defaults = [:]
        for name in Ctl.managed where Ctl.ranged.contains(name) {
            if let d = cam.get(name, CUVC_REQ_DEF) { defaults[name] = d }
        }
        stuck.removeAll()
        if desired.isEmpty {
            // このカメラは初めて。今の状態をそのまま採用する。何も変えない。
            desired = current
            values = current
            saveState()
            note("\(info.name) に接続。今のカメラ設定を採用")
        } else {
            apply()
            let after = readAll() ?? current
            markStuck(after)
            values = after
            note("\(info.name) に接続。保存した設定を適用")
        }
        smartWB = desired[Ctl.smartWB] == 1
        connected = true
    }

    private func disconnect() {
        guard camera != nil || connected else { return }
        note("切断")
        camera = nil
        wasRunning = false
        connected = false
        smartWB = false
        values = [:]
        ranges = [:]
        desired = [:]
        presets = [:]
        stuck.removeAll()
    }

    private func readAll() -> [String: Int]? {
        guard let camera else { return nil }
        var out: [String: Int] = [:]
        for name in Ctl.managed {
            if let v = camera.get(name) { out[name] = v }
        }
        return out.isEmpty ? nil : out
    }

    /// そのコントロールが今の設定で効くか（自動モード中の手動値は効かない）
    private func isActive(_ name: String) -> Bool {
        switch name {
        case Ctl.wbTemp: return desired[Ctl.wbAuto] == 0
        case Ctl.exposure: return desired[Ctl.aeMode] == 1
        case Ctl.focus: return desired[Ctl.focusAuto] == 0
        default: return true
        }
    }

    private func hasDrift(_ current: [String: Int]) -> Bool {
        for name in Ctl.managed where isActive(name) && !stuck.contains(name) {
            if let want = desired[name], let have = current[name], want != have { return true }
        }
        return false
    }

    private func markStuck(_ current: [String: Int]) {
        for name in Ctl.managed where isActive(name) {
            if let want = desired[name], let have = current[name], want != have {
                note("\(name) が反映されない (指定 \(want), 実際 \(have))")
                stuck.insert(name)
            }
        }
    }

    /// desired をカメラに書く
    private func apply() {
        guard let camera else { return }
        for name in Ctl.managed where camera.supports(name) && isActive(name) {
            guard var want = desired[name] else { continue }
            if let r = ranges[name] { want = min(max(want, r.lowerBound), r.upperBound) }
            // 手動値は、自動を切った直後に必ず書き直す。それ以外は違うときだけ書く。
            if Ctl.dependent.contains(name) || camera.get(name) != want {
                camera.set(name, want)
            }
        }
    }

    /// カメラに設定を適用し直す。読み戻した値が合っていても書く。
    ///
    /// 実機で起きたこと: カメラから読んだ値は指定どおり。それなのに映像には効いていない。
    /// 手動WBのはずがカメラ内蔵の自動WBの色で、ズームも指定の倍率になっていなかった。
    /// 読み戻しでは気づけない。パネルで値を動かすと効いた（WBはカメラ自動に入れて戻す、
    /// ズームはスライダーを動かす）。
    ///
    /// 同じ値を書くだけで足りるかは確かめられていない。効いたのは「違う値を書く」操作なので、
    /// ここでもそうする。
    ///   - 自動/手動の切り替え: 手動のものは、一度自動に入れてから手動に戻す
    ///   - 数値: 隣の値を書いてから、指定の値を書く
    ///
    /// 書き込みは遅い（実機で、9項目に約1.8秒）。その間メインスレッドが止まる。
    /// だから、既定値のままの項目は書かない。効き目が消えたカメラは既定値で動いている
    /// （WBは自動、ズームは等倍だった）とみなせば、そこは書かなくても合っている。
    ///
    /// 適用し直したら true。間隔が短すぎて見送ったら false。
    @discardableResult
    func reassert(reason: String, minInterval: TimeInterval = 5) -> Bool {
        guard let camera, Date().timeIntervalSince(lastReassert) >= minInterval else { return false }
        let began = Date()
        lastReassert = began
        stuck.removeAll()

        // 手動にしてあるものを、自動に入れる。自動にしてあるものは触らない
        // （効き目が消えたカメラは自動で動いているので、そのままで合っている）。
        let switches = [(Ctl.wbAuto, 1, 0), (Ctl.aeMode, aeAutoValue, 1), (Ctl.focusAuto, 1, 0)]
        let manual = switches.filter { camera.supports($0.0) && desired[$0.0] == $0.2 }
        for (name, auto, _) in manual { camera.set(name, auto) }
        if !manual.isEmpty { usleep(50_000) }
        for (name, _, off) in manual { camera.set(name, off) }

        var written: [String] = manual.map(\.0)
        for name in Ctl.managed where Ctl.ranged.contains(name) && camera.supports(name) && isActive(name) {
            guard var want = desired[name] else { continue }
            if let r = ranges[name] { want = min(max(want, r.lowerBound), r.upperBound) }
            if Ctl.dependent.contains(name) {
                // 自動から戻した直後の手動値。そのまま書けば新しい値として扱われる。
                camera.set(name, want)
            } else {
                if want == defaults[name] { continue }
                if let near = neighbor(of: want, name: name, camera: camera) { camera.set(name, near) }
                camera.set(name, want)
            }
            written.append(name)
        }
        if let after = readAll() {
            markStuck(after)
            values = after
        }
        // 書き込みには時間がかかる。映像が落ち着くのを待つ起点は、書き終わった今。
        lastReassert = Date()
        note(String(
            format: "設定を適用し直した（%@）: %@（%.1f秒）",
            reason, written.joined(separator: ", "), lastReassert.timeIntervalSince(began)))
        return true
    }

    /// 指定の値のすぐ隣で、範囲に収まる値。なければ nil。
    private func neighbor(of value: Int, name: String, camera: UVCCamera) -> Int? {
        guard let range = ranges[name] else { return nil }
        let step = max(camera.get(name, CUVC_REQ_RES) ?? 1, 1)
        if value + step <= range.upperBound { return value + step }
        if value - step >= range.lowerBound { return value - step }
        return nil
    }

    /// システムのログと、アプリのログファイルの両方に残す
    private func note(_ text: String) {
        NSLog("WebcamTools: \(text)")
        log.event(text)
    }

    /// desired を保存して、カメラに書いて、画面に反映する
    private func commitDesired() {
        stuck.removeAll()
        let smart = desired[Ctl.smartWB] == 1
        if smart { desired[Ctl.wbAuto] = 0 }
        saveState()
        if smartWB != smart { smartWB = smart }
        apply()
        if let after = readAll() {
            markStuck(after)
            values = after
        }
    }

    private func forceWrite(_ name: String) {
        guard let camera, let v = desired[name] ?? values[name] else { return }
        desired[name] = v
        saveState()
        if camera.set(name, v) { values[name] = v }
    }

    // MARK: - 保存

    /// 今のカメラの設定・プリセット・好みを保存する
    private func saveState() {
        guard let info = selected, camera != nil else { return }
        store[info.id] = StoredCamera(name: info.name, desired: desired, presets: presets, warmthBias: warmthBias)
        if let data = try? JSONEncoder().encode(store) {
            UserDefaults.standard.set(data, forKey: Self.storeKey)
        }
    }

    private func loadStore() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.storeKey),
           let decoded = try? JSONDecoder().decode([String: StoredCamera].self, from: data) {
            store = decoded
            return
        }
        // カメラごとに分ける前の保存データ（Anker PowerConf C200 専用だった）を引き継ぐ
        guard let legacy = defaults.dictionary(forKey: "desired") as? [String: Int], !legacy.isEmpty else { return }
        let c200 = CameraInfo(vendorID: 0x291A, productID: 0x3369, name: "Anker PowerConf C200", uniqueID: "")
        store[c200.id] = StoredCamera(
            name: c200.name,
            desired: legacy,
            presets: defaults.dictionary(forKey: "presets") as? [String: [String: Int]] ?? [:],
            warmthBias: defaults.double(forKey: "warmthBias"))
        if let data = try? JSONEncoder().encode(store) {
            defaults.set(data, forKey: Self.storeKey)
            // 新しい形式で保存できた。古いキーはもう読まないので片づける。
            for key in ["desired", "presets", "warmthBias"] { defaults.removeObject(forKey: key) }
            defaults.set(c200.id, forKey: Self.lastCameraKey)
        }
    }
}
