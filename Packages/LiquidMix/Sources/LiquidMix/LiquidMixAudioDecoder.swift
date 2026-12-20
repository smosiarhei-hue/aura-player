@preconcurrency import AVFoundation
import CoreMedia
import Foundation

public enum LiquidMixAudioDecodeError: Error, LocalizedError, Sendable {
    case noAudioTrack
    case readerFailed(String)
    case emptyAudio
    case unsupportedFormat

    public var errorDescription: String? {
        switch self {
        case .noAudioTrack: return "Аудиодорожка не найдена"
        case .readerFailed(let msg): return "Ошибка декодирования: \(msg)"
        case .emptyAudio: return "Аудиофайл пуст"
        case .unsupportedFormat: return "Неподдерживаемый аудиоформат"
        }
    }
}

public struct LiquidMixAudioWindow: Sendable {
    public let sampleRate: Int
    public let channels: Int
    public let interleaved: [Float]
    public let mono: [Float]
    public let windowStartSec: Double
    public let totalDurationSec: Double

    public var frameCount: Int { channels > 0 ? interleaved.count / channels : 0 }

    public init(
        sampleRate: Int,
        channels: Int,
        interleaved: [Float],
        mono: [Float],
        windowStartSec: Double,
        totalDurationSec: Double
    ) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.interleaved = interleaved
        self.mono = mono
        self.windowStartSec = windowStartSec
        self.totalDurationSec = totalDurationSec
    }

    public func sliced(startSeconds: Double, maxDurationSeconds: Double) -> LiquidMixAudioWindow? {
        guard sampleRate > 0, channels > 0, frameCount > 0, maxDurationSeconds > 0 else { return nil }
        let windowEndSec = windowStartSec + Double(frameCount) / Double(sampleRate)
        let reqStart = max(0.0, startSeconds)
        let reqEnd = min(totalDurationSec, reqStart + maxDurationSeconds)
        guard reqStart >= windowStartSec - 0.02,
              reqEnd <= windowEndSec + 0.05 || windowEndSec >= totalDurationSec - 0.25 else {
            return nil
        }

        let safeOffset = (reqStart - windowStartSec).isFinite ? (reqStart - windowStartSec) : 0.0
        let startFrame = min(max(0, Int(round(safeOffset * Double(sampleRate)))), frameCount - 1)
        let reqFrames = max(1, Int(ceil(maxDurationSeconds * Double(sampleRate))))
        let endFrame = min(frameCount, startFrame + reqFrames)
        guard endFrame > startFrame else { return nil }

        let slicedInterleaved = Array(interleaved[(startFrame * channels)..<(endFrame * channels)])
        let slicedMono = mono.count >= endFrame ? Array(mono[startFrame..<endFrame]) : []
        return LiquidMixAudioWindow(
            sampleRate: sampleRate,
            channels: channels,
            interleaved: slicedInterleaved,
            mono: slicedMono,
            windowStartSec: windowStartSec + Double(startFrame) / Double(sampleRate),
            totalDurationSec: totalDurationSec
        )
    }
}

