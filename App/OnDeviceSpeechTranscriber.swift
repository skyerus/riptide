// On-device Apple SpeechAnalyzer transcription (iOS 26+), adapted from T3 Code's AppleSpeechEngine.swift (MIT).
import AVFoundation
import Foundation
import Speech

enum OnDeviceSpeechError: LocalizedError {
    case unavailable
    case unsupportedLocale
    case noSpeech

    var errorDescription: String? {
        switch self {
        case .unavailable:
            "On-device speech transcription is unavailable on this device."
        case .unsupportedLocale:
            "On-device speech transcription does not support the current language."
        case .noSpeech:
            "No speech was detected in the recording."
        }
    }
}

enum OnDeviceSpeechTranscriber {
    static var isAvailable: Bool {
        #if DEBUG
        if DictationFixture.transcribe != nil || DictationFixture.relayAudio != nil {
            return false
        }
        #endif
        if #available(iOS 26, *) {
            return AppleSpeechEngine.isAvailable
        }
        return false
    }

    static func prewarm() {
        guard isAvailable else { return }
        if #available(iOS 26, *) {
            Task(priority: .utility) {
                _ = try? await AppleSpeechEngine.preparedLocale()
            }
        }
    }

    static func transcribeFile(at url: URL) async throws -> String {
        guard isAvailable else { throw OnDeviceSpeechError.unavailable }
        if #available(iOS 26, *) {
            let locale = try await AppleSpeechEngine.preparedLocale()
            let text = try await AppleSpeechEngine.transcribe(locale, file: url)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw OnDeviceSpeechError.noSpeech }
            return text
        }
        throw OnDeviceSpeechError.unavailable
    }
}

@available(iOS 26, *)
private actor AppleSpeechLocaleCache {
    static let shared = AppleSpeechLocaleCache()

    private var cachedLocale: String?
    private var inFlight: Task<String, any Error>?

    func preparedLocale() async throws -> String {
        if let cachedLocale { return cachedLocale }
        if let inFlight { return try await inFlight.value }

        let task = Task<String, any Error> {
            let candidates = Self.preferredLocales()
            for candidate in candidates {
                do {
                    return try await AppleSpeechEngine.prepare(candidate)
                } catch AppleSpeechEngine.Failure.unsupportedLocale {
                    continue
                }
            }
            throw OnDeviceSpeechError.unsupportedLocale
        }
        inFlight = task
        do {
            let resolved = try await task.value
            cachedLocale = resolved
            inFlight = nil
            return resolved
        } catch {
            inFlight = nil
            throw error
        }
    }

    private static func preferredLocales() -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for id in Locale.preferredLanguages + [Locale.current.identifier(.bcp47), "en-US"] {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }
}

@available(iOS 26, *)
private enum AppleSpeechEngine {
    enum Failure: LocalizedError {
        case unavailable
        case unsupportedLocale(String)
        case unknownAssetStatus

        var errorDescription: String? {
            switch self {
            case .unavailable: "Speech transcription is not available."
            case .unsupportedLocale(let locale): "Locale not supported: \(locale)"
            case .unknownAssetStatus: "Unknown speech asset status."
            }
        }
    }

    static var isAvailable: Bool { SpeechTranscriber.isAvailable }

    static func preparedLocale() async throws -> String {
        try await AppleSpeechLocaleCache.shared.preparedLocale()
    }

    private static func requireAvailable() throws {
        guard isAvailable else { throw Failure.unavailable }
    }

    private static func makeTranscriber(for locale: Locale) -> SpeechTranscriber {
        let preset = SpeechTranscriber.Preset.timeIndexedTranscriptionWithAlternatives
        return SpeechTranscriber(
            locale: locale,
            transcriptionOptions: preset.transcriptionOptions,
            reportingOptions: preset.reportingOptions.subtracting([.alternativeTranscriptions]),
            attributeOptions: preset.attributeOptions
        )
    }

    static func prepare(_ identifier: String) async throws -> String {
        try requireAvailable()
        guard let locale = await SpeechTranscriber.supportedLocale(
            equivalentTo: Locale(identifier: identifier)
        ) else {
            throw Failure.unsupportedLocale(identifier)
        }
        let transcriber = makeTranscriber(for: locale)
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed:
            break
        case .supported, .downloading:
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        case .unsupported:
            throw Failure.unsupportedLocale(identifier)
        @unknown default:
            throw Failure.unknownAssetStatus
        }
        return locale.identifier(.bcp47)
    }

    static func transcribe(_ identifier: String, file: URL) async throws -> String {
        try requireAvailable()
        guard file.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let audioFile = try AVAudioFile(forReading: file)
        let transcriber = makeTranscriber(for: Locale(identifier: identifier))
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collector = Task { () throws -> [String] in
            var texts: [String] = []
            for try await result in transcriber.results where result.isFinal {
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { texts.append(text) }
            }
            return texts
        }
        do {
            if let lastSampleTime = try await analyzer.analyzeSequence(from: audioFile) {
                try await analyzer.finalizeAndFinish(through: lastSampleTime)
            } else {
                await analyzer.cancelAndFinishNow()
            }
            return try await collector.value.joined(separator: " ")
        } catch {
            collector.cancel()
            await analyzer.cancelAndFinishNow()
            _ = try? await collector.value
            throw error
        }
    }
}
