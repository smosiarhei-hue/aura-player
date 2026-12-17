import Foundation
import LiquidMixOrtC

public enum LiquidMixOrtError: Error, LocalizedError, Sendable {
    case loadFailed(model: String, reason: String)
    case runFailed(model: String, reason: String)
    case shapeMismatch(model: String, detail: String)
    case closed

    public var errorDescription: String? {
        switch self {
        case .loadFailed(let model, let reason):
            return "Не удалось загрузить модель \(model): \(reason)"
        case .runFailed(let model, let reason):
            return "Ошибка инференса \(model): \(reason)"
        case .shapeMismatch(let model, let detail):
            return "Неверная форма тензора \(model): \(detail)"
        case .closed:
            return "ONNX-сессия выгружена"
        }
    }
}

public enum LiquidMixOrtOptimization: Sendable {
    case basic
    case extended
    case all

    var cValue: LmxOrtOptLevel {
        switch self {
        case .basic: return LMX_ORT_OPT_BASIC
        case .extended: return LMX_ORT_OPT_EXTENDED
        case .all: return LMX_ORT_OPT_ALL
        }
    }
}

public struct LiquidMixTensorInput: Sendable {
    public let name: String
    public let data: [Float]
    public let dims: [Int64]

    public init(name: String, data: [Float], dims: [Int64]) {
        self.name = name
        self.data = data
        self.dims = dims
    }
}

public struct LiquidMixTensorOutput: Sendable {
    public let name: String
    public let data: [Float]
    public let dims: [Int64]

    public init(name: String, data: [Float], dims: [Int64]) {
        self.name = name
        self.data = data
        self.dims = dims
    }
}

private final class OrtSessionHandleBox: @unchecked Sendable {
    var pointer: OpaquePointer?

    init(_ pointer: OpaquePointer) {
        self.pointer = pointer
    }

    func release() {
        if let ptr = pointer {
            lmx_ort_session_release(ptr)
            pointer = nil
        }
    }

    deinit {
        release()
    }
}

public actor LiquidMixOrtSession {
    public let modelName: String
    private let box: OrtSessionHandleBox

    public init(
        modelURL: URL,
        intraOpThreads: Int = 2,
        optimization: LiquidMixOrtOptimization = .basic,
        enableCoreML: Bool = false
    ) throws {
        self.modelName = modelURL.lastPathComponent
        var errBuf = [CChar](repeating: 0, count: 512)
        guard let ptr = lmx_ort_session_create(
            modelURL.path,
            Int32(max(1, intraOpThreads)),
            optimization.cValue,
            enableCoreML ? 1 : 0,
            &errBuf,
            errBuf.count
        ) else {
            let msg = Self.decodeError(errBuf)
            throw LiquidMixOrtError.loadFailed(model: modelURL.lastPathComponent, reason: msg)
        }
        self.box = OrtSessionHandleBox(ptr)
    }

    public func close() {
        box.release()
    }

    public func run(
        inputs: [LiquidMixTensorInput],
        outputNames: [String]
    ) throws -> [LiquidMixTensorOutput] {
        guard let ptr = box.pointer else {
            throw LiquidMixOrtError.closed
        }
        guard !inputs.isEmpty, !outputNames.isEmpty else {
            throw LiquidMixOrtError.runFailed(model: modelName, reason: "Пустые входы или выходы")
        }

        let inNamesC = inputs.map { strdup($0.name) }
        let outNamesC = outputNames.map { strdup($0) }
        defer {
            inNamesC.forEach { if let p = $0 { free(p) } }
            outNamesC.forEach { if let p = $0 { free(p) } }
        }

        var cOutputs = [LmxOrtFloatOutput](
            repeating: LmxOrtFloatOutput(data: nil, element_count: 0, dims: nil, dim_count: 0),
            count: outputNames.count
        )
        defer {
            lmx_ort_free_outputs(&cOutputs, cOutputs.count)
        }

        var errBuf = [CChar](repeating: 0, count: 512)

        // Pin all input data and shape buffers for the duration of lmx_ort_session_run.
        func runWithPinned(
            _ index: Int,
            _ built: inout [LmxOrtFloatInput]
        ) -> Int32 {
            if index == inputs.count {
                let constOutPtrs: [UnsafePointer<CChar>?] = outNamesC.map { UnsafePointer($0) }
                return constOutPtrs.withUnsafeBufferPointer { outBuf in
                    built.withUnsafeBufferPointer { inBuf in
                        lmx_ort_session_run(
                            ptr,
                            inBuf.baseAddress,
                            inBuf.count,
                            outBuf.baseAddress,
                            outBuf.count,
                            &cOutputs,
                            &errBuf,
                            errBuf.count
                        )
                    }
                }
            }
            let item = inputs[index]
            return item.data.withUnsafeBufferPointer { dataBuf in
                item.dims.withUnsafeBufferPointer { dimsBuf in
                    let cIn = LmxOrtFloatInput(
                        name: UnsafePointer(inNamesC[index]),
                        data: dataBuf.baseAddress,
                        element_count: item.data.count,
                        dims: dimsBuf.baseAddress,
                        dim_count: item.dims.count
                    )
                    built.append(cIn)
                    return runWithPinned(index + 1, &built)
                }
            }
        }

        var builtInputs: [LmxOrtFloatInput] = []
        builtInputs.reserveCapacity(inputs.count)
        let rc = runWithPinned(0, &builtInputs)
        if rc != 0 {
            throw LiquidMixOrtError.runFailed(model: modelName, reason: Self.decodeError(errBuf))
        }

        var results: [LiquidMixTensorOutput] = []
        results.reserveCapacity(outputNames.count)
        for (idx, outName) in outputNames.enumerated() {
            let raw = cOutputs[idx]
            let data: [Float]
            if raw.element_count > 0, let base = raw.data {
                data = Array(UnsafeBufferPointer(start: base, count: raw.element_count))
            } else {
                data = []
            }
            let dims: [Int64]
            if raw.dim_count > 0, let dBase = raw.dims {
                dims = Array(UnsafeBufferPointer(start: dBase, count: raw.dim_count))
            } else {
                dims = []
            }
            results.append(LiquidMixTensorOutput(name: outName, data: data, dims: dims))
        }
        return results
    }

    private static func decodeError(_ buffer: [CChar]) -> String {
        let truncated = buffer.prefix { $0 != 0 }
        let bytes = truncated.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
