import Foundation
import AVFoundation

enum AudioDecodeError: Error { case openFailed, emptyFile, convertFailed }

/// 音频解码（AVFoundation 原生，无 FFmpeg）。对应 decoder.rs。
enum AudioDecoder {
    /// 解码并转 16kHz 单声道 Float32（一步 AVAudioConverter）。
    static func decode16kMono(url: URL) throws -> [Float] {
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch { throw AudioDecodeError.openFailed }
        let format = file.processingFormat
        let frameCount = AVAudioFrameCount(file.length)
        guard frameCount > 0, let inBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw AudioDecodeError.emptyFile
        }
        try file.read(into: inBuf)

        let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                   channels: 1, interleaved: false)!
        if format.sampleRate == 16_000, format.channelCount == 1, let ch = inBuf.floatChannelData {
            return Array(UnsafeBufferPointer(start: ch[0], count: Int(inBuf.frameLength)))
        }
        guard let converter = AVAudioConverter(from: format, to: target) else { throw AudioDecodeError.convertFailed }
        let ratio = 16_000.0 / format.sampleRate
        let outCap = AVAudioFrameCount(Double(inBuf.frameLength) * ratio) + 4096
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outCap) else { throw AudioDecodeError.convertFailed }

        var error: NSError?
        var fed = false
        let status = converter.convert(to: out, error: &error) { _, statusPtr in
            if fed { statusPtr.pointee = .endOfStream; return nil }
            fed = true
            statusPtr.pointee = .haveData
            return inBuf
        }
        guard status != .error, error == nil, out.frameLength > 0, let ch = out.floatChannelData else {
            throw AudioDecodeError.convertFailed
        }
        return Array(UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength)))
    }
}
