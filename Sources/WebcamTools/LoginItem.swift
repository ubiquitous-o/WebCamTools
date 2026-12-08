import Foundation
import ServiceManagement

/// 「ログイン時に起動」をコマンドラインから操作する。
/// パネルのスイッチと同じ仕組み（SMAppService）を使うので、状態は一致する。
///
///   WebcamTools.app/Contents/MacOS/WebcamTools --login-item on
///   WebcamTools.app/Contents/MacOS/WebcamTools --login-item off
///   WebcamTools.app/Contents/MacOS/WebcamTools --login-item status
///
/// このオプションつきで起動した場合は、操作だけして終了する。メニューバーには出ない。
enum LoginItemCommand {
    static func runIfRequested() {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--login-item") else { return }
        let action = index + 1 < arguments.count ? arguments[index + 1] : ""
        let service = SMAppService.mainApp

        do {
            switch action {
            case "on": try service.register()
            case "off": try service.unregister()
            case "status": break
            default:
                fputs("usage: WebcamTools --login-item on|off|status\n", stderr)
                exit(2)
            }
        } catch {
            fputs("ERROR: \(error.localizedDescription)\n", stderr)
            fputs("login item: \(describe(service.status))\n", stderr)
            exit(1)
        }
        print("login item: \(describe(service.status))")
        exit(0)
    }

    private static func describe(_ status: SMAppService.Status) -> String {
        switch status {
        case .enabled: return "enabled（ログイン時に起動する）"
        case .notRegistered: return "notRegistered（登録されてない）"
        case .requiresApproval: return "requiresApproval（システム設定での許可待ち）"
        case .notFound: return "notFound（アプリが見つからない）"
        @unknown default: return "unknown"
        }
    }
}
