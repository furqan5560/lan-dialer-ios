import AVFoundation
import CallKit
import Foundation

@MainActor
final class CallKitManager: NSObject, @preconcurrency CXProviderDelegate {
    private let provider: CXProvider
    private let controller = CXCallController()

    private(set) var activeCallUUID: UUID?
    private var speakerEnabled = true
    var onAnswer: ((UUID) -> Void)?
    var onEnd: ((UUID) -> Void)?
    var onMute: ((Bool) -> Void)?
    var onAudioSessionActivationChanged: ((Bool) -> Void)?
    var onAudioSessionManagementChanged: ((Bool) -> Void)?
    var onCallEnded: ((UUID) -> Void)?
    var onProviderReset: ((UUID?) -> Void)?
    var onIncomingCallReportFailed: ((UUID) -> Void)?

    override init() {
        let configuration = CXProviderConfiguration(localizedName: "LANDialer")
        configuration.supportsVideo = false
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportedHandleTypes = [.phoneNumber, .generic]
        provider = CXProvider(configuration: configuration)
        super.init()
        provider.setDelegate(self, queue: .main)
    }

    func updateIncomingCall(uuid: UUID, handle: String, displayName: String?) {
        guard activeCallUUID == uuid else { return }
        let handleType: CXHandle.HandleType = handle.isEmpty ? .generic : .phoneNumber
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: handleType, value: handle.isEmpty ? "Unknown caller" : handle)
        update.localizedCallerName = displayName
        update.hasVideo = false
        provider.reportCall(with: uuid, updated: update)
    }

    func reportIncomingCall(uuid: UUID, handle: String, displayName: String?) {
        activeCallUUID = uuid
        onAudioSessionManagementChanged?(true)

        let handleType: CXHandle.HandleType = handle.isEmpty ? .generic : .phoneNumber
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: handleType, value: handle.isEmpty ? "Unknown caller" : handle)
        update.localizedCallerName = displayName
        update.hasVideo = false

        provider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
            guard let error else { return }
            AppLog.error("Unable to report incoming CallKit call: \(error)")
            Task { @MainActor in
                guard let self, self.activeCallUUID == uuid else { return }
                self.onIncomingCallReportFailed?(uuid)
                self.clearActiveCall(uuid: uuid)
            }
        }
    }

    func requestAnswer(for uuid: UUID, onFailure: @escaping () -> Void) {
        controller.request(CXTransaction(action: CXAnswerCallAction(call: uuid))) { error in
            guard let error else { return }
            AppLog.error("Unable to request CallKit answer: \(error)")
            Task { @MainActor in onFailure() }
        }
    }

    func requestEnd(for uuid: UUID, onFailure: @escaping () -> Void) {
        controller.request(CXTransaction(action: CXEndCallAction(call: uuid))) { error in
            guard let error else { return }
            AppLog.error("Unable to request CallKit call end: \(error)")
            Task { @MainActor in onFailure() }
        }
    }

    func setSpeakerEnabled(_ enabled: Bool) {
        speakerEnabled = enabled
    }

    func reportCallEnded(uuid: UUID, reason: CXCallEndedReason) {
        guard activeCallUUID == uuid else { return }
        provider.reportCall(with: uuid, endedAt: Date(), reason: reason)
        finishCall(uuid: uuid)
    }

    func providerDidReset(_ provider: CXProvider) {
        let uuid = activeCallUUID
        onAudioSessionActivationChanged?(false)
        onAudioSessionManagementChanged?(false)
        activeCallUUID = nil
        onProviderReset?(uuid)
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        guard activeCallUUID == action.callUUID else {
            action.fail()
            return
        }

        do {
            let session = AVAudioSession.sharedInstance()
            let options: AVAudioSession.CategoryOptions = speakerEnabled
                ? [.allowBluetooth, .defaultToSpeaker]
                : [.allowBluetooth]
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
            onAnswer?(action.callUUID)
            action.fulfill()
        } catch {
            AppLog.error("Unable to configure audio for CallKit answer: \(error)")
            action.fail()
        }
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        guard activeCallUUID == action.callUUID else {
            action.fulfill()
            return
        }
        onEnd?(action.callUUID)
        onAudioSessionActivationChanged?(false)
        provider.reportCall(with: action.callUUID, endedAt: Date(), reason: .remoteEnded)
        finishCall(uuid: action.callUUID)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        onMute?(action.isMuted)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        onAudioSessionActivationChanged?(true)
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        onAudioSessionActivationChanged?(false)
    }

    private func finishCall(uuid: UUID) {
        guard activeCallUUID == uuid else { return }
        onAudioSessionActivationChanged?(false)
        onAudioSessionManagementChanged?(false)
        activeCallUUID = nil
        onCallEnded?(uuid)
    }

    private func clearActiveCall(uuid: UUID) {
        guard activeCallUUID == uuid else { return }
        onAudioSessionActivationChanged?(false)
        onAudioSessionManagementChanged?(false)
        activeCallUUID = nil
        onCallEnded?(uuid)
    }
}
