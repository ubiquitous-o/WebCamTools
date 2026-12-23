import SwiftUI

/// メニューバーのアイコンを押すと出るパネル
struct ControlPanel: View {
    @EnvironmentObject private var model: CameraModel
    @EnvironmentObject private var feed: CameraFeed
    @State private var presetName = ""
    @AppStorage("showPreview") private var showPreview = true
    @AppStorage("showRegions") private var showRegions = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if model.connected && showPreview {
                // パネルが見えている間だけカメラを開く
                PreviewPane(
                    width: Self.width - Self.padding * 2,
                    showRegions: showRegions && model.wbMode == .smart)
            }
            Divider()
            if model.connected {
                controls
                Divider()
                presetRow
            } else {
                // カメラは見えているのに制御できないのは、UVCの標準コントロールを持たない機種
                Text(model.selected == nil ? "カメラが接続されてない" : "このカメラは制御できない")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            }
            Divider()
            footer
        }
        .padding(Self.padding)
        .frame(width: Self.width)
        // 高さは中身で決める。窓のほうを中身に合わせさせる。
        // これがないと、モードの切り替えで行が増減しても窓の高さが追従しない。
        .fixedSize(horizontal: false, vertical: true)
    }

    private static let width: CGFloat = 320
    private static let padding: CGFloat = 14

    private var header: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(model.connected ? Color.green : Color.secondary)
                .frame(width: 8, height: 8)
            cameraTitle
            Spacer()
            Toggle("プレビュー", isOn: $showPreview)
                .toggleStyle(.switch)
                .controlSize(.mini)
        }
    }

    /// カメラの名前。2台以上つながっていれば、選べるメニューにする。
    @ViewBuilder
    private var cameraTitle: some View {
        if model.cameras.count > 1 {
            Picker("", selection: Binding(
                get: { model.selected?.id ?? "" },
                set: { id in
                    if let camera = model.cameras.first(where: { $0.id == id }) { model.select(camera) }
                }
            )) {
                ForEach(model.cameras) { camera in
                    Text(camera.name).tag(camera.id)
                }
            }
            .labelsHidden()
            .fixedSize()
        } else {
            Text(model.selected?.name ?? "カメラなし")
                .font(.headline)
                .lineLimit(1)
        }
    }

    // カメラによって持っているコントロールが違う。持っているものだけ出す。
    @ViewBuilder
    private var controls: some View {
        if model.has(Ctl.wbTemp) {
            whiteBalance
        }

        if model.has(Ctl.aeMode) {
            AutoSection(
                title: "露出",
                isAuto: Binding(get: { model.isExposureAuto }, set: { model.setExposureAuto($0) })
            ) {
                // UVCの露出時間は 0.1ms 単位
                SliderRow(name: Ctl.exposure, label: "露出時間", disabled: model.isExposureAuto) {
                    String(format: "%.1fms", Double($0) / 10)
                }
            }
        }

        if model.has(Ctl.focusAuto) {
            AutoSection(
                title: "フォーカス",
                isAuto: Binding(get: { model.isFocusAuto }, set: { model.setFocusAuto($0) })
            ) {
                SliderRow(name: Ctl.focus, label: "ピント位置", disabled: model.isFocusAuto) { "\($0)" }
            }
        }

        VStack(alignment: .leading, spacing: 6) {
            SectionTitle("画")
            SliderRow(name: Ctl.zoom, label: "ズーム") { String(format: "%.1fx", Double($0) / 100) }
            SliderRow(name: Ctl.brightness, label: "明るさ") { "\($0)" }
            SliderRow(name: Ctl.contrast, label: "コントラスト") { "\($0)" }
            SliderRow(name: Ctl.saturation, label: "彩度") { "\($0)" }
            SliderRow(name: Ctl.sharpness, label: "シャープネス") { "\($0)" }
            SliderRow(name: Ctl.gamma, label: "ガンマ") { "\($0)" }
        }

        if model.values[Ctl.powerLine] != nil {
            HStack {
                Text("ちらつき防止")
                Spacer()
                Picker("", selection: Binding(
                    get: { model.values[Ctl.powerLine] ?? 0 },
                    set: { model.set(Ctl.powerLine, $0) }
                )) {
                    Text("オフ").tag(0)
                    Text("50Hz").tag(1)
                    Text("60Hz").tag(2)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
        }
    }

    private var whiteBalance: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle("ホワイトバランス")
            Picker("", selection: Binding(get: { model.wbMode }, set: { model.setWBMode($0) })) {
                Text("スマート").tag(WBMode.smart)
                Text("手動").tag(WBMode.manual)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if model.wbMode == .camera {
                // カメラ内蔵の自動WBは、パネルからは選べない。それでもこの状態にはなりうる
                // （初めてつないだカメラ、昔のプリセット）。そのときはどちらのタブも選ばれていない。
                // この間、カメラは自分で決めた色温度を教えてくれない。読める値は最後に書いた値で、
                // 今の映像には使われていない。見せると誤解するので、スライダーは出さない。
                Text("今はカメラ内蔵の自動。スマートか手動を選ぶと切り替わる")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                // スマートのときは、アプリが動かしている今の値が見える
                SliderRow(name: Ctl.wbTemp, label: "色温度", quantum: 50, disabled: model.wbMode != .manual) { "\($0)K" }
            }

            if model.wbMode == .smart {
                Text(feed.wbStatus.isEmpty ? "肌の色を基準に自動調整" : feed.wbStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Text("冷たく").font(.caption).foregroundStyle(.secondary)
                    Slider(value: $model.warmthBias, in: CameraModel.warmthBiasRange)
                        .controlSize(.small)
                    Text("暖かく").font(.caption).foregroundStyle(.secondary)
                }
                // 緑の枠 = 基準に使っている場所。赤の枠 = 測ったが使わなかった場所。
                Toggle("基準にしている顔・手の領域を表示", isOn: $showRegions)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .disabled(!showPreview)
            }
        }
    }

    private var presetRow: some View {
        HStack(spacing: 6) {
            Menu("プリセット") {
                if model.presetNames.isEmpty {
                    Text("まだない")
                } else {
                    ForEach(model.presetNames, id: \.self) { name in
                        Button(name) { model.applyPreset(name) }
                    }
                    Divider()
                    Menu("削除") {
                        ForEach(model.presetNames, id: \.self) { name in
                            Button(name) { model.deletePreset(name) }
                        }
                    }
                }
            }
            .fixedSize()

            TextField("今の設定に名前をつける", text: $presetName)
                .textFieldStyle(.roundedBorder)
                .onSubmit(savePreset)
            Button("保存", action: savePreset)
                .disabled(presetName.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let message = model.message {
                Text(message).font(.caption).foregroundStyle(.red)
            }
            Toggle("ログイン時に起動", isOn: Binding(
                get: { model.launchAtLogin },
                set: { model.setLaunchAtLogin($0) }
            ))
            HStack {
                Button("既定値に戻す") { model.resetToDefaults() }
                    .disabled(!model.connected)
                Spacer()
                Button("終了") { NSApplication.shared.terminate(nil) }
            }
        }
    }

    private func savePreset() {
        model.savePreset(presetName)
        presetName = ""
    }
}

private struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
    }
}

