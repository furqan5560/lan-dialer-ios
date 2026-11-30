import AVFoundation
import Foundation
import Network

private struct DecodedAudioPacket {
    let direction: UInt8
    let payload: Data
}

private enum AudioPacketCodec {
    static let packetSize = 652
    static let payloadSize = 640
    static let magic: UInt16 = 0x4C44

    static func decode(_ data: Data) -> DecodedAudioPacket? {
        guard data.count == packetSize,
              readUInt16(data, at: 0) == magic,
              data[3] == 0,
              data[2] == 1 || data[2] == 2 else {
            return nil
        }
        return DecodedAudioPacket(direction: data[2], payload: data.subdata(in: 12..<packetSize))
    }

    static func encode(direction: UInt8, sequence: UInt32, timestampMs: UInt32, payload: Data) -> Data? {
        guard (direction == 1 || direction == 2), payload.count == payloadSize else { return nil }
        var data = Data(capacity: packetSize)
        append(UInt16(magic), to: &data)
        data.append(direction)
        data.append(0)
        append(sequence, to: &data)
        append(timestampMs, to: &data)
        data.append(payload)
        return data
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    private static func append(_ value: UInt16, to data: inout Data) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func append(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}

private final class PCM16FrameConverter {
    private let converter: AVAudioConverter
    private let outputFormat: AVAudioFormat
    private let onFrame: (Data) -> Void
    private var pendingBytes = Data()

    init?(inputFormat: AVAudioFormat, onFrame: @escaping (Data) -> Void) {
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            return nil
        }
        self.outputFormat = outputFormat
        self.converter = converter
        self.onFrame = onFrame
    }

    func consume(_ inputBuffer: AVAudioPCMBuffer) {
        let outputCapacity = AVAudioFrameCount(
            ceil(Double(inputBuffer.frameLength) * outputFormat.sampleRate / inputBuffer.format.sampleRate)
        ) + 64
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outputCapacity) else {
            return
        }

        var suppliedInput = false
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, inputStatus in
            guard !suppliedInput else {
                inputStatus.pointee = .noDataNow
                return nil
            }
            suppliedInput = true
            inputStatus.pointee = .haveData
            return inputBuffer
        }
        guard status != .error, conversionError == nil,
              let samples = outputBuffer.int16ChannelData?.pointee else {
            if let conversionError { print("Audio conversion failed: \(conversionError)") }
            return
        }

        for index in 0..<Int(outputBuffer.frameLength) {
            var sample = UInt16(bitPattern: samples[index]).littleEndian
            withUnsafeBytes(of: &sample) { pendingBytes.append(contentsOf: $0) }
        }
        while pendingBytes.count >= AudioPacketCodec.payloadSize {
            let frame = Data(pendingBytes.prefix(AudioPacketCodec.payloadSize))
            pendingBytes.removeFirst(AudioPacketCodec.payloadSize)
            onFrame(frame)
        }
    }
}

final class UDPCallAudioBridge {
    private let queue = DispatchQueue(label: "com.landialer.audio-bridge")
    private var listener: NWListener?
    private var peerConnection: NWConnection?
    private var peerEndpoint: NWEndpoint?
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var callAudioRequested = false
    private var permissionRequestPending = false
    private var muted = false
    private var sequence: UInt32 = 0

