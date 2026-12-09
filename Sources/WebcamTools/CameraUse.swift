import CoreMediaIO
import Foundation

/// カメラが今どこかのアプリで動いているかを調べる。
///
/// AVCaptureDevice.isInUseByAnotherApplication は使わない。
/// 実機で、他のアプリがカメラを使っていても false のままだった。
/// CoreMediaIO の「どこかで動いているか」は正しく答える。
///
/// 注意: 「どこか」には自分も入る。自分がカメラを開いている間は必ず true になる。
/// 他のアプリだけを見たいときは、自分のカメラを閉じてから調べること。
enum CameraUse {
    /// uniqueID は AVCaptureDevice.uniqueID と同じ文字列。
    /// カメラが見つからない、読めない、のときは false。
    static func isRunningSomewhere(uniqueID: String) -> Bool {
        guard let device = deviceID(uniqueID: uniqueID) else { return false }
        var address = Self.address(kCMIODevicePropertyDeviceIsRunningSomewhere)
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let err = CMIOObjectGetPropertyData(device, &address, 0, nil, size, &size, &running)
        return err == 0 && running != 0
    }

    private static func deviceID(uniqueID: String) -> CMIODeviceID? {
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var address = Self.address(kCMIOHardwarePropertyDevices)
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(system, &address, 0, nil, &size) == 0, size > 0 else { return nil }
        var ids = [CMIODeviceID](repeating: 0, count: Int(size) / MemoryLayout<CMIODeviceID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(system, &address, 0, nil, size, &used, &ids) == 0 else { return nil }
        let count = min(ids.count, Int(used) / MemoryLayout<CMIODeviceID>.size)
        return ids.prefix(count).first { uid(of: $0) == uniqueID }
    }

    private static func uid(of device: CMIODeviceID) -> String? {
        var address = Self.address(kCMIODevicePropertyDeviceUID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard CMIOObjectGetPropertyData(device, &address, 0, nil, size, &size, &value) == 0 else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func address(_ selector: Int) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(selector),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    }
}
