import Foundation
import OnnxRuntimeBindings

extension Data {
    /// Data → [Float]（非对齐安全）。
    var asFloats: [Float]? {
        guard !isEmpty, count % MemoryLayout<Float>.size == 0 else { return nil }
        let n = count / MemoryLayout<Float>.size
        return withUnsafeBytes { raw in (0..<n).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) } }
    }
}

/// 进程级共享 ORT 环境（跨线程只读，安全）。
enum SpeakerOnnxEnv {
    nonisolated(unsafe) static let shared: ORTEnv? = try? ORTEnv(loggingLevel: ORTLoggingLevel.warning)
}

/// 单输入单输出 ONNX 模型薄封装（pyannote 分离 + wespeaker 嵌入都是此形态）。非 Sendable，由 actor 独占。
final class OnnxModel {
    private let session: ORTSession
    private let inputName: String
    private let outputName: String

    init(modelPath: String, preferredOutput: String) throws {
        guard let env = SpeakerOnnxEnv.shared else {
            throw NSError(domain: "MyMeeting.Onnx", code: -1, userInfo: [NSLocalizedDescriptionKey: "ORT env init failed"])
        }
        let opts = try ORTSessionOptions()
        try opts.setGraphOptimizationLevel(ORTGraphOptimizationLevel.all)
        try opts.setIntraOpNumThreads(1)
        session = try ORTSession(env: env, modelPath: modelPath, sessionOptions: opts)
        let ins = (try? session.inputNames()) ?? []
        inputName = ins.first ?? "input"
        let outs = (try? session.outputNames()) ?? []
        outputName = outs.contains(preferredOutput) ? preferredOutput : (outs.first ?? preferredOutput)
    }

    func run(input: [Float], shape: [Int]) throws -> (data: [Float], shape: [Int]) {
        let byteCount = input.count * MemoryLayout<Float>.stride
        guard let data = NSMutableData(length: byteCount) else { throw NSError(domain: "MyMeeting.Onnx", code: -4) }
        input.withUnsafeBytes { src in data.mutableBytes.copyMemory(from: src.baseAddress!, byteCount: byteCount) }
        let value = try ORTValue(tensorData: data, elementType: ORTTensorElementDataType.float,
                                 shape: shape.map { NSNumber(value: $0) })
        let outputs = try session.run(withInputs: [inputName: value], outputNames: [outputName], runOptions: nil)
        guard let out = outputs[outputName] else {
            throw NSError(domain: "MyMeeting.Onnx", code: -2, userInfo: [NSLocalizedDescriptionKey: "missing output \(outputName)"])
        }
        let info = try out.tensorTypeAndShapeInfo()
        let outShape = info.shape.map { $0.intValue }
        guard let floats = (try out.tensorData() as Data).asFloats else { throw NSError(domain: "MyMeeting.Onnx", code: -3) }
        return (floats, outShape)
    }
}

/// 音色向量提取器：Fbank 特征 → L2 归一化嵌入（en CAM++ 512 维 / zh 192 维）。
final class SpeakerEmbeddingExtractor {
    private let model: OnnxModel
    private let fbank: FbankExtractor

    init(modelPath: String, fbank: FbankExtractor) throws {
        model = try OnnxModel(modelPath: modelPath, preferredOutput: "embs")
        self.fbank = fbank
    }

    /// 16kHz mono → 嵌入向量。nil = 样本太短 / 推理失败。
    func embed(_ samples: [Float]) -> [Float]? {
        let feats = fbank.compute(samples)
        guard !feats.isEmpty else { return nil }
        // CMN：每个 mel 频带减整段均值（模型按归一化特征训练，漏掉会让同一人不同段相似度暴跌）。
        let bins = FbankExtractor.numMelBins
        var means = [Float](repeating: 0, count: bins)
        for row in feats { for b in 0..<bins { means[b] += row[b] } }
        let inv = 1 / Float(feats.count)
        for b in 0..<bins { means[b] *= inv }
        var flat: [Float] = []; flat.reserveCapacity(feats.count * bins)
        for row in feats { for b in 0..<bins { flat.append(row[b] - means[b]) } }
        do {
            let (out, _) = try model.run(input: flat, shape: [1, feats.count, FbankExtractor.numMelBins])
            guard !out.isEmpty else { return nil }
            var v = out
            VectorMath.l2Normalize(&v)
            return v
        } catch { return nil }
    }
}

/// pyannote segmentation-3.0：一个窗口 → 每帧类别打分（argmax != 0 = 有人说话）。
final class SpeakerSegmentationModel {
    private let model: OnnxModel
    init(modelPath: String) throws { model = try OnnxModel(modelPath: modelPath, preferredOutput: "output") }

    func process(window: [Float]) throws -> [[Float]] {
        let (out, shape) = try model.run(input: window, shape: [1, 1, window.count])
        guard shape.count == 3 else { return [] }
        let frames = shape[1], classes = shape[2]
        guard frames > 0, classes > 0, out.count >= frames * classes else { return [] }
        var result: [[Float]] = []; result.reserveCapacity(frames)
        for f in 0..<frames { result.append(Array(out[f * classes ..< (f + 1) * classes])) }
        return result
    }
}
