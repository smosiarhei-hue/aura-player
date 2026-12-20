import CryptoKit
import Foundation

public actor LiquidMixModelStore {
    public static let shared = LiquidMixModelStore()

    private var state: LiquidMixStoreState = .notDownloaded
    private var activeDownloadTask: Task<LiquidMixStoreSnapshot, Never>?

    public init() {}

    public static var appSupportModelsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("LiquidMixModels", isDirectory: true)
    }

    public static var filesDropInDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("LiquidMixModels", isDirectory: true)
    }

    private static var legacyDropInDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("models", isDirectory: true)
    }

    public func ensureDirectories() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.appSupportModelsDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: Self.filesDropInDirectory, withIntermediateDirectories: true)
        cleanupLegacyV3Models()
    }

    /// Removes obsolete v3 model weights from device cache so only v4 runs cleanly without conflicts.
    private func cleanupLegacyV3Models() {
        let fm = FileManager.default
        let legacyNames = [
            "liquidmixnet_v3.onnx",
            "liquidmixnet_v3_mixer.onnx",
            "liquidmixnet_v3.onnx.download",
            "liquidmixnet_v3_mixer.onnx.download"
        ]
        for dir in [Self.appSupportModelsDirectory, Self.filesDropInDirectory, Self.legacyDropInDirectory] {
            for name in legacyNames {
                let candidate = dir.appendingPathComponent(name)
                if fm.fileExists(atPath: candidate.path) {
                    try? fm.removeItem(at: candidate)
                }
            }
        }
    }

    /// Resolves local URL for a given model: prioritizes Files-app user drop-in, then verified App Support cache.
    public func localURL(for kind: LiquidMixModelKind) -> (url: URL, isDropIn: Bool)? {
        let fm = FileManager.default
        let dropCandidates = [
            Self.filesDropInDirectory.appendingPathComponent(kind.rawValue),
            Self.legacyDropInDirectory.appendingPathComponent(kind.rawValue)
        ]
        for candidate in dropCandidates where fm.fileExists(atPath: candidate.path) {
            if let size = fileSize(at: candidate), size >= 1_000_000 {
                return (candidate, true)
            }
        }
        let appCandidate = Self.appSupportModelsDirectory.appendingPathComponent(kind.rawValue)
        if fm.fileExists(atPath: appCandidate.path),
           let size = fileSize(at: appCandidate),
           size == kind.expectedByteSize {
            return (appCandidate, false)
        }
        return nil
    }

    public func snapshot() -> LiquidMixStoreSnapshot {
        ensureDirectories()
        var list: [LiquidMixModelPresence] = []
        for kind in LiquidMixModelKind.allCases {
            if let resolved = localURL(for: kind) {
                let bytes = fileSize(at: resolved.url) ?? 0
                list.append(LiquidMixModelPresence(
                    kind: kind,
                    isPresent: true,
                    isFromFilesDropIn: resolved.isDropIn,
                    actualBytes: bytes
                ))
            } else {
                list.append(LiquidMixModelPresence(
                    kind: kind,
                    isPresent: false,
                    isFromFilesDropIn: false,
                    actualBytes: 0
                ))
            }
        }
        let allReady = list.allSatisfy(\.isPresent)
        let currentState: LiquidMixStoreState
        switch state {
        case .downloading:
            currentState = state
        case .failed where !allReady:
            currentState = state
        default:
            currentState = allReady ? .ready : .notDownloaded
        }
        return LiquidMixStoreSnapshot(
            state: currentState,
            models: list,
            modelsDirectory: Self.appSupportModelsDirectory,
            filesDropInDirectory: Self.filesDropInDirectory
        )
    }

    /// Downloads any missing models from GitHub Release `liquidmix-models-v4` with SHA-256 verification.
    @discardableResult
    public func ensureModelsDownloaded(forceRetry: Bool = false) async -> LiquidMixStoreSnapshot {
        if let active = activeDownloadTask {
            return await active.value
        }
        ensureDirectories()

        let missing = LiquidMixModelKind.allCases.filter { localURL(for: $0) == nil }
        if missing.isEmpty {
            state = .ready
            return snapshot()
        }

        if case .failed = state, !forceRetry {
            return snapshot()
        }

        let task = Task<LiquidMixStoreSnapshot, Never> { [self] in
            defer { Task { await self.clearDownloadTask() } }
            await self.performSequentialDownload(missing: missing)
            return await self.snapshot()
        }
        activeDownloadTask = task
        return await task.value
    }

    public func deleteDownloadedModels() {
        let fm = FileManager.default
        for kind in LiquidMixModelKind.allCases {
            let url = Self.appSupportModelsDirectory.appendingPathComponent(kind.rawValue)
            try? fm.removeItem(at: url)
        }
        state = .notDownloaded
    }

    private func clearDownloadTask() {
        activeDownloadTask = nil
    }

    private func performSequentialDownload(missing: [LiquidMixModelKind]) async {
        // Require at least 600 MB of available disk space for safe atomic download + model swap.
        let requiredBytes: Int64 = missing.reduce(0) { $0 + $1.expectedByteSize } + 150_000_000
        if let avail = availableDiskBytes(), avail < requiredBytes {
            state = .failed("Недостаточно места на iPhone: нужно ~\(requiredBytes / 1_048_576) МБ")
            return
        }

        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.waitsForConnectivity = true
        sessionConfig.timeoutIntervalForRequest = 60
        sessionConfig.timeoutIntervalForResource = 60 * 25
        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel() }

        let total = missing.count
        for (idx, kind) in missing.enumerated() {
            let baseProgress = Double(idx) / Double(max(1, total))
            state = .downloading(
                currentModel: kind.displayTitle,
                completedCount: idx,
                totalCount: total,
                fractionCompleted: baseProgress
            )
            do {
                try await downloadAndVerify(kind: kind, session: session, index: idx, total: total)
            } catch {
                state = .failed("\(kind.displayTitle): \(error.localizedDescription)")
                return
            }
        }
        state = .ready
    }

    private func downloadAndVerify(
        kind: LiquidMixModelKind,
        session: URLSession,
        index: Int,
        total: Int
    ) async throws {
        let destination = Self.appSupportModelsDirectory.appendingPathComponent(kind.rawValue)
        let tempPart = Self.appSupportModelsDirectory.appendingPathComponent(kind.rawValue + ".download")
        let fm = FileManager.default
        try? fm.removeItem(at: tempPart)

        let delegate = ProgressDelegate { [weak self] frac in
            guard let self else { return }
            let overall = (Double(index) + frac) / Double(max(1, total))
            Task {
                await self.updateDownloadProgress(
                    model: kind.displayTitle,
                    completed: index,
                    total: total,
                    fraction: overall
                )
            }
        }

        let (downloadedURL, response) = try await session.download(from: kind.releaseURL, delegate: delegate)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "LiquidMixModelStore", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"
            ])
        }

        try fm.moveItem(at: downloadedURL, to: tempPart)
        let actualSize = fileSize(at: tempPart) ?? -1
        guard actualSize == kind.expectedByteSize else {
            try? fm.removeItem(at: tempPart)
            throw NSError(domain: "LiquidMixModelStore", code: -2, userInfo: [
                NSLocalizedDescriptionKey: "Размер \(actualSize) не совпадает с \(kind.expectedByteSize)"
            ])
        }

        let digest = try sha256Hex(fileURL: tempPart)
        guard digest == kind.expectedSHA256 else {
            try? fm.removeItem(at: tempPart)
            throw NSError(domain: "LiquidMixModelStore", code: -3, userInfo: [
                NSLocalizedDescriptionKey: "Контрольная сумма SHA-256 не совпала"
            ])
        }

        try? fm.removeItem(at: destination)
        try fm.moveItem(at: tempPart, to: destination)
    }

    private func updateDownloadProgress(model: String, completed: Int, total: Int, fraction: Double) {
        state = .downloading(
            currentModel: model,
            completedCount: completed,
            totalCount: total,
            fractionCompleted: min(max(fraction, 0.0), 1.0)
        )
    }

    private func fileSize(at url: URL) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let num = attrs[.size] as? NSNumber else {
            return nil
        }
        return num.int64Value
    }

    private func availableDiskBytes() -> Int64? {
        let dir = Self.appSupportModelsDirectory
        guard let values = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = values.volumeAvailableCapacityForImportantUsage else {
            return nil
        }
        return bytes
    }

    private func sha256Hex(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 1024 * 1024)
            if chunk.isEmpty {
                return false
            }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

private final class ProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let onProgress: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation?.invalidate()
        let cb = onProgress
        observation = task.progress.observe(\.fractionCompleted, options: [.new]) { progress, _ in
            cb(progress.fractionCompleted)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        observation?.invalidate()
        observation = nil
    }
}
