import AVFoundation
import Foundation
import LiveKit

enum AgentReadyWaitResult: Equatable {
    case success(elapsed: TimeInterval)
    case timedOut
    case cancelled
}

enum WebRTCConnectionManagerError: Error {
    case roomUnavailable
}

/// Façade around `LiveKit.Room`.
///
/// Owns the room lifecycle, microphone control, data publish/receive, and
/// surfaces a small set of typed callbacks (connection state, remote speaking,
/// remote disconnect) plus an async readiness API.
///
/// LiveKit observation is split across two `RoomDelegate` instances:
/// - `LiveKitRoomEventDelegate` — data, speaking, remote disconnect, track changes
/// - `LiveKitReadinessDelegate` — signals when the agent's audio track subscribes
///
/// LiveKit room/track types stay internal to this manager; consumers observe
/// audio via ``ConversationAudioObserver`` rather than LiveKit track APIs.
@MainActor
final class WebRTCConnectionManager: WebRTCConnectionManaging {
    /// Fired when the remote agent leaves, the room disconnects, or all remote participants are gone.
    var onDisconnected: ((EndReason) async -> Void)?

    /// Fired when LiveKit receives and parses a protocol event from the room.
    var onEventReceived: (@Sendable (IncomingEvent) -> Void)?

    /// Fired when a remote participant starts or stops speaking.
    var onRemoteSpeakingChanged: (@Sendable (Bool) -> Void)?

    /// Fired when an audio track is published/subscribed/unpublished/unsubscribed,
    /// so callers can (re)attach audio observers to the current tracks.
    var onTracksChanged: (@Sendable () -> Void)?

    var errorHandler: ((Swift.Error?) -> Void)?

    // MARK: – Public state accessors

    private(set) var room: Room?

    var inputTrack: (any AudioTrackProtocol)? {
        room?.localParticipant.firstAudioPublication?.track as? any AudioTrackProtocol
    }

    var agentAudioTrack: (any AudioTrackProtocol)? {
        room?.remoteParticipants.values.first?.firstAudioPublication?.track as? any AudioTrackProtocol
    }

    var isMicrophoneMuted: Bool {
        guard let room else { return true }
        return !room.localParticipant.isMicrophoneEnabled()
    }

    // MARK: – Private

    private var eventDelegate: LiveKitRoomEventDelegate?
    private var readinessDelegate: LiveKitReadinessDelegate?
    private var initiationMetadataWaiter: ConversationInitiationMetadataWaiter?
    private var dataTask: Task<Void, Never>?

    private static let reliableDataPublishOptions = DataPublishOptions(reliable: true)

    private let logger: any Logging
    private let tokenService: any TokenServicing
    private let endpoints: Endpoints

    init(logger: any Logging, tokenService: any TokenServicing, endpoints: Endpoints) {
        self.logger = logger
        self.tokenService = tokenService
        self.endpoints = endpoints
    }

    // MARK: – Public API

