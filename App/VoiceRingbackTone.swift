import AVFoundation
import Foundation

@MainActor
final class VoiceRingbackTone {
    private static let wavData: Data = makeRingbackWAV()
    private var player: AVAudioPlayer?

    var isPlaying: Bool { player?.isPlaying == true }

    func start() {
        if let player {
            if !player.isPlaying { player.play() }
            return
        }
        guard let player = try? AVAudioPlayer(data: Self.wavData, fileTypeHint: AVFileType.wav.rawValue) else {
            return
        }
        player.numberOfLoops = -1
        player.volume = 1.0
        player.prepareToPlay()
        player.play()
        self.player = player
    }

    func stop() {
        player?.stop()
        player = nil
    }

    /// Synthesizes a smooth, click-free dual-tone ringback cycle (0.9 s tone + 2.3 s pause) at 48 kHz mono s16le.
    private static func makeRingbackWAV() -> Data {
        let sampleRate = 48_000
        let toneSamples = Int(Double(sampleRate) * 0.90)
        let pauseSamples = Int(Double(sampleRate) * 2.30)
        let totalSamples = toneSamples + pauseSamples
        let fadeInSamples = Int(Double(sampleRate) * 0.030)
        let fadeOutSamples = Int(Double(sampleRate) * 0.045)
        let amplitude = 0.11 * Double(Int16.max)
        let twoPi = 2.0 * Double.pi
        let f1 = 440.0
        let f2 = 480.0

        let dataSize = totalSamples * 2
        var wav = Data(capacity: 44 + dataSize)

        func appendUInt32LE(_ value: UInt32) {
            var v = value.littleEndian
            wav.append(Data(bytes: &v, count: 4))
        }
        func appendUInt16LE(_ value: UInt16) {
            var v = value.littleEndian
            wav.append(Data(bytes: &v, count: 2))
        }

        wav.append(contentsOf: "RIFF".utf8)
        appendUInt32LE(UInt32(36 + dataSize))
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        appendUInt32LE(16)
        appendUInt16LE(1) // PCM
        appendUInt16LE(1) // mono
        appendUInt32LE(UInt32(sampleRate))
        appendUInt32LE(UInt32(sampleRate * 2))
        appendUInt16LE(2) // block align
        appendUInt16LE(16) // bits per sample
        wav.append(contentsOf: "data".utf8)
        appendUInt32LE(UInt32(dataSize))

        var pcm = [Int16](repeating: 0, count: totalSamples)
        for index in 0..<toneSamples {
            let t = Double(index) / Double(sampleRate)
            var envelope = 1.0
            if index < fadeInSamples {
                envelope = 0.5 - 0.5 * cos(Double.pi * Double(index) / Double(fadeInSamples))
            } else if index >= toneSamples - fadeOutSamples {
                let remaining = toneSamples - 1 - index
                envelope = 0.5 - 0.5 * cos(Double.pi * Double(remaining) / Double(fadeOutSamples))
            }
            let wave = 0.5 * (sin(twoPi * f1 * t) + sin(twoPi * f2 * t))
            let sample = Int((wave * envelope * amplitude).rounded())
            pcm[index] = Int16(clamping: sample).littleEndian
        }
        pcm.withUnsafeBufferPointer { buffer in
            wav.append(UnsafeBufferPointer(start: UnsafeRawPointer(buffer.baseAddress!).assumingMemoryBound(to: UInt8.self),
                                           count: dataSize))
        }
        return wav
    }
}
