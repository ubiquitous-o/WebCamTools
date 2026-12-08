// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "WebcamTools",
    platforms: [.macOS(.v14)],
    targets: [
        // UVCカメラ制御。IOKitだけを使うCライブラリ
        .target(
            name: "CUVC",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        // 自作オートホワイトバランスの制御ロジック。カメラにもUIにも依存しない
        .target(name: "WhiteBalance"),
        .testTarget(name: "WhiteBalanceTests", dependencies: ["WhiteBalance"]),
        // コマンドライン版
        .executableTarget(name: "camctl", dependencies: ["CUVC"]),
        // メニューバー常駐アプリ
        .executableTarget(name: "WebcamTools", dependencies: ["CUVC", "WhiteBalance"]),
    ]
)
