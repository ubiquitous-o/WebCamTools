import SwiftUI

@main
struct WebcamToolsApp: App {
    @StateObject private var model: CameraModel
    @StateObject private var feed: CameraFeed

    init() {
        // `--login-item on|off|status` つきなら、その操作だけして終了する
        LoginItemCommand.runIfRequested()

        let model = CameraModel()
        _model = StateObject(wrappedValue: model)
        _feed = StateObject(wrappedValue: CameraFeed(model: model))
    }

    var body: some Scene {
        MenuBarExtra {
            ControlPanel()
                .environmentObject(model)
                .environmentObject(feed)
        } label: {
            Image(systemName: model.connected ? "web.camera.fill" : "web.camera")
        }
        .menuBarExtraStyle(.window)
    }
}
