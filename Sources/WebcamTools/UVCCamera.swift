import CUVC
import Foundation

/// CUVC ライブラリの薄いラッパー。1台のカメラへの接続を表す。
final class UVCCamera {
    private let dev: OpaquePointer

    init?(vendorID: Int32, productID: Int32) {
        guard let d = cuvc_open(vendorID, productID, 0) else { return nil }
        dev = d
    }

    deinit {
        cuvc_close(dev)
    }

    func supports(_ name: String) -> Bool {
        guard let c = cuvc_find_control(name) else { return false }
        return cuvc_supported(dev, c) != 0
    }

    /// 読み取り。失敗したら nil。
    func get(_ name: String, _ request: Int32 = CUVC_REQ_CUR) -> Int? {
        guard let c = cuvc_find_control(name), cuvc_supported(dev, c) != 0 else { return nil }
        var value: Int = 0
        return cuvc_get(dev, c, request, &value) == 0 ? value : nil
    }

    /// 書き込み。成功したら true。
    @discardableResult
    func set(_ name: String, _ value: Int) -> Bool {
        guard let c = cuvc_find_control(name), cuvc_supported(dev, c) != 0 else { return false }
        return cuvc_set(dev, c, value) == 0
    }
}
