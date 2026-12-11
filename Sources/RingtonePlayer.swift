import AVFoundation
import Foundation

@MainActor
final class RingtonePlayer {
    private var player: AVAudioPlayer?
    private var playingOption: RingtoneOption?

    func play(_ option: RingtoneOption) {
        guard playingOption != option || player?.isPlaying != true else { return }
        stop()

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let ringtone = try AVAudioPlayer(data: Self.waveform(for: option))
            ringtone.numberOfLoops = -1
            ringtone.prepareToPlay()
            guard ringtone.play() else {
                throw RingtoneError.playbackFailed
            }
            player = ringtone
            playingOption = option
        } catch {
            do {
                try AVAudioSession.sharedInstance().setActive(
                    false,
                    options: .notifyOthersOnDeactivation
                )
            } catch {
                AppLog.error("Unable to deactivate failed ringtone session: \(error)")
            }
            AppLog.error("Unable to play selected ringtone: \(error)")
        }
    }

    func stop(deactivateSession: Bool = true) {
        let wasPlaying = player != nil
        player?.stop()
        player = nil
        playingOption = nil
        guard deactivateSession, wasPlaying else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(
                false,
                options: .notifyOthersOnDeactivation
            )
        } catch {
            AppLog.error("Unable to deactivate ringtone audio session: \(error)")
        }
    }

    private static func waveform(for option: RingtoneOption) -> Data {
        let sampleRate: UInt32 = 16_000
        let cadence: [(frequency: Double, duration: Double)]
        switch option {
        case .classic:
            cadence = [(440, 0.32), (0, 0.18), (480, 0.32), (0, 0.42)]
        case .bright:
            cadence = [(587, 0.22), (784, 0.22), (0, 0.8)]
        case .gentle:
            cadence = [(392, 0.45), (0, 0.25), (440, 0.45), (0, 0.45)]
        }
        let frameCount = cadence.reduce(0) { $0 + Int(Double(sampleRate) * $1.duration) }
        var pcm = Data(capacity: frameCount * MemoryLayout<Int16>.size)

        for segment in cadence {
            let frames = Int(Double(sampleRate) * segment.duration)
            for frame in 0..<frames {
                let edge = min(frame, frames - frame - 1)
                let envelope = min(1.0, Double(edge) / 160.0)
                let phase = 2.0 * Double.pi * segment.frequency * Double(frame) / Double(sampleRate)
                let sample = segment.frequency == 0 ? 0.0 : sin(phase) * 0.28 * envelope
                let pcmSample = Int16(sample * Double(Int16.max))
                var encoded = UInt16(bitPattern: pcmSample).littleEndian
                withUnsafeBytes(of: &encoded) { pcm.append(contentsOf: $0) }
            }
        }

        var wave = Data()
        wave.append(contentsOf: "RIFF".utf8)
        append(UInt32(36 + pcm.count), to: &wave)
        wave.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16), to: &wave)
        append(UInt16(1), to: &wave)
        append(UInt16(1), to: &wave)
        append(sampleRate, to: &wave)
        append(sampleRate * 2, to: &wave)
        append(UInt16(2), to: &wave)
        append(UInt16(16), to: &wave)
        wave.append(contentsOf: "data".utf8)
        append(UInt32(pcm.count), to: &wave)
        wave.append(pcm)
        return wave
    }

    private static func append(_ value: UInt16, to data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }

    private static func append(_ value: UInt32, to data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }
}

private enum RingtoneError: Error {
    case playbackFailed
}