    /// Full WebRTC startup sequence: resolve token → request mic permission →
    /// connect room → wait for agent → send init → wait for initiation metadata.
    @MainActor
    func connect(
        auth: ConversationAuth.Voice,
        config: ConversationConfig,
        onStartupStateChange: @escaping (ConversationStartupState) -> Void
    ) async throws -> ConversationStartResult {
        await initiationMetadataWaiter?.cancel()
        let waiter = ConversationInitiationMetadataWaiter(
            timeout: config.startupConfiguration.initiationMetadataTimeout
        )
        initiationMetadataWaiter = waiter
        let startTime = Date()
        var metrics = ConversationStartupMetrics()
        logger.info("Starting conversation startup sequence", context: ["agentId": auth.agentId])

        // 1. Resolve the conversation token.
        onStartupStateChange(.resolvingToken)
        let token = try await runPhase(
            timing: \.tokenFetch, metrics: &metrics
        ) {
            try await tokenService.fetchToken(for: auth, environment: config.environment)
        }

        // 2. Request microphone permission (denial doesn't block startup).
        let permissionGranted = await requestMicrophonePermission()
        try Task.checkCancellation()

        // 3. Connect the LiveKit room.
        onStartupStateChange(.connectingRoom)
        let throwOnMicFailure = !config.continueWithoutMicrophoneOnFailure
        try await runPhase(
            timing: \.roomConnect, metrics: &metrics
        ) {
            try await connectToRoom(
                token: token,
                enableMic: permissionGranted,
                throwOnMicrophoneFailure: throwOnMicFailure,
                networkConfiguration: config.networkConfiguration,
                metadataWaiter: waiter
            )
        }

        // 4. Wait for the agent to be ready (fails outright if it doesn't join in time).
        let agentTimeout = config.startupConfiguration.agentReadyTimeout
        onStartupStateChange(.waitingForAgent(timeout: agentTimeout))
        switch await waitForAgentReady(timeout: agentTimeout) {
        case let .success(elapsed):
            metrics.agentReady = elapsed
            onStartupStateChange(.agentReady(elapsed: elapsed))
        case .timedOut:
            logger.warning("Agent not ready within \(String(format: "%.3f", agentTimeout))s")
            throw ConversationError.connectionFailed(.agentDidNotJoin, "The agent did not join in time.")
        case .cancelled:
            throw CancellationError()
        }

        // 5. Send conversation_initiation_client_data (sent once).
        onStartupStateChange(.sendingConversationInit)
        try await runPhase(
            timing: \.conversationInit, metrics: &metrics
        ) {
            try await send(event: .conversationInit(ConversationInitEvent(config: config)))
        }

        let metadata = try await waitForInitiationMetadata(
            config: config,
            metrics: &metrics,
            startTime: startTime,
            metadataWaiter: waiter,
            onStartupStateChange: onStartupStateChange
        )
        return ConversationStartResult(
            callInfo: CallInfo(agentId: auth.agentId, conversationId: metadata.conversationId),
            metrics: metrics
        )
    }