    func startListener(onPortReady: @escaping (UInt16) -> Void) {
        queue.async {
            guard self.listener == nil,
                  let ephemeralPort = NWEndpoint.Port(rawValue: 0) else { return }
            do {
                let listener = try NWListener(using: .udp, on: ephemeralPort)
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if let port = listener.port?.rawValue {
                            DispatchQueue.main.async { onPortReady(port) }
                        }
                    case .failed(let error):
                        print("UDP audio listener failed: \(error)")
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    guard let self else { return }
                    connection.start(queue: self.queue)
                    self.receiveNextMessage(on: connection)
                }
                self.listener = listener
                listener.start(queue: self.queue)
            } catch {
                print("Unable to start UDP audio listener: \(error)")
            }
        }
    }

    func setCallAudioActive(_ active: Bool) {
        queue.async {
            self.callAudioRequested = active
            if active {
                self.startAudioOnQueue()
            } else {
                self.stopAudioOnQueue()
            }
        }
    }

    func setMuted(_ muted: Bool) {
        queue.async { self.muted = muted }
    }

    private func receiveNextMessage(on connection: NWConnection) {
        connection.receiveMessage { [weak self, weak connection] content, _, _, error in
            guard let self, let connection else { return }
            if let content, let packet = AudioPacketCodec.decode(content), packet.direction == 1 {
                self.peerEndpoint = connection.endpoint
                self.peerConnection = connection
                self.playDownlink(packet.payload)
            }
            if let error {
                print("UDP audio receive failed: \(error)")
                connection.cancel()
                if self.peerConnection === connection {
                    self.peerConnection = nil
                    self.peerEndpoint = nil
                }
                return
            }
            self.receiveNextMessage(on: connection)
        }
    }

    private func playDownlink(_ payload: Data) {
        guard callAudioRequested, let player,
              let format = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: 16_000,
                channels: 1,
                interleaved: true
              ), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320),
              let samples = buffer.int16ChannelData?.pointee else {
            return
        }

        for index in 0..<320 {
            let offset = index * 2
            let value = UInt16(payload[offset]) | (UInt16(payload[offset + 1]) << 8)
            samples[index] = Int16(bitPattern: value)
        }
        buffer.frameLength = 320
        player.scheduleBuffer(buffer)
    }

    private func enqueueUplink(_ payload: Data) {
        queue.async {
            guard !self.muted,
                  self.peerEndpoint != nil,
                  let peerConnection = self.peerConnection else { return }
            let timestamp = UInt32(truncatingIfNeeded: Int64(Date().timeIntervalSince1970 * 1_000))
            guard let packet = AudioPacketCodec.encode(
                direction: 2,
                sequence: self.sequence,
                timestampMs: timestamp,
                payload: payload
            ) else { return }
            self.sequence &+= 1
            peerConnection.send(content: packet, completion: .contentProcessed { error in
                if let error { print("UDP audio send failed: \(error)") }
            })
        }
    }

    private func startAudioOnQueue() {
        guard callAudioRequested, engine == nil, !permissionRequestPending else { return }
        permissionRequestPending = true
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            guard let self else { return }
            self.queue.async {
                self.permissionRequestPending = false
                guard self.callAudioRequested else { return }
                guard granted else {
                    print("Microphone permission was denied")
                    return
                }
                self.configureAndStartAudio()
            }
        }
    }

    private func configureAndStartAudio() {
        let session = AVAudioSession.sharedInstance()
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        do {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetooth])
            try session.setActive(true)

            let input = engine.inputNode
            try? input.setVoiceProcessingEnabled(true)
            let inputFormat = input.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0 else {
                throw AudioBridgeError.invalidInputFormat
            }
            guard let frameConverter = PCM16FrameConverter(inputFormat: inputFormat, onFrame: { [weak self] frame in
                self?.enqueueUplink(frame)
            }), let playbackFormat = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: 16_000,
                channels: 1,
                interleaved: true
            ) else {
                throw AudioBridgeError.converterUnavailable
            }

            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
            input.installTap(onBus: 0, bufferSize: 1_024, format: inputFormat) { buffer, _ in
                frameConverter.consume(buffer)
            }
            try engine.start()
            player.play()
            self.engine = engine
            self.player = player
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            print("Unable to start call audio: \(error)")
        }
    }

    private func stopAudioOnQueue() {
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        player?.stop()
        engine.stop()
        self.player = nil
        self.engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

private enum AudioBridgeError: Error {
    case invalidInputFormat
    case converterUnavailable
}