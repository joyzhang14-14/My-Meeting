import Foundation
import AVFoundation
import CoreGraphics
import OSLog

/// 权限请求（麦克风 TCC + 屏幕录制 TCC）。奠基 §2.5。
enum PermissionService {
    private static let log = Logger(subsystem: AppConstants.bundleID, category: "permission")

    static func microphoneStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    @discardableResult
    static func requestMicrophone() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted: return false
        @unknown default: return false
        }
    }

    static func screenRecordingGranted() -> Bool { CGPreflightScreenCaptureAccess() }

    /// 触发屏幕录制权限请求（系统弹窗 / 加入 TCC 列表；授权后可能需重启 app 生效）。
    @discardableResult
    static func requestScreenRecording() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        return CGRequestScreenCaptureAccess()
    }
}