    /// Race the delegate's "first remote participant joined" signal against `timeout`.
    /// `.timedOut` → `ConversationError.connectionFailed(.agentDidNotJoin, _)`; `.cancelled` → `CancellationError`
    /// (disconnect/release during the wait).
    private func waitForAgentReady(timeout: TimeInterval) async -> AgentReadyWaitResult {
        guard let delegate = readinessDelegate else {
            return .timedOut
        }
        let start = Date()
        return await withTaskGroup(of: AgentReadyWaitResult.self) { group in
            group.addTask {
                do {
                    try await delegate.awaitRemoteParticipant()
                    return .success(elapsed: Date().timeIntervalSince(start))
                } catch is CancellationError {
                    return .cancelled
                } catch {
                    return .timedOut
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return .timedOut
            }
            let first = await group.next()!
            if case .timedOut = first {
                delegate.release()
            }
            group.cancelAll()
            return first
        }
    }

    func send(data: Data) async throws {
        guard let room else {
            throw ConnectionManagerError.notConnected
        }
        do {
            try await room.localParticipant.publish(data: data, options: Self.reliableDataPublishOptions)
        } catch {
            errorHandler?(error)
            throw error
        }
    }

    func setMicrophoneMuted(_ muted: Bool) async throws {
        guard let room else {
            throw WebRTCConnectionManagerError.roomUnavailable
        }
        do {
            try await room.localParticipant.setMicrophone(enabled: !muted)
        } catch {
            errorHandler?(error)
            throw error
        }
    }

    func setAgentMuted(_ muted: Bool) {
        (agentAudioTrack as? RemoteAudioTrack)?.volume = muted ? 0 : 1
    }

    /// Establish the LiveKit room connection (the low-level room/mic primitive
    /// used by `connect`).
    ///
    /// - Parameters:
    ///   - token: Conversation token to authenticate the room with.
    ///   - enableMic: Whether to enable the local microphone immediately.
    ///   - throwOnMicrophoneFailure: If true, throws error when microphone setup fails.
    ///     If false, logs warning and continues.
    private func connectToRoom(
        token: String,
        enableMic: Bool,
        throwOnMicrophoneFailure: Bool,
        networkConfiguration: WebRTCConfiguration,
        metadataWaiter: ConversationInitiationMetadataWaiter
    ) async throws {
        dataTask?.cancel()
        readinessDelegate?.release()

        let readinessDelegate = LiveKitReadinessDelegate(logger: logger)
        self.readinessDelegate = readinessDelegate

        let logger = logger
        let (dataStream, dataContinuation) = AsyncStream.makeStream(of: Data.self)
        let eventDelegate = LiveKitRoomEventDelegate(
            onData: { dataContinuation.yield($0) },
            onRemoteSpeaking: { [weak self] isSpeaking in
                Task { @MainActor [weak self] in
                    self?.onRemoteSpeakingChanged?(isSpeaking)
                }
            },
            onRemoteDisconnect: { [weak self] reason in
                await self?.handleRemoteDisconnect(reason)
            },
            onTracksChanged: { [weak self] in
                Task { @MainActor in self?.onTracksChanged?() }
            }
        )
        self.eventDelegate = eventDelegate
        // One consumer preserves packet order while parsing off the main actor.
        dataTask = Task { [weak self] in
            for await data in dataStream {
                await Self.handleIncomingData(
                    data,
                    metadataWaiter: metadataWaiter,
                    logger: logger,
                    onEvent: { [weak self] event in
                        self?.onEventReceived?(event)
                    }
                )
            }
        }

        let room = Room(roomOptions: RoomOptions(singlePeerConnection: true))
        self.room = room
        room.delegates.add(delegate: eventDelegate)
        room.delegates.add(delegate: readinessDelegate)

        let connectOptions = networkConfiguration.strategy == .relayOnly
            ? ConnectOptions(iceTransportPolicy: .relay)
            : nil

        let connectStart = Date()
        do {
            try await room.connect(
                url: endpoints.voiceWebSocket.absoluteString,
                token: token,
                connectOptions: connectOptions
            )
            logger.info("LiveKit room.connect completed", context: ["duration": "\(Date().timeIntervalSince(connectStart))"])
        } catch {
            logger.error("LiveKit room.connect failed", context: ["error": "\(error)"])
            errorHandler?(error)
            throw error
        }

        if enableMic {
            do {
                try await room.localParticipant.setMicrophone(enabled: true)
                logger.info("Microphone enabled successfully")
            } catch {
                logger.error("Failed to enable microphone", context: ["error": "\(error)"])
                errorHandler?(error)

                if throwOnMicrophoneFailure {
                    throw ConversationError.microphoneFailed(error.localizedDescription)
                } else {
                    logger.warning("Continuing without microphone due to error handling policy")
                }
            }
        }
    }

    /// Disconnect and tear down.
    func disconnect() async {
        onEventReceived = nil
        onDisconnected = nil
        errorHandler = nil
        onRemoteSpeakingChanged = nil
        onTracksChanged = nil

        await initiationMetadataWaiter?.cancel()
        initiationMetadataWaiter = nil
        dataTask?.cancel()
        dataTask = nil
        readinessDelegate?.release()
        readinessDelegate = nil

        await room?.disconnect()
        room = nil
        eventDelegate = nil
    }

    private func handleRemoteDisconnect(_ reason: EndReason) async {
        await onDisconnected?(reason)
    }

    // MARK: – Private helpers

    /// Run one startup phase, recording its duration into `metrics[keyPath:]`.
    @MainActor
    private func runPhase<T: Sendable>(
        timing keyPath: WritableKeyPath<ConversationStartupMetrics, TimeInterval?>,
        metrics: inout ConversationStartupMetrics,
        _ body: () async throws -> T
    ) async throws -> T {
        let start = Date()
        let result = try await body()
        metrics[keyPath: keyPath] = Date().timeIntervalSince(start)
        return result
    }

    private func requestMicrophonePermission() async -> Bool {
        #if os(macOS)
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            true
        case .notDetermined:
            await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            false
        @unknown default:
            false
        }
        #elseif os(visionOS)
        await AVAudioApplication.requestRecordPermission()
        #elseif os(tvOS)
        false
        #else
        if #available(iOS 17.0, macCatalyst 17.0, *) {
            // The async API: no completion handler, so nothing runs on AVAudioSession's own queue.
            await AVAudioApplication.requestRecordPermission()
        } else {
            // This class is @MainActor, so a plain closure here inherits main-actor isolation, and AVAudioSession calls
            // it on its own queue: the Swift runtime traps (EXC_BREAKPOINT in dispatch_assert_queue) on every connect.
            // A @Sendable closure is nonisolated, so it may run on any queue.
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                AVAudioSession.sharedInstance().requestRecordPermission { @Sendable granted in
                    continuation.resume(returning: granted)
                }
            }
        }
        #endif
    }
}