/// 「自動」スイッチつきのセクション
private struct AutoSection<Content: View>: View {
    let title: String
    @Binding var isAuto: Bool
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionTitle(title)
                Spacer()
                Toggle("自動", isOn: $isAuto)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
            content
        }
    }
}

/// ラベル・現在値・スライダーの1行。カメラがそのコントロールを持っていなければ何も出さない。
private struct SliderRow: View {
    @EnvironmentObject private var model: CameraModel
    let name: String
    let label: String
    var quantum: Int = 1
    var disabled: Bool = false
    let format: (Int) -> String

    var body: some View {
        if let range = model.ranges[name], let value = model.values[name] {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(label)
                    Spacer()
                    Text(format(value)).monospacedDigit().foregroundStyle(.secondary)
                }
                Slider(
                    value: Binding(
                        get: { Double(value) },
                        set: { model.set(name, snap($0)) }
                    ),
                    in: Double(range.lowerBound)...Double(range.upperBound)
                )
                .controlSize(.small)
                .disabled(disabled)
            }
            .opacity(disabled ? 0.5 : 1)
        }
    }

    private func snap(_ raw: Double) -> Int {
        guard quantum > 1 else { return Int(raw.rounded()) }
        return Int((raw / Double(quantum)).rounded()) * quantum
    }
}