public enum LiquidMixAudioDecoder {
    /// Decodes `[startSeconds, startSeconds + maxDurationSeconds]` into stereo/mono Float32 PCM using AVAssetReader.
    /// Avoids AVAudioFile `'dta?'` lock conflicts when AVPlayer/cache already holds the file open.
    public static func decodeWindow(
        from url: URL,
        startSeconds: Double,
        maxDurationSeconds: Double,
        targetSampleRate: Int = 44_100,
        targetChannels: Int = 2
    ) async throws -> LiquidMixAudioWindow {
        let asset = AVURLAsset(url: url)
        let durationCM = try await asset.load(.duration)
        let totalDur = max(0.0, CMTimeGetSeconds(durationCM))
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else {
            throw LiquidMixAudioDecodeError.noAudioTrack
        }

        let effectiveTotal = totalDur > 0.1 ? totalDur : max(1.0, startSeconds + maxDurationSeconds)
        let clampedStart = min(max(0.0, startSeconds), max(0.0, effectiveTotal - 0.5))
        let clampedDur = max(0.5, min(maxDurationSeconds, effectiveTotal - clampedStart))

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw LiquidMixAudioDecodeError.readerFailed(error.localizedDescription)
        }

        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: clampedStart, preferredTimescale: 44_100),
            duration: CMTime(seconds: clampedDur, preferredTimescale: 44_100)
        )

        let chCount = max(1, min(2, targetChannels))
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: chCount,
            AVSampleRateKey: Double(targetSampleRate)
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = true
        guard reader.canAdd(output) else {
            throw LiquidMixAudioDecodeError.readerFailed("Cannot add audio track output")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw LiquidMixAudioDecodeError.readerFailed(reader.error?.localizedDescription ?? "startReading failed")
        }

        var interleaved: [Float] = []
        interleaved.reserveCapacity(Int(clampedDur * Double(targetSampleRate)) * chCount + 4096)

        while reader.status == .reading {
            if Task.isCancelled {
                reader.cancelReading()
                throw CancellationError()
            }
            guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
            let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
            guard numSamples > 0, let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            var length = 0
            var ptr: UnsafeMutablePointer<Int8>?
            let st = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr)
            guard st == kCMBlockBufferNoErr, let ptr, length > 0 else { continue }
            let floatCount = min(numSamples * chCount, length / MemoryLayout<Float>.size)
            guard floatCount > 0 else { continue }
            let raw = UnsafeRawPointer(ptr).bindMemory(to: Float.self, capacity: floatCount)
            interleaved.append(contentsOf: UnsafeBufferPointer(start: raw, count: floatCount))
        }

        if reader.status == .failed {
            throw LiquidMixAudioDecodeError.readerFailed(reader.error?.localizedDescription ?? "reader failed")
        }
        guard !interleaved.isEmpty else {
            throw LiquidMixAudioDecodeError.emptyAudio
        }

        let mono = LiquidMixResampler.stereoToMono(interleaved, channels: chCount)
        return LiquidMixAudioWindow(
            sampleRate: targetSampleRate,
            channels: chCount,
            interleaved: interleaved,
            mono: mono,
            windowStartSec: clampedStart,
            totalDurationSec: effectiveTotal
        )
    }

    public static func linearPCMCAFSettings(for format: AVAudioFormat) -> [String: Any] {
        [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: Int(format.channelCount),
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: !format.isInterleaved
        ]
    }

    public static func openLinearPCMCAFWriter(at url: URL, format: AVAudioFormat) throws -> AVAudioFile {
        try AVAudioFile(
            forWriting: url,
            settings: linearPCMCAFSettings(for: format),
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved
        )
    }

    /// Writes stereo interleaved Float32 samples directly into a non-interleaved Float32 `.caf` ready for AVAudioPlayerNode.
    public static func writeStereoInterleavedCAF(
        _ interleaved: [Float],
        sampleRate: Int,
        to url: URL
    ) throws {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 2,
            interleaved: false
        ) else {
            throw LiquidMixAudioDecodeError.unsupportedFormat
        }
        let writer = try openLinearPCMCAFWriter(at: url, format: format)
        let totalFrames = interleaved.count / 2
        let chunkFrames = 8_192
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkFrames)),
              let ch0 = buffer.floatChannelData?[0],
              let ch1 = buffer.floatChannelData?[1] else {
            throw LiquidMixAudioDecodeError.unsupportedFormat
        }

        var offset = 0
        while offset < totalFrames {
            let count = min(chunkFrames, totalFrames - offset)
            buffer.frameLength = AVAudioFrameCount(count)
            for i in 0..<count {
                let base = (offset + i) * 2
                ch0[i] = interleaved[base]
                ch1[i] = interleaved[base + 1]
            }
            try writer.write(from: buffer)
            offset += count
        }
    }

    /// Opens an AVAudioFile safely from compressed cache (private copy / AVAssetReader Float32 CAF fallback against `'dta?'`).
    public static func openPlaybackSource(_ url: URL) async throws -> (file: AVAudioFile, scratch: URL?) {
        let ext = url.pathExtension.lowercased()
        let needsCopy = ["m4a", "mp3", "aac", "m4b", "mp4"].contains(ext)
        if !needsCopy, let direct = try? AVAudioFile(forReading: url), direct.length > 0 {
            return (direct, nil)
        }

        let copyExt = url.pathExtension.isEmpty ? "audio" : url.pathExtension
        let copyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("lmx-play-\(UUID().uuidString).\(copyExt)")
        if (try? FileManager.default.copyItem(at: url, to: copyURL)) != nil {
            if let file = try? AVAudioFile(forReading: copyURL), file.length > 0 {
                return (file, copyURL)
            }
            try? FileManager.default.removeItem(at: copyURL)
        }

        let cafURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("lmx-caf-\(UUID().uuidString).caf")
        try await decodeFullTrackViaAVAssetReader(sourceURL: url, toCAF: cafURL)
        return (try AVAudioFile(forReading: cafURL), cafURL)
    }

    private static func decodeFullTrackViaAVAssetReader(sourceURL: URL, toCAF cafURL: URL) async throws {
        let asset = AVURLAsset(url: sourceURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else {
            throw LiquidMixAudioDecodeError.noAudioTrack
        }

        let reader = try AVAssetReader(asset: asset)
        let outRate = 44_100.0
        let channels: AVAudioChannelCount = 2
        guard let outFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: outRate,
            channels: channels,
            interleaved: false
        ) else {
            throw LiquidMixAudioDecodeError.unsupportedFormat
        }

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: Int(channels),
            AVSampleRateKey: outRate
        ]
        let trackOutput = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        trackOutput.alwaysCopiesSampleData = true
        guard reader.canAdd(trackOutput) else {
            throw LiquidMixAudioDecodeError.readerFailed("Cannot add audio output")
        }
        reader.add(trackOutput)
        guard reader.startReading() else {
            throw LiquidMixAudioDecodeError.readerFailed(reader.error?.localizedDescription ?? "startReading failed")
        }

        let writer = try openLinearPCMCAFWriter(at: cafURL, format: outFormat)
        let capacity: AVAudioFrameCount = 8_192
        let bytesPerFrame = Int(channels) * MemoryLayout<Float>.size
        guard let planar = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity),
              let left = planar.floatChannelData?[0],
              let right = planar.floatChannelData?[1] else {
            reader.cancelReading()
            throw LiquidMixAudioDecodeError.unsupportedFormat
        }

        var totalWritten = 0
        while reader.status == .reading {
            if Task.isCancelled {
                reader.cancelReading()
                try? FileManager.default.removeItem(at: cafURL)
                throw CancellationError()
            }
            guard let sb = trackOutput.copyNextSampleBuffer() else { break }
            let nFrames = CMSampleBufferGetNumSamples(sb)
            guard nFrames > 0, let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            var length = 0
            var dataPtr: UnsafeMutablePointer<Int8>?
            let st = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &dataPtr)
            guard st == kCMBlockBufferNoErr, let dataPtr, length >= bytesPerFrame else { continue }
            let frames = min(nFrames, length / bytesPerFrame)
            let floats = UnsafeRawPointer(dataPtr).bindMemory(to: Float.self, capacity: frames * 2)

            var offset = 0
            while offset < frames {
                let chunk = min(Int(capacity), frames - offset)
                planar.frameLength = AVAudioFrameCount(chunk)
                for i in 0..<chunk {
                    let b = (offset + i) * 2
                    left[i] = floats[b]
                    right[i] = floats[b + 1]
                }
                try writer.write(from: planar)
                totalWritten += chunk
                offset += chunk
            }
        }

        if reader.status == .failed || totalWritten == 0 {
            try? FileManager.default.removeItem(at: cafURL)
            throw LiquidMixAudioDecodeError.readerFailed(reader.error?.localizedDescription ?? "No frames decoded")
        }
    }
}