/// The agent joins with an identity prefixed `agent`; other participants don't.
private func isAgentParticipant(_ participant: Participant) -> Bool {
    (participant.identity.map { String(describing: $0) } ?? "").hasPrefix("agent")
}

// MARK: – Room event delegate

/// `RoomDelegate` that forwards data, remote speaking, remote-disconnect, and
/// audio track availability events to manager-supplied closures.
final class LiveKitRoomEventDelegate: RoomDelegate, @unchecked Sendable {
    private let onData: @Sendable (Data) -> Void
    private let onRemoteSpeaking: @Sendable (Bool) -> Void
    private let onRemoteDisconnect: @Sendable (EndReason) async -> Void
    private let onTracksChanged: @Sendable () -> Void

    /// LiveKit calls the delegate in order on one queue, so the first end is picked here: the
    /// tasks that forward it could run out of order.
    private let endLock = NSLock()
    private var endReported = false

    init(
        onData: @escaping @Sendable (Data) -> Void,
        onRemoteSpeaking: @escaping @Sendable (Bool) -> Void,
        onRemoteDisconnect: @escaping @Sendable (EndReason) async -> Void,
        onTracksChanged: @escaping @Sendable () -> Void = {}
    ) {
        self.onData = onData
        self.onRemoteSpeaking = onRemoteSpeaking
        self.onRemoteDisconnect = onRemoteDisconnect
        self.onTracksChanged = onTracksChanged
    }

    nonisolated func room(
        _: Room, participant _: RemoteParticipant?, didReceiveData data: Data,
        forTopic _: String, encryptionType _: EncryptionType
    ) {
        onData(data)
    }

    nonisolated func room(_: Room, didUpdateSpeakingParticipants participants: [Participant]) {
        // The agent is a remote participant, so any active remote speaker means it's speaking.
        onRemoteSpeaking(participants.contains { $0 is RemoteParticipant })
    }

    nonisolated func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) {
        guard Self.leaveEndsConversation(
            isAgent: isAgentParticipant(participant),
            isStillListed: room.remoteParticipants.values.contains { $0 === participant },
            othersRemain: !room.remoteParticipants.isEmpty,
            roomState: room.connectionState
        ) else { return }
        reportEnd(.agentEnded())
    }

    /// Whether a participant leaving is the agent ending the conversation. LiveKit reports every
    /// participant, still listed, before a room teardown or full reconnect drops it; that isn't a
    /// leave, and `didDisconnectWithError` reports the end if the room goes down.
    static func leaveEndsConversation(
        isAgent: Bool,
        isStillListed: Bool,
        othersRemain: Bool,
        roomState: ConnectionState
    ) -> Bool {
        roomState == .connected && !isStillListed && (isAgent || !othersRemain)
    }

    nonisolated func room(_: Room, didDisconnectWithError error: LiveKitError?) {
        reportEnd(Self.endReason(for: error))
    }

    /// The server closing the room, or removing this participant from it, is the agent ending the
    /// conversation; any other disconnect is an error.
    static func endReason(for error: LiveKitError?) -> EndReason {
        guard let error else {
            return .error(EndReason.Details(message: "LiveKit room disconnected"))
        }
        let details = EndReason.Details(
            message: "LiveKit room disconnected: \(error.localizedDescription)",
            roomDisconnectReason: EndReason.RoomDisconnectReason(error.type)
        )
        switch error.type {
        case .cancelled, .participantRemoved, .roomDeleted:
            return .agentEnded(details)
        default:
            return .error(details)
        }
    }

    private func reportEnd(_ reason: EndReason) {
        endLock.lock()
        let isFirst = !endReported
        endReported = true
        endLock.unlock()
        guard isFirst else { return }
        Task { [onRemoteDisconnect] in
            await onRemoteDisconnect(reason)
        }
    }

    /// Audio track availability changes — used to (re)attach audio observers.
    nonisolated func room(_: Room, participant _: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
        guard publication.kind == .audio else { return }
        onTracksChanged()
    }

    nonisolated func room(_: Room, participant _: RemoteParticipant, didUnsubscribeTrack publication: RemoteTrackPublication) {
        guard publication.kind == .audio else { return }
        onTracksChanged()
    }

    nonisolated func room(_: Room, participant _: LocalParticipant, didPublishTrack publication: LocalTrackPublication) {
        guard publication.kind == .audio else { return }
        onTracksChanged()
    }

    nonisolated func room(_: Room, participant _: LocalParticipant, didUnpublishTrack publication: LocalTrackPublication) {
        guard publication.kind == .audio else { return }
        onTracksChanged()
    }
}

