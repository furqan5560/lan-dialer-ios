import AVFoundation
import Darwin
import Foundation

private struct DecodedAudioPacket {
    let direction: UInt8
    let sequence: UInt32
    let payload: Data
}

private struct UDPPeerAddress {
    var storage: sockaddr_storage
    var length: socklen_t
}

private enum AudioPacketCodec {
    static let packetSize = 652
    static let payloadSize = 640
    static let magic: UInt16 = 0x4C44

    static func decode(_ data: Data) -> DecodedAudioPacket? {
        guard data.count == packetSize,
              readUInt16(data, at: 0) == magic,
              data[2] == 1 || data[2] == 2 else {
            return nil
        }
        return DecodedAudioPacket(
            direction: data[2],
            sequence: readUInt32(data, at: 4),
            payload: data.subdata(in: 12..<packetSize)
        )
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

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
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
            if let conversionError { AppLog.error("Audio conversion failed: \(conversionError)") }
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

final class UDPCallAudioBridge: @unchecked Sendable {
    private static let maxBufferedDownlinkFrames = 10
    private static let preRollDownlinkFrames = 2

    private let queue = DispatchQueue(label: "com.landialer.audio-bridge")
    private let playbackFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )
    private var socketFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var resolvedHostAddress: UDPPeerAddress?
    private var downlinkPeerAddress: UDPPeerAddress?
    private var peerGeneration = 0
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var audioGeneration = 0
    private var callAudioRequested = false
    private var callKitAudioSessionManaged = false
    private var callKitAudioSessionActive = false
    private var permissionRequestPending = false
    private var muted = false
    private var speakerEnabled = true
    private var sequence: UInt32 = 0
    private var lastDownlinkSequence: UInt32?
    private var scheduledDownlinkBuffers = 0
    private var hasPrimedDownlink = false
    private var rxPackets = 0
    private var txPackets = 0
    private var lastDiagnosticsPublishedAt: TimeInterval = -1
    private var lastPublishedStatus = ""
    private var audioStatus = "Audio idle"
    private var notificationTokens: [NSObjectProtocol] = []

    var onDiagnostics: ((Int, Int, String) -> Void)?

    init() {
        let center = NotificationCenter.default
        notificationTokens.append(
            center.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                guard let self else { return }
                let changedEngine = notification.object as? AVAudioEngine
                self.queue.async {
                    guard self.engine === changedEngine,
                          self.callAudioRequested,
                          !self.callKitAudioSessionManaged || self.callKitAudioSessionActive else { return }
                    self.stopAudioOnQueue(deactivateSession: false)
                    self.configureAndStartAudio()
                }
            }
        )
        notificationTokens.append(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                self.queue.async {
                    guard self.callAudioRequested,
                          !self.callKitAudioSessionManaged || self.callKitAudioSessionActive else { return }
                    if let engine = self.engine, !engine.isRunning {
                        self.stopAudioOnQueue(deactivateSession: false)
                        self.configureAndStartAudio()
                    }
                }
            }
        )
        notificationTokens.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                guard let self,
                      let userInfo = notification.userInfo,
                      let rawType = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
                let rawOptions = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
                self.queue.async {
                    switch type {
                    case .began:
                        self.stopAudioOnQueue(deactivateSession: false)
                    case .ended:
                        if options.contains(.shouldResume),
                           self.callAudioRequested,
                           !self.callKitAudioSessionManaged || self.callKitAudioSessionActive {
                            self.configureAndStartAudio()
                        }
                    @unknown default:
                        break
                    }
                }
            }
        )
    }

    deinit {
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func startListener(onPortReady: @escaping (UInt16) -> Void) {
        queue.async {
            guard self.socketFD < 0 else { return }
            let fd = Darwin.socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else {
                AppLog.error("Unable to create UDP audio socket: \(String(cString: strerror(errno)))")
                return
            }

            var ipv6Only: Int32 = 0
            guard setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &ipv6Only, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                AppLog.error("Unable to disable IPv6-only mode: \(String(cString: strerror(errno)))")
                Darwin.close(fd)
                return
            }

            var localAddress = sockaddr_in6()
            localAddress.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            localAddress.sin6_family = sa_family_t(AF_INET6)
            localAddress.sin6_port = 0
            localAddress.sin6_addr = in6addr_any
            let bindResult = withUnsafePointer(to: &localAddress) { address in
                address.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            guard bindResult == 0 else {
                AppLog.error("Unable to bind UDP audio socket: \(String(cString: strerror(errno)))")
                Darwin.close(fd)
                return
            }

            var boundAddress = sockaddr_in6()
            var boundLength = socklen_t(MemoryLayout<sockaddr_in6>.size)
            let nameResult = withUnsafeMutablePointer(to: &boundAddress) { address in
                address.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &boundLength)
                }
            }
            guard nameResult == 0 else {
                AppLog.error("Unable to read UDP audio port: \(String(cString: strerror(errno)))")
                Darwin.close(fd)
                return
            }

            let port = UInt16(bigEndian: boundAddress.sin6_port)
            guard port > 0 else {
                AppLog.error("UDP audio socket bound to an invalid port")
                Darwin.close(fd)
                return
            }

            self.socketFD = fd
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.queue)
            source.setEventHandler { [weak self] in self?.receiveDatagram() }
            source.setCancelHandler { Darwin.close(fd) }
            self.readSource = source
            source.resume()
            DispatchQueue.main.async { onPortReady(port) }
        }
    }

    func resolveRemoteHost(_ host: String) {
        configurePeer(host: host, port: nil)
    }

    func configurePeer(host: String, port: Int?) {
        queue.async {
            self.peerGeneration &+= 1
            let currentGeneration = self.peerGeneration
            let rawHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
            let hostname = rawHost.hasPrefix("[") && rawHost.hasSuffix("]")
                ? String(rawHost.dropFirst().dropLast())
                : rawHost

            if let numericPeer = Self.parseNumericAddress(hostname) {
                self.applyResolvedPeer(storage: numericPeer.storage, length: numericPeer.length, port: port)
                return
            }

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var hints = addrinfo()
                hints.ai_family = AF_UNSPEC
                hints.ai_socktype = SOCK_DGRAM
                hints.ai_protocol = IPPROTO_UDP
                var results: UnsafeMutablePointer<addrinfo>?
                let result = getaddrinfo(hostname, nil, &hints, &results)
                guard result == 0, let firstResult = results else {
                    AppLog.error("Unable to resolve UDP audio host: \(String(cString: gai_strerror(result)))")
                    return
                }
                defer { freeaddrinfo(results) }

                var chosenStorage: sockaddr_storage?
                var chosenLength: socklen_t = 0
                var current: UnsafeMutablePointer<addrinfo>? = firstResult
                while let addressInfo = current?.pointee {
                    if (addressInfo.ai_family == AF_INET || addressInfo.ai_family == AF_INET6),
                       addressInfo.ai_addrlen <= socklen_t(MemoryLayout<sockaddr_storage>.size) {
                        var storage = sockaddr_storage()
                        memcpy(&storage, addressInfo.ai_addr, Int(addressInfo.ai_addrlen))
                        chosenStorage = storage
                        chosenLength = socklen_t(addressInfo.ai_addrlen)
                        if addressInfo.ai_family == AF_INET {
                            break
                        }
                    }
                    current = addressInfo.ai_next
                }

                guard let storage = chosenStorage, chosenLength > 0 else {
                    AppLog.error("No IPv4 or IPv6 UDP address found for audio host")
                    return
                }
                self?.queue.async {
                    guard let self, self.peerGeneration == currentGeneration else { return }
                    self.applyResolvedPeer(storage: storage, length: chosenLength, port: port)
                }
            }
        }
    }

    private func applyResolvedPeer(storage initialStorage: sockaddr_storage, length: socklen_t, port: Int?) {
        var storage = initialStorage
        self.resolvedHostAddress = UDPPeerAddress(storage: storage, length: length)
        if let port, (1...65_535).contains(port) {
            Self.assignPort(UInt16(port), to: &storage)
            self.downlinkPeerAddress = UDPPeerAddress(storage: storage, length: length)
        }
    }

    private static func parseNumericAddress(_ host: String) -> UDPPeerAddress? {
        var addr4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &addr4) == 1 }) {
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_addr = addr4
            var storage = sockaddr_storage()
            withUnsafeMutablePointer(to: &storage) { pointer in
                pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee = sin }
            }
            return UDPPeerAddress(storage: storage, length: socklen_t(MemoryLayout<sockaddr_in>.size))
        }
        if !host.contains("%") {
            var addr6 = in6_addr()
            if host.withCString({ inet_pton(AF_INET6, $0, &addr6) == 1 }) {
                var sin6 = sockaddr_in6()
                sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                sin6.sin6_family = sa_family_t(AF_INET6)
                sin6.sin6_addr = addr6
                var storage = sockaddr_storage()
                withUnsafeMutablePointer(to: &storage) { pointer in
                    pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee = sin6 }
                }
                return UDPPeerAddress(storage: storage, length: socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        return nil
    }

    func setCallAudioActive(_ active: Bool) {
        queue.async {
            self.callAudioRequested = active
            if active {
                self.startAudioOnQueue()
            } else {
                self.stopAudioOnQueue(deactivateSession: !self.callKitAudioSessionManaged)
            }
        }
    }

    func setCallKitAudioSessionManaged(_ managed: Bool) {
        queue.async {
            self.callKitAudioSessionManaged = managed
            if !managed {
                self.callKitAudioSessionActive = false
                self.stopAudioOnQueue(deactivateSession: false)
            } else if self.callAudioRequested && self.callKitAudioSessionActive {
                self.startAudioOnQueue()
            }
        }
    }

    func setCallKitAudioSessionActive(_ active: Bool) {
        queue.async {
            self.callKitAudioSessionActive = active
            if active {
                self.startAudioOnQueue()
            } else {
                self.stopAudioOnQueue(deactivateSession: false)
            }
        }
    }

    func setMuted(_ muted: Bool) {
        queue.async { self.muted = muted }
    }

    func setSpeakerEnabled(_ enabled: Bool) {
        queue.async {
            self.speakerEnabled = enabled
            do {
                if !self.callKitAudioSessionManaged {
                    let options: AVAudioSession.CategoryOptions = enabled
                        ? [.defaultToSpeaker, .allowBluetooth]
                        : [.allowBluetooth]
                    try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: options)
                }
                try AVAudioSession.sharedInstance().overrideOutputAudioPort(enabled ? .speaker : .none)
            } catch {
                self.audioStatus = error.localizedDescription
                self.publishDiagnostics(force: true)
            }
        }
    }

    private func receiveDatagram() {
        guard socketFD >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 2_048)
        var sender = sockaddr_storage()
        var senderLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let receivedCount = buffer.withUnsafeMutableBytes { bytes in
            withUnsafeMutablePointer(to: &sender) { address in
                address.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(socketFD, bytes.baseAddress, bytes.count, 0, $0, &senderLength)
                }
            }
        }
        guard receivedCount >= 0 else {
            if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                AppLog.error("UDP audio receive failed: \(String(cString: strerror(errno)))")
            }
            return
        }
        let data = Data(buffer.prefix(receivedCount))
        guard let packet = AudioPacketCodec.decode(data), packet.direction == 1 else { return }
        applyResolvedIPv6Scope(to: &sender)
        if let resolvedHostAddress, !Self.sameHostAddress(sender, resolvedHostAddress.storage) {
            return
        }
        rxPackets += 1
        publishDiagnostics()
        downlinkPeerAddress = UDPPeerAddress(storage: sender, length: senderLength)
        if let previous = lastDownlinkSequence {
            let delta = Int32(bitPattern: packet.sequence &- previous)
            if delta <= 0 && delta > -500 {
                return
            }
        }
        lastDownlinkSequence = packet.sequence
        playDownlink(packet.payload)
    }

    private func applyResolvedIPv6Scope(to sender: inout sockaddr_storage) {
        guard sender.ss_family == sa_family_t(AF_INET6),
              let resolvedHostAddress,
              resolvedHostAddress.storage.ss_family == sa_family_t(AF_INET6) else { return }
        var senderAddress = withUnsafePointer(to: sender) { pointer in
            pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
        }
        guard senderAddress.sin6_scope_id == 0 else { return }
        let resolvedAddress = withUnsafePointer(to: resolvedHostAddress.storage) { pointer in
            pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
        }
        senderAddress.sin6_scope_id = resolvedAddress.sin6_scope_id
        withUnsafeMutablePointer(to: &sender) { pointer in
            pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee = senderAddress }
        }
    }

    private func playDownlink(_ payload: Data) {
        guard callAudioRequested,
              let engine,
              engine.isRunning,
              let player,
              let format = playbackFormat,
              scheduledDownlinkBuffers < Self.maxBufferedDownlinkFrames,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320),
              let samples = buffer.floatChannelData?.pointee else {
            return
        }

        for index in 0..<320 {
            let offset = index * 2
            let raw = UInt16(payload[offset]) | (UInt16(payload[offset + 1]) << 8)
            samples[index] = Float(Int16(bitPattern: raw)) / 32_768.0
        }
        buffer.frameLength = 320
        scheduledDownlinkBuffers += 1
        let expectedGeneration = audioGeneration
        player.scheduleBuffer(buffer) { [weak self] in
            self?.queue.async {
                guard let self, self.audioGeneration == expectedGeneration else { return }
                self.scheduledDownlinkBuffers = max(0, self.scheduledDownlinkBuffers - 1)
                if self.scheduledDownlinkBuffers == 0 {
                    self.hasPrimedDownlink = false
                }
            }
        }
        if !player.isPlaying {
            if !hasPrimedDownlink && scheduledDownlinkBuffers < Self.preRollDownlinkFrames {
                return
            }
            hasPrimedDownlink = true
            player.play()
        }
    }

    private func enqueueUplink(_ payload: Data) {
        queue.async {
            guard !self.muted, self.socketFD >= 0,
                  let peerAddress = self.downlinkPeerAddress else { return }
            let timestamp = UInt32(truncatingIfNeeded: Int64(Date().timeIntervalSince1970 * 1_000))
            guard let packet = AudioPacketCodec.encode(
                direction: 2,
                sequence: self.sequence,
                timestampMs: timestamp,
                payload: payload
            ) else { return }
            self.sequence &+= 1
            let sentCount = packet.withUnsafeBytes { bytes in
                withUnsafePointer(to: peerAddress.storage) { address in
                    address.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(self.socketFD, bytes.baseAddress, bytes.count, 0, $0, peerAddress.length)
                    }
                }
            }
            if sentCount == packet.count {
                self.txPackets += 1
                self.publishDiagnostics()
            } else {
                self.audioStatus = "UDP audio send failed: \(String(cString: strerror(errno)))"
                self.publishDiagnostics(force: true)
            }
        }
    }

    private func publishDiagnostics(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        if !force && audioStatus == lastPublishedStatus && lastDiagnosticsPublishedAt >= 0 && now - lastDiagnosticsPublishedAt < 0.2 {
            return
        }
        lastDiagnosticsPublishedAt = now
        lastPublishedStatus = audioStatus
        let rxPackets = self.rxPackets
        let txPackets = self.txPackets
        let audioStatus = self.audioStatus
        DispatchQueue.main.async { [weak self] in
            self?.onDiagnostics?(rxPackets, txPackets, audioStatus)
        }
    }

    private func startAudioOnQueue() {
        guard callAudioRequested, engine == nil, !permissionRequestPending,
              !callKitAudioSessionManaged || callKitAudioSessionActive else { return }
        permissionRequestPending = true
        audioStatus = "Requesting microphone"
        publishDiagnostics(force: true)
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            guard let self else { return }
            self.queue.async {
                self.permissionRequestPending = false
                guard self.callAudioRequested,
                      !self.callKitAudioSessionManaged || self.callKitAudioSessionActive else { return }
                guard granted else {
                    self.audioStatus = "Mic denied"
                    self.publishDiagnostics(force: true)
                    return
                }
                self.configureAndStartAudio()
            }
        }
    }

    private func configureAndStartAudio() {
        guard callAudioRequested,
              !callKitAudioSessionManaged || callKitAudioSessionActive else { return }
        let session = AVAudioSession.sharedInstance()
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        do {
            let options: AVAudioSession.CategoryOptions = speakerEnabled
                ? [.defaultToSpeaker, .allowBluetooth]
                : [.allowBluetooth]
            if !callKitAudioSessionManaged {
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
                try session.setActive(true)
            }

            let input = engine.inputNode
            let inputFormat = input.outputFormat(forBus: 0)
            let outputFormat = engine.outputNode.inputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0,
                  inputFormat.commonFormat == .pcmFormatFloat32,
                  outputFormat.sampleRate > 0,
                  outputFormat.commonFormat == .pcmFormatFloat32 else {
                throw AudioBridgeError.invalidInputFormat
            }
            guard let frameConverter = PCM16FrameConverter(inputFormat: inputFormat, onFrame: { [weak self] frame in
                self?.enqueueUplink(frame)
            }), let playbackFormat else {
                throw AudioBridgeError.converterUnavailable
            }

            engine.attach(player)
            let mixer = engine.mainMixerNode
            guard mixer.outputFormat(forBus: 0).commonFormat == .pcmFormatFloat32 else {
                throw AudioBridgeError.invalidMixerFormat
            }
            engine.connect(player, to: mixer, format: playbackFormat)
            input.installTap(onBus: 0, bufferSize: 1_024, format: inputFormat) { buffer, _ in
                frameConverter.consume(buffer)
            }
            try engine.start()
            self.audioGeneration &+= 1
            self.lastDownlinkSequence = nil
            self.scheduledDownlinkBuffers = 0
            self.hasPrimedDownlink = false
            self.engine = engine
            self.player = player
            audioStatus = "Audio active"
            publishDiagnostics(force: true)
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            if !callKitAudioSessionManaged {
                do {
                    try session.setActive(false, options: .notifyOthersOnDeactivation)
                } catch {
                    AppLog.error("Unable to deactivate audio session after startup failure: \(error)")
                }
            }
            audioStatus = error.localizedDescription
            publishDiagnostics(force: true)
            AppLog.error("Unable to start call audio: \(error)")
        }
    }

    private func stopAudioOnQueue(deactivateSession: Bool) {
        var teardownError: String?
        audioGeneration &+= 1
        scheduledDownlinkBuffers = 0
        hasPrimedDownlink = false
        lastDownlinkSequence = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            player?.stop()
            engine.stop()
            self.player = nil
            self.engine = nil
            if deactivateSession {
                do {
                    try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                } catch {
                    teardownError = "Unable to deactivate audio session: \(error.localizedDescription)"
                    AppLog.error("Unable to deactivate call audio session: \(error)")
                }
            }
        }
        audioStatus = teardownError ?? "Audio inactive"
        publishDiagnostics(force: true)
    }

    private static func assignPort(_ port: UInt16, to storage: inout sockaddr_storage) {
        if storage.ss_family == sa_family_t(AF_INET) {
            withUnsafeMutablePointer(to: &storage) { pointer in
                pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { addr in
                    addr.pointee.sin_port = port.bigEndian
                }
            }
        } else if storage.ss_family == sa_family_t(AF_INET6) {
            withUnsafeMutablePointer(to: &storage) { pointer in
                pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { addr in
                    addr.pointee.sin6_port = port.bigEndian
                }
            }
        }
    }

    private static func sameHostAddress(_ lhs: sockaddr_storage, _ rhs: sockaddr_storage) -> Bool {
        if lhs.ss_family == sa_family_t(AF_INET) && rhs.ss_family == sa_family_t(AF_INET) {
            return withUnsafePointer(to: lhs) { lp in
                withUnsafePointer(to: rhs) { rp in
                    let l = lp.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                    let r = rp.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                    return l == r
                }
            }
        }
        if lhs.ss_family == sa_family_t(AF_INET6) && rhs.ss_family == sa_family_t(AF_INET6) {
            return withUnsafePointer(to: lhs) { lp in
                withUnsafePointer(to: rhs) { rp in
                    var l = lp.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                    var r = rp.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                    return memcmp(&l, &r, MemoryLayout<in6_addr>.size) == 0
                }
            }
        }
        if let mappedV4 = extractIPv4FromMappedV6(lhs), rhs.ss_family == sa_family_t(AF_INET) {
            return withUnsafePointer(to: rhs) { rp in
                mappedV4 == rp.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            }
        }
        if let mappedV4 = extractIPv4FromMappedV6(rhs), lhs.ss_family == sa_family_t(AF_INET) {
            return withUnsafePointer(to: lhs) { lp in
                mappedV4 == lp.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            }
        }
        return false
    }

    private static func extractIPv4FromMappedV6(_ storage: sockaddr_storage) -> in_addr_t? {
        guard storage.ss_family == sa_family_t(AF_INET6) else { return nil }
        return withUnsafePointer(to: storage) { pointer in
            let addr6 = pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            return withUnsafeBytes(of: addr6) { bytes in
                guard bytes.count == 16 else { return nil }
                for idx in 0..<10 where bytes[idx] != 0 { return nil }
                guard bytes[10] == 0xFF && bytes[11] == 0xFF else { return nil }
                var v4: in_addr_t = 0
                withUnsafeMutableBytes(of: &v4) { destination in
                    destination.copyBytes(from: bytes[12..<16])
                }
                return v4
            }
        }
    }
}

private enum AudioBridgeError: Error {
    case invalidInputFormat
    case invalidMixerFormat
    case converterUnavailable
}
