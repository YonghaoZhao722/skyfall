import AVFoundation
import CoreMedia
import Foundation
import Speech

/// Resamples incoming `AVAudioPCMBuffer` chunks into the `AVAudioFormat`
/// required by `SpeechAnalyzer` modules and wraps them in `AnalyzerInput`.
///
/// Uses `SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith:)` and
/// `AVAudioConverter`, which works on both macOS 26 and macOS 27 without
/// requiring macOS 27's `AnalyzerInputConverter`.
final class SpeechInputConverter: @unchecked Sendable {
    private struct UncheckedBox<T>: @unchecked Sendable {
        let value: T
    }

    private let targetFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var converterSourceFormat: AVAudioFormat?

    private init(targetFormat: AVAudioFormat) {
        self.targetFormat = targetFormat
    }

    static func converter(compatibleWith modules: [any SpeechModule]) async throws -> SpeechInputConverter {
        guard let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) else {
            throw AppleSpeechEngineError.notAvailable("no compatible audio format for SpeechAnalyzer")
        }
        return SpeechInputConverter(targetFormat: targetFormat)
    }

    func convert(_ buffer: AVAudioPCMBuffer, at time: CMTime? = nil) throws -> [AnalyzerInput] {
        guard buffer.frameLength > 0 else { return [] }
        if buffer.format == targetFormat {
            return [AnalyzerInput(buffer: buffer, bufferStartTime: time)]
        }

        let audioConverter: AVAudioConverter
        if let existing = converter, converterSourceFormat == buffer.format {
            audioConverter = existing
        } else {
            guard let created = AVAudioConverter(from: buffer.format, to: targetFormat) else {
                throw AppleSpeechEngineError.notAvailable("failed to create AVAudioConverter for SpeechAnalyzer")
            }
            converter = created
            converterSourceFormat = buffer.format
            audioConverter = created
        }

        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let outCapacity = max(AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 16, 1)
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
            return []
        }

        var error: NSError?
        final class SupplyState: @unchecked Sendable {
            var supplied = false
        }
        let state = SupplyState()
        let boxed = UncheckedBox(value: buffer)
        let status = audioConverter.convert(to: output, error: &error) { _, outStatus in
            if !state.supplied {
                state.supplied = true
                outStatus.pointee = .haveData
                return boxed.value
            }
            outStatus.pointee = .noDataNow
            return nil
        }

        if status == .error, let error {
            throw error
        }
        guard output.frameLength > 0 else { return [] }
        return [AnalyzerInput(buffer: output, bufferStartTime: time)]
    }
}