extension EndReason.RoomDisconnectReason {
    /// LiveKit's Swift SDK keeps the server's `DisconnectReason` internal and turns it into the error
    /// type below, folding every reason it doesn't name into `.unknown`. `nil` for an error type that
    /// no `DisconnectReason` maps to, such as a network failure.
    init?(_ type: LiveKitErrorType) {
        switch type {
        case .cancelled: self = .clientInitiated
        case .duplicateIdentity: self = .duplicateIdentity
        case .serverShutdown: self = .serverShutdown
        case .participantRemoved: self = .participantRemoved
        case .roomDeleted: self = .roomDeleted
        case .stateMismatch: self = .stateMismatch
        case .joinFailure: self = .joinFailure
        case .unknown: self = .unknown
        default: return nil
        }
    }
}

// MARK: – Readiness delegate

/// Observes LiveKit and signals exactly one event: the first remote participant
/// has joined the room (the "safe to send" signal). Holds no timing policy; callers
/// race `awaitRemoteParticipant()` against their own timeout.
@MainActor
final class LiveKitReadinessDelegate: RoomDelegate {
    private let logger: any Logging
    private var continuation: CheckedContinuation<Void, Error>?
    private var outcome: Result<Void, Error>?

    init(logger: any Logging) {
        self.logger = logger
    }

    /// Suspend until the first remote participant joins. Throws `CancellationError`
    /// if the awaiting task is cancelled or `release()` is called (e.g. on disconnect).
    /// Single-caller — there's exactly one `waitForAgentReady` per connection lifetime.
    func awaitRemoteParticipant() async throws {
        if let outcome { return try outcome.get() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if let outcome {
                    cont.resume(with: outcome)
                } else if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                } else {
                    continuation = cont
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(.failure(CancellationError())) }
        }
    }

    /// Resolve the in-flight awaiter (if any) with `CancellationError`. Called by
    /// the manager on disconnect (or before swapping in a fresh delegate on reconnect).
    func release() {
        finish(.failure(CancellationError()))
    }

    // MARK: - RoomDelegate

    nonisolated func roomDidConnect(_ room: Room) {
        Task { @MainActor in
            if room.remoteParticipants.values.contains(where: isAgentParticipant) { self.markReady() }
        }
    }

    nonisolated func room(_: Room, participantDidConnect participant: RemoteParticipant) {
        Task { @MainActor in
            if isAgentParticipant(participant) { self.markReady() }
        }
    }

    // MARK: - Private

    private func markReady() {
        logger.debug("Agent joined")
        finish(.success(()))
    }

    private func finish(_ result: Result<Void, Error>) {
        guard outcome == nil else { return }
        outcome = result
        continuation?.resume(with: result)
        continuation = nil
    }
}
