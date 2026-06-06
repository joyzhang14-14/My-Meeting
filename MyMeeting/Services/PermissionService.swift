import Foundation
import AVFoundation
import CoreGraphics
import ScreenCaptureKit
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

    /// 触发屏幕录制权限请求。
    /// 本 app 用 ScreenCaptureKit 采集系统音频 → 必须主动调一次 SCShareableContent，
    /// 系统才会把 app 注册进「屏幕录制」列表并弹窗（仅 CGRequestScreenCaptureAccess 对 SCK 不够）。
    /// 授权后需重启 app 生效。
    @discardableResult
    static func requestScreenRecording() async -> Bool {
        if CGPreflightScreenCaptureAccess() { log.notice("screen: already granted"); return true }
        log.notice("screen: requesting via SCShareableContent…")
        do {
            _ = try await SCShareableContent.current
            log.notice("screen: SCShareableContent ok (granted)")
            return true
        } catch {
            log.notice("screen: SCShareableContent threw — app should now be registered in list: \(error.localizedDescription, privacy: .public)")
            _ = CGRequestScreenCaptureAccess()   // 兜底再触发一次
            return CGPreflightScreenCaptureAccess()
        }
    }
}
