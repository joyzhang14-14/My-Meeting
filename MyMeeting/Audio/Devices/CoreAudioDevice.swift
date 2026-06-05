import Foundation
import CoreAudio
import AudioToolbox

typealias AudioDeviceID = AudioObjectID   // Core Audio 设备 ID 即 AudioObjectID(UInt32)

enum AudioDeviceError: Error {
    case propertyUnavailable(selector: AudioObjectPropertySelector, status: OSStatus)
    case deviceNotFound(name: String)
    case noDefaultInputDevice
    case noDefaultOutputDevice
    case emptyDeviceName
    case deviceTypeNotSpecified
}

/// Core Audio 属性读取封装（裸 C API → Swift 帮助函数）。
enum CoreAudioDevice {
    static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    /// 泛型读取标量属性（UInt32 / AudioDeviceID / Float64 等 POD 类型）。
    static func value<T>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) throws -> T {
        var addr = address
        var size = UInt32(MemoryLayout<T>.size)
        let ptr = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { ptr.deallocate() }
        let status = AudioObjectGetPropertyData(object, &addr, 0, nil, &size, ptr)
        guard status == noErr else {
            throw AudioDeviceError.propertyUnavailable(selector: address.mSelector, status: status)
        }
        return ptr.pointee
    }

    /// 读取字符串属性（CFString → String）。用裸指针接 +1 retained 的 CFStringRef，避免 ARC 坑。
    static func string(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) throws -> String {
        var addr = address
        var size = UInt32(MemoryLayout<UnsafeRawPointer?>.size)
        var ptrValue: UnsafeRawPointer?
        let status = AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &ptrValue)
        guard status == noErr, let p = ptrValue else {
            throw AudioDeviceError.propertyUnavailable(selector: address.mSelector, status: status)
        }
        return Unmanaged<CFString>.fromOpaque(p).takeRetainedValue() as String
    }

    /// 读取数组属性（如系统全部设备 ID）。
    static func array<T>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) throws -> [T] {
        var addr = address
        var size: UInt32 = 0
        let s1 = AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size)
        guard s1 == noErr else {
            throw AudioDeviceError.propertyUnavailable(selector: address.mSelector, status: s1)
        }
        let count = Int(size) / MemoryLayout<T>.stride
        guard count > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size),
                                                   alignment: MemoryLayout<T>.alignment)
        defer { raw.deallocate() }
        let s2 = AudioObjectGetPropertyData(object, &addr, 0, nil, &size, raw)
        guard s2 == noErr else {
            throw AudioDeviceError.propertyUnavailable(selector: address.mSelector, status: s2)
        }
        let typed = raw.bindMemory(to: T.self, capacity: count)
        return Array(UnsafeBufferPointer(start: typed, count: count))
    }

    // MARK: - 系统设备列表与默认设备

    static func allDeviceIDs() throws -> [AudioDeviceID] {
        try array(AudioObjectID(kAudioObjectSystemObject), address(kAudioHardwarePropertyDevices))
    }
    static func defaultInputDeviceID() throws -> AudioDeviceID {
        try value(AudioObjectID(kAudioObjectSystemObject), address(kAudioHardwarePropertyDefaultInputDevice))
    }
    static func defaultOutputDeviceID() throws -> AudioDeviceID {
        try value(AudioObjectID(kAudioObjectSystemObject), address(kAudioHardwarePropertyDefaultOutputDevice))
    }

    // MARK: - 单设备属性

    static func name(of device: AudioDeviceID) throws -> String {
        try string(device, address(kAudioObjectPropertyName))
    }
    static func uid(of device: AudioDeviceID) throws -> String {
        try string(device, address(kAudioDevicePropertyDeviceUID))
    }
    static func transportType(of device: AudioDeviceID) throws -> UInt32 {
        try value(device, address(kAudioDevicePropertyTransportType))
    }
    static func nominalSampleRate(of device: AudioDeviceID) throws -> Double {
        try value(device, address(kAudioDevicePropertyNominalSampleRate))
    }
    static func isRunningSomewhere(_ device: AudioDeviceID) throws -> Bool {
        let v: UInt32 = try value(device, address(kAudioDevicePropertyDeviceIsRunningSomewhere))
        return v != 0
    }

    /// 某 scope 下的通道数（累加各 buffer 的 mNumberChannels）。
    static func channelCount(of device: AudioDeviceID, scope: AudioObjectPropertyScope) throws -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        let s1 = AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size)
        guard s1 == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size),
                                                   alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let s2 = AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw)
        guard s2 == noErr else { return 0 }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        var channels = 0
        for buffer in abl { channels += Int(buffer.mNumberChannels) }
        return channels
    }
}
