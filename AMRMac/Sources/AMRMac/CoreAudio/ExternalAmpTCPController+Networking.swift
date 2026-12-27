//
//  ExternalAmpTCPController+Networking.swift
//  AMRMac
//
//  NWConnection Persistent TCP Socket Lifecycle, Connection Probing,
//  Fragmented ASCII Push Stream Parser & Separate Pending Volume/Mute Queues
//

import Foundation
import Network

extension ExternalAmpTCPController {

    /// Probes the TCP connection to the amplifier (with automatic multi-attempt retries for waking Standby/Eco NICs),
    /// sends a status query command, and reports the result on the main thread.
    public func testConnection(
        profile: ExternalAmpProfile,
        host: String,
        port: UInt16,
        maxAttempts: Int = 3,
        retryDelaySec: TimeInterval = 0.55,
        completion: @escaping @Sendable (_ success: Bool, _ message: String) -> Void
    ) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            DispatchQueue.main.async {
                completion(
                    false,
                    AMRLocalization.tr(
                        "🟠 Enter the amplifier IP address to test connection",
                        "🟠 Укажите IP-адрес усилителя для проверки соединения"
                    )
                )
            }
            return
        }
        let validPort = port > 0 ? port : profile.defaultPort
        guard let nwPort = NWEndpoint.Port(rawValue: validPort) else {
            DispatchQueue.main.async {
                completion(
                    false,
                    AMRLocalization.tr(
                        "❌ Invalid TCP port: \(validPort)",
                        "❌ Некорректный TCP-порт: \(validPort)"
                    )
                )
            }
            return
        }

        let totalAttempts = max(1, min(5, maxAttempts))
        let probeQueue = DispatchQueue(label: "com.amr.ext-amp-probe", qos: .userInitiated)

        final class ProbeCoordinator: @unchecked Sendable {
            var finishedOverall = false
            var currentAttempt = 0
            var activeConn: NWConnection?
            var lastFailureMessage: String?
            var detectedVolume: Int?
            var detectedMute: Bool?
            var detectedPower: Bool?
        }
        let coord = ProbeCoordinator()

        let finishOverall: @Sendable (Bool, String) -> Void = { [weak self] ok, msg in
            guard !coord.finishedOverall else { return }
            coord.finishedOverall = true
            coord.activeConn?.stateUpdateHandler = nil
            coord.activeConn?.cancel()
            coord.activeConn = nil
            if ok, let self {
                let lockedTo100 = PlaybackStateStore.shared.isVolumeLockedTo100
                let matchesActiveConfig = self.lock.withLock { () -> Bool in
                    self._cachedVolumeLockedTo100 = lockedTo100
                    let isMatching = self._isEnabled &&
                        self._profile == profile &&
                        self._host == trimmedHost &&
                        self._port == validPort &&
                        lockedTo100
                    guard isMatching else { return false }
                    if let p = coord.detectedPower {
                        self._isPoweredOn = p
                    }
                    if let v = coord.detectedVolume {
                        if v == 0 && self._baseListeningVolume > 0 {
                            NSLog("[ExternalAmpTCP] testConnection zero-jump guard: ignoring detectedVolume=0 while base=%d", self._baseListeningVolume)
                        } else {
                            self.hasSyncedVolumeWithAmp = true
                            self._currentVolume = v
                            let effectiveMax = max(1, min(100, min(self._maxVolumeCap, profile.nativeMaxVolume)))
                            if self._isSoundCheckEnabled && self.lastPersistedAmpVolume > 0 && v == self.lastPersistedAmpVolume {
                                self.appliedVolumeOffset = v - self._baseListeningVolume
                            } else {
                                let resolved = self.resolveBaseAndOffsetForManualVolume(v, effectiveMax: effectiveMax)
                                self._baseListeningVolume = resolved.base
                                if self._isSoundCheckEnabled {
                                    self._currentTrackVolumeOffset = resolved.offset
                                    self.appliedVolumeOffset = resolved.offset
                                }
                            }
                        }
                    }
                    if let m = coord.detectedMute {
                        self._isMuted = m
                    }
                    self._lastError = nil
                    self._reconnectAttemptCount = 0
                    self._isReconnecting = false
                    self._nextReconnectAt = nil
                    return true
                }
                if matchesActiveConfig {
                    self.reconfigureConnection()
                    self.notifyStateChanged()
                }
            }
            DispatchQueue.main.async {
                completion(ok, msg)
            }
        }

        @Sendable func runAttempt(_ attemptNumber: Int) {
            guard !coord.finishedOverall else { return }
            coord.currentAttempt = attemptNumber

            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.connectionTimeout = 2
            tcpOptions.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcpOptions)
            let probeConn = NWConnection(host: NWEndpoint.Host(trimmedHost), port: nwPort, using: params)
            coord.activeConn = probeConn

            final class AttemptState: @unchecked Sendable {
                var attemptDone = false
                var tcpConnected = false
                var responseBuffer = ""
            }
            let attemptState = AttemptState()

            let retrySuffix: String = (attemptNumber > 1)
                ? AMRLocalization.tr(" (attempt \(attemptNumber)/\(totalAttempts))", " (попытка \(attemptNumber)/\(totalAttempts))")
                : ""

            let handleAttemptFailure: @Sendable (String) -> Void = { failureMsg in
                guard !coord.finishedOverall, !attemptState.attemptDone else { return }
                attemptState.attemptDone = true
                coord.lastFailureMessage = failureMsg
                probeConn.stateUpdateHandler = nil
                probeConn.cancel()
                if coord.activeConn === probeConn {
                    coord.activeConn = nil
                }
                if attemptNumber < totalAttempts {
                    NSLog(
                        "[ExternalAmpTCP] 🔄 testConnection attempt %d/%d to %@:%u failed — retrying in %.2fs...",
                        attemptNumber,
                        totalAttempts,
                        trimmedHost,
                        validPort,
                        retryDelaySec
                    )
                    probeQueue.asyncAfter(deadline: .now() + max(0.05, retryDelaySec)) {
                        runAttempt(attemptNumber + 1)
                    }
                } else {
                    finishOverall(false, failureMsg)
                }
            }

            @Sendable func receiveNextProbeChunk() {
                probeConn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, isComplete, error in
                    guard !coord.finishedOverall, !attemptState.attemptDone else { return }
                    if let data, !data.isEmpty,
                       let str = profile.decodeWireChunk(data) {
                        attemptState.responseBuffer.append(str)
                        let delimiters = profile.tokenDelimiters
                        let tokens = attemptState.responseBuffer.split(whereSeparator: { delimiters.contains($0) }).map(String.init)
                        for tok in tokens {
                            let parsed = profile.parseStatusToken(tok)
                            if let v = parsed.volume { coord.detectedVolume = v }
                            if let m = parsed.muted { coord.detectedMute = m }
                            if let p = parsed.poweredOn { coord.detectedPower = p }
                        }
                    }
                    if let vol = coord.detectedVolume {
                        attemptState.attemptDone = true
                        let muteStr = (coord.detectedMute == true) ? " • MUTE" : ""
                        let pwrStr = (coord.detectedPower == false) ? " • STANDBY" : ""
                        finishOverall(
                            true,
                            AMRLocalization.tr(
                                "✅ Connected: \(profile.displayName) (\(trimmedHost):\(validPort)) replied • Volume: \(vol)%\(muteStr)\(pwrStr)\(retrySuffix)",
                                "✅ Соединение установлено: \(profile.displayName) (\(trimmedHost):\(validPort)) ответил • Громкость: \(vol)%\(muteStr)\(pwrStr)\(retrySuffix)"
                            )
                        )
                    } else if coord.detectedPower == false {
                        attemptState.attemptDone = true
                        finishOverall(
                            true,
                            AMRLocalization.tr(
                                "✅ Connected: \(profile.displayName) (\(trimmedHost):\(validPort)) replied • STANDBY\(retrySuffix)",
                                "✅ Соединение установлено: \(profile.displayName) (\(trimmedHost):\(validPort)) в режиме STANDBY\(retrySuffix)"
                            )
                        )
                    } else if isComplete || error != nil {
                        attemptState.attemptDone = true
                        finishOverall(
                            true,
                            AMRLocalization.tr(
                                "✅ Connected: \(profile.displayName) (\(trimmedHost):\(validPort)) reachable via TCP\(retrySuffix)",
                                "✅ Соединение установлено: \(profile.displayName) (\(trimmedHost):\(validPort)) доступен по TCP\(retrySuffix)"
                            )
                        )
                    } else {
                        receiveNextProbeChunk()
                    }
                }
            }

            probeQueue.asyncAfter(deadline: .now() + 2.4) {
                guard !coord.finishedOverall, !attemptState.attemptDone else { return }
                if attemptState.tcpConnected {
                    attemptState.attemptDone = true
                    finishOverall(
                        true,
                        AMRLocalization.tr(
                            "✅ TCP socket reachable: \(profile.displayName) (\(trimmedHost):\(validPort)) connected\(retrySuffix)",
                            "✅ TCP-сокет доступен: \(profile.displayName) (\(trimmedHost):\(validPort)) подключен\(retrySuffix)"
                        )
                    )
                } else {
                    handleAttemptFailure(
                        AMRLocalization.tr(
                            "❌ Connection timeout to \(profile.displayName) (\(trimmedHost):\(validPort)) after \(totalAttempts) attempts — check IP, port, and network",
                            "❌ Таймаут подключения к \(profile.displayName) (\(trimmedHost):\(validPort)) после \(totalAttempts) попыток — проверьте IP, порт и сеть"
                        )
                    )
                }
            }

            probeConn.stateUpdateHandler = { connState in
                guard !coord.finishedOverall, !attemptState.attemptDone else { return }
                switch connState {
                case .ready:
                    attemptState.tcpConnected = true
                    let query = profile.buildQueryStatusCommand(includePower: true)
                    if let data = profile.encodeWireData(query) {
                        probeConn.send(content: data, completion: .contentProcessed { _ in })
                    }
                    receiveNextProbeChunk()
                    probeQueue.asyncAfter(deadline: .now() + 1.1) {
                        guard !coord.finishedOverall, !attemptState.attemptDone else { return }
                        attemptState.attemptDone = true
                        if let vol = coord.detectedVolume {
                            let muteStr = (coord.detectedMute == true) ? " • MUTE" : ""
                            let pwrStr = (coord.detectedPower == false) ? " • STANDBY" : ""
                            finishOverall(
                                true,
                                AMRLocalization.tr(
                                    "✅ Connected: \(profile.displayName) (\(trimmedHost):\(validPort)) replied • Volume: \(vol)%\(muteStr)\(pwrStr)\(retrySuffix)",
                                    "✅ Соединение установлено: \(profile.displayName) (\(trimmedHost):\(validPort)) ответил • Громкость: \(vol)%\(muteStr)\(pwrStr)\(retrySuffix)"
                                )
                            )
                        } else if coord.detectedPower == false {
                            finishOverall(
                                true,
                                AMRLocalization.tr(
                                    "✅ Connected: \(profile.displayName) (\(trimmedHost):\(validPort)) replied • STANDBY\(retrySuffix)",
                                    "✅ Соединение установлено: \(profile.displayName) (\(trimmedHost):\(validPort)) в режиме STANDBY\(retrySuffix)"
                                )
                            )
                        } else {
                            finishOverall(
                                true,
                                AMRLocalization.tr(
                                    "✅ TCP socket reachable: \(profile.displayName) (\(trimmedHost):\(validPort)) connected\(retrySuffix)",
                                    "✅ TCP-сокет доступен: \(profile.displayName) (\(trimmedHost):\(validPort)) подключен\(retrySuffix)"
                                )
                            )
                        }
                    }

                case .waiting(let error):
                    handleAttemptFailure(
                        AMRLocalization.tr(
                            "❌ Connection error to \(trimmedHost):\(validPort): \(error.localizedDescription)",
                            "❌ Ошибка подключения к \(trimmedHost):\(validPort): \(error.localizedDescription)"
                        )
                    )

                case .failed(let error):
                    handleAttemptFailure(
                        AMRLocalization.tr(
                            "❌ Connection error to \(trimmedHost):\(validPort): \(error.localizedDescription)",
                            "❌ Ошибка подключения к \(trimmedHost):\(validPort): \(error.localizedDescription)"
                        )
                    )

                default:
                    break
                }
            }

            probeConn.start(queue: probeQueue)
        }

        probeQueue.async {
            runAttempt(1)
        }
    }

    // MARK: - Internal Connection Lifecycle

    internal func reconfigureConnection() {
        queue.async { [weak self] in
            self?.teardownConnectionOnQueue()
            guard let self else { return }
            let lockedTo100 = PlaybackStateStore.shared.isVolumeLockedTo100
            let (shouldConnect, host, port) = self.lock.withLock { () -> (Bool, String, UInt16) in
                self._cachedVolumeLockedTo100 = lockedTo100
                let active = self._isEnabled &&
                    lockedTo100 &&
                    !self._host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                return (active, self._host, self._port)
            }
            if shouldConnect {
                self.connectOnQueue(host: host, port: port)
            }
        }
    }

    internal func teardownConnectionOnQueue() {
        pollTimer?.cancel()
        pollTimer = nil
        reconnectTimer?.cancel()
        reconnectTimer = nil
        connectTimeoutTimer?.cancel()
        connectTimeoutTimer = nil
        connectionVerifyTimer?.cancel()
        connectionVerifyTimer = nil
        stableReadyResetTimer?.cancel()
        stableReadyResetTimer = nil
        isCurrentConnectionVerified = false
        let isStillActive = lock.withLock {
            _isEnabled && _cachedVolumeLockedTo100 && !_host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if !isStillActive {
            warmupTickTimer?.cancel()
            warmupTickTimer = nil
            idleStandbyTimer?.cancel()
            idleStandbyTimer = nil
        }
        receiveBuffer.removeAll(keepingCapacity: false)

        if let conn = connection {
            conn.stateUpdateHandler = nil
            conn.viabilityUpdateHandler = nil
            conn.betterPathUpdateHandler = nil
            conn.cancel()
            connection = nil
        }

        let wasConnected = lock.withLock {
            let prev = _isConnected
            _isConnected = false
            if !isStillActive {
                _isReconnecting = false
                _reconnectAttemptCount = 0
                _nextReconnectAt = nil
            }
            return prev
        }
        if wasConnected {
            notifyStateChanged()
        }
    }

    internal func connectOnQueue(host: String, port: UInt16) {
        reconnectTimer?.cancel()
        reconnectTimer = nil
        connectTimeoutTimer?.cancel()
        connectTimeoutTimer = nil
        connectionVerifyTimer?.cancel()
        connectionVerifyTimer = nil
        stableReadyResetTimer?.cancel()
        stableReadyResetTimer = nil
        isCurrentConnectionVerified = false

        if let existing = connection {
            existing.stateUpdateHandler = nil
            existing.viabilityUpdateHandler = nil
            existing.betterPathUpdateHandler = nil
            existing.cancel()
            connection = nil
        }

        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            lock.withLock {
                _isConnected = false
                _isReconnecting = false
                _nextReconnectAt = nil
                _lastError = AMRLocalization.tr("Invalid port \(port)", "Некорректный порт \(port)")
            }
            notifyStateChanged()
            return
        }

        let attemptTimeoutSec = lock.withLock { connectAttemptTimeoutForTesting } ?? 4.5
        let tcpTimeoutInt = max(1, Int(ceil(attemptTimeoutSec)))

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.connectionTimeout = tcpTimeoutInt
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 25
        tcpOptions.keepaliveInterval = 10
        tcpOptions.keepaliveCount = 3
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)

        let conn = NWConnection(host: NWEndpoint.Host(trimmedHost), port: nwPort, using: params)
        self.connection = conn
        self.connectStartedAt = Date()

        // Explicit handshake watchdog so a stuck `.preparing` / dropped SYN attempt never hangs forever
        let hsTimer = DispatchSource.makeTimerSource(queue: queue)
        hsTimer.schedule(deadline: .now() + max(0.08, attemptTimeoutSec), leeway: .milliseconds(80))
        hsTimer.setEventHandler { [weak self, weak conn] in
            guard let self, let conn, self.connection === conn else { return }
            self.connectTimeoutTimer?.cancel()
            self.connectTimeoutTimer = nil
            guard !self.lock.withLock({ self._isConnected }) else { return }
            NSLog("[ExternalAmpTCP] ⏱️ Connect handshake timed out (%@:%u) — scheduling retry...", trimmedHost, port)
            self.lock.withLock {
                self._isConnected = false
                self._lastError = AMRLocalization.tr("Connection timed out", "Таймаут подключения")
            }
            self.scheduleReconnectOnQueue(reason: "connect-timeout")
        }
        self.connectTimeoutTimer = hsTimer
        hsTimer.resume()

        conn.viabilityUpdateHandler = { [weak self, weak conn] isViable in
            guard let self, let conn, self.connection === conn else { return }
            if !isViable && self.lock.withLock({ self._isConnected }) {
                NSLog("[ExternalAmpTCP] ⚠️ Network path became non-viable (%@:%u) — reconnecting...", trimmedHost, port)
                self.lock.withLock {
                    self._isConnected = false
                    self._lastError = AMRLocalization.tr("Network path lost", "Потерян сетевой маршрут")
                }
                self.scheduleReconnectOnQueue(reason: "network-not-viable")
            }
        }

        conn.betterPathUpdateHandler = { [weak self, weak conn] betterPathAvailable in
            guard let self, let conn, self.connection === conn, betterPathAvailable else { return }
            NSLog("[ExternalAmpTCP] 🔀 Better network path available (%@:%u) — refreshing TCP socket...", trimmedHost, port)
            self.lock.withLock {
                self._reconnectAttemptCount = 0
                self._nextReconnectAt = nil
            }
            self.scheduleReconnectOnQueue(reason: "better-path", immediateOverrideDelay: 0.20)
        }

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, self.connection === conn else { return }
            switch state {
            case .ready:
                self.connectTimeoutTimer?.cancel()
                self.connectTimeoutTimer = nil
                self.connectionVerifyTimer?.cancel()
                self.connectionVerifyTimer = nil
                self.isCurrentConnectionVerified = false
                self.lastInboundWireActivityAt = Date()
                self.receiveBuffer.removeAll(keepingCapacity: false)
                self.startReceiveLoopOnQueue(for: conn)

                // Single-client embedded TCP stacks (e.g. Rotel lwIP on port 9590) often accept SYN -> SYN-ACK (`.ready`)
                // and send TCP RST (`ECONNRESET`) 3–20 ms later when their single socket slot is occupied or wedged.
                // Probe status first and verify the socket on first inbound wire byte OR steady survival before declaring `_isConnected = true`
                // or consuming `pending*Command` slots so UI never flickers and pending commands are never lost!
                let (prof, verifyGraceSec) = self.lock.withLock { () -> (ExternalAmpProfile, TimeInterval) in
                    let grace = self.connectionVerifyGraceForTesting
                        ?? (self.pollIntervalForTesting.map { min(0.35, max(0.08, $0 * 1.4)) } ?? 0.35)
                    return (self._profile, max(0.04, grace))
                }
                self.sendRawCommandOnQueue(prof.buildQueryStatusCommand(includePower: true), profile: prof, on: conn)

                let vTimer = DispatchSource.makeTimerSource(queue: self.queue)
                vTimer.schedule(deadline: .now() + verifyGraceSec, leeway: .milliseconds(30))
                vTimer.setEventHandler { [weak self, weak conn] in
                    guard let self, let conn, self.connection === conn else { return }
                    self.connectionVerifyTimer = nil
                    self.markConnectionVerifiedOnQueue(
                        for: conn,
                        host: trimmedHost,
                        port: port,
                        resetBackoffImmediately: false
                    )
                }
                self.connectionVerifyTimer = vTimer
                vTimer.resume()

            case .failed(let error):
                self.connectTimeoutTimer?.cancel()
                self.connectTimeoutTimer = nil
                self.connectionVerifyTimer?.cancel()
                self.connectionVerifyTimer = nil
                NSLog("[ExternalAmpTCP] Connection failed (%@:%u): %@", trimmedHost, port, error.localizedDescription)
                self.lock.withLock {
                    self._isConnected = false
                    self._lastError = error.localizedDescription
                }
                self.scheduleReconnectOnQueue(reason: "failed")

            case .waiting(let error):
                // Network.framework puts ECONNREFUSED / EHOSTUNREACH into `.waiting` and never retries on a stable LAN NWPath!
                // Tear down the waiting socket and drive active exponential-backoff retries ourselves.
                self.connectTimeoutTimer?.cancel()
                self.connectTimeoutTimer = nil
                self.connectionVerifyTimer?.cancel()
                self.connectionVerifyTimer = nil
                NSLog("[ExternalAmpTCP] ⏳ Connection waiting (%@:%u): %@ — scheduling active retry", trimmedHost, port, error.localizedDescription)
                self.lock.withLock {
                    self._isConnected = false
                    self._lastError = error.localizedDescription
                }
                self.scheduleReconnectOnQueue(reason: "waiting")

            case .cancelled:
                self.connectTimeoutTimer?.cancel()
                self.connectTimeoutTimer = nil
                self.connectionVerifyTimer?.cancel()
                self.connectionVerifyTimer = nil
                self.stableReadyResetTimer?.cancel()
                self.stableReadyResetTimer = nil
                self.isCurrentConnectionVerified = false
                let wasConn = self.lock.withLock {
                    let prev = self._isConnected
                    self._isConnected = false
                    return prev
                }
                if wasConn {
                    self.notifyStateChanged()
                }

            default:
                break
            }
        }

        conn.start(queue: queue)
    }

    private func markConnectionVerifiedOnQueue(
        for conn: NWConnection,
        host: String,
        port: UInt16,
        resetBackoffImmediately: Bool
    ) {
        guard self.connection === conn, !self.isCurrentConnectionVerified else { return }
        self.isCurrentConnectionVerified = true
        self.connectionVerifyTimer?.cancel()
        self.connectionVerifyTimer = nil

        let (prof, pendingPower, pendingVol, pendingMute, prevAttempts) = self.lock.withLock {
            () -> (ExternalAmpProfile, Bool?, Double?, Bool?, Int) in
            let attempts = self._reconnectAttemptCount
            self._isConnected = true
            self._isReconnecting = false
            self._nextReconnectAt = nil
            self._lastError = nil
            if resetBackoffImmediately {
                self._reconnectAttemptCount = 0
            }
            let p = self.pendingPowerCommand
            let v = self.pendingVolumeCommand
            let m = self.pendingMuteCommand
            self.pendingPowerCommand = nil
            self.pendingVolumeCommand = nil
            self.pendingMuteCommand = nil
            if p != nil {
                self.lastPowerCommandTime = Date()
            }
            if v != nil {
                self.lastUserCommandTime = Date()
            }
            return (self._profile, p, v, m, attempts)
        }

        if prevAttempts > 0 {
            NSLog("[ExternalAmpTCP] ✅ Reconnected to %@ at %@:%u after %d retry attempt(s)", prof.displayName, host, port, prevAttempts)
        } else {
            NSLog("[ExternalAmpTCP] Connected to %@ at %@:%u", prof.displayName, host, port)
        }

        self.startPollTimerOnQueue()
        if !resetBackoffImmediately {
            self.armStableReadyBackoffResetOnQueue(for: conn)
        }

        var flushedAnyPending = false
        if let pendingPower {
            flushedAnyPending = true
            let pwrCmd = prof.buildPowerCommand(on: pendingPower)
            self.sendRawCommandOnQueue(pwrCmd, profile: prof, on: conn)
        }
        if let pendingVol {
            flushedAnyPending = true
            let volCmd = prof.buildSetVolumeCommand(Int(pendingVol.rounded()))
            self.sendRawCommandOnQueue(volCmd, profile: prof, on: conn)
        }
        if let pendingMute {
            flushedAnyPending = true
            let muteCmd = prof.buildMuteCommand(muted: pendingMute)
            self.sendRawCommandOnQueue(muteCmd, profile: prof, on: conn)
        }
        if flushedAnyPending {
            self.sendRawCommandOnQueue(prof.buildQueryStatusCommand(includePower: true), profile: prof, on: conn)
        }
        self.notifyStateChanged()
    }

    private func armStableReadyBackoffResetOnQueue(for conn: NWConnection) {
        stableReadyResetTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2.5, leeway: .milliseconds(150))
        timer.setEventHandler { [weak self, weak conn] in
            guard let self, let conn, self.connection === conn else { return }
            self.stableReadyResetTimer = nil
            if self.lock.withLock({ self._isConnected }) {
                self.lock.withLock {
                    self._reconnectAttemptCount = 0
                    self._isReconnecting = false
                    self._nextReconnectAt = nil
                }
            }
        }
        stableReadyResetTimer = timer
        timer.resume()
    }

    internal func startReceiveLoopOnQueue(for conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 2048) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            guard self.connection === conn else { return }

            if let data, !data.isEmpty {
                self.lastInboundWireActivityAt = Date()
                if !self.isCurrentConnectionVerified {
                    let (h, p) = self.lock.withLock { (self._host.trimmingCharacters(in: .whitespacesAndNewlines), self._port) }
                    self.markConnectionVerifiedOnQueue(for: conn, host: h, port: p, resetBackoffImmediately: true)
                }
                let prof = self.lock.withLock { () -> ExternalAmpProfile in
                    self._reconnectAttemptCount = 0
                    self._isReconnecting = false
                    self._nextReconnectAt = nil
                    self._lastError = nil
                    return self._profile
                }
                if let chunk = prof.decodeWireChunk(data) {
                    self.handleIncomingChunkOnQueue(chunk)
                }
            }

            if let error {
                self.connectionVerifyTimer?.cancel()
                self.connectionVerifyTimer = nil
                let wasVerified = self.isCurrentConnectionVerified
                self.isCurrentConnectionVerified = false
                NSLog("[ExternalAmpTCP] Receive error%@: %@", wasVerified ? "" : " (during handshake verify)", error.localizedDescription)
                self.lock.withLock {
                    self._isConnected = false
                    self._lastError = error.localizedDescription
                }
                self.scheduleReconnectOnQueue(reason: wasVerified ? "receive-error" : "handshake-rst")
                return
            }

            if isComplete {
                self.connectionVerifyTimer?.cancel()
                self.connectionVerifyTimer = nil
                let wasVerified = self.isCurrentConnectionVerified
                self.isCurrentConnectionVerified = false
                NSLog("[ExternalAmpTCP] Remote peer closed TCP connection%@.", wasVerified ? "" : " during handshake verify")
                self.lock.withLock {
                    self._isConnected = false
                    if !wasVerified && self._lastError == nil {
                        self._lastError = AMRLocalization.tr(
                            "Amplifier closed TCP connection immediately (port busy)",
                            "Усилитель сразу закрыл TCP-соединение (порт занят)"
                        )
                    }
                }
                self.scheduleReconnectOnQueue(reason: wasVerified ? "peer-eof" : "handshake-eof")
                return
            }

            self.startReceiveLoopOnQueue(for: conn)
        }
    }

    /// Processes incoming stream chunks, splitting on protocol-specific frame delimiters.
    /// Exposed internally for unit testing.
    internal func processIncomingChunkForTesting(_ chunk: String) {
        queue.sync {
            handleIncomingChunkOnQueue(chunk)
        }
    }

    internal func handleIncomingChunkOnQueue(_ chunk: String) {
        receiveBuffer.append(chunk)

        let prof = lock.withLock { _profile }
        var stateUpdated = false
        let delimiters = prof.tokenDelimiters

        while let idx = receiveBuffer.firstIndex(where: { delimiters.contains($0) }) {
            let token = String(receiveBuffer[..<idx])
            let afterIdx = receiveBuffer.index(after: idx)
            receiveBuffer.removeSubrange(..<afterIdx)

            let parsed = prof.parseStatusToken(token)
            if parsed.volume != nil || parsed.muted != nil || parsed.poweredOn != nil {
                let isDucked = AudioDuckingController.shared.isDucked
                let postAdj = MasteringRestorationService.shared.postFilterNormalizationAdjustment()
                var deferredAutoNormTarget: (vol: Int, profile: ExternalAmpProfile)?
                var deferredVerifyQueryProfile: ExternalAmpProfile?
                let changed = lock.withLock { () -> Bool in
                    let now = Date()
                    let sinceUserCmd = now.timeIntervalSince(self.lastUserCommandTime)
                    let sincePowerCmd = now.timeIntervalSince(self.lastPowerCommandTime)
                    let sinceAutoCmd = now.timeIntervalSince(self.lastAutoNormCommandTime)
                    var modified = false
                    if let newPower = parsed.poweredOn {
                        if !self._isWarmingUp && (sincePowerCmd > 0.65 || newPower == self._isPoweredOn) {
                            if self._isPoweredOn != newPower {
                                self._isPoweredOn = newPower
                                if !newPower {
                                    self._idleSince = nil
                                }
                                modified = true
                            }
                        } else if self._isWarmingUp && newPower {
                            // Keep _isWarmingUp active until physical relay delay finishes, while noting amp acknowledged ON
                            modified = false
                        }
                    }
                    if let newVol = parsed.volume {
                        let effectiveMax = max(1, min(100, min(self._maxVolumeCap, self._profile.nativeMaxVolume)))
                        let isExpectedAutoTarget = (self.lastAutoNormTargetVolume != nil && sinceAutoCmd < 2.5 && newVol == self.lastAutoNormTargetVolume)
                        let isUncommandedUpwardSpike = !isExpectedAutoTarget && sinceUserCmd > 0.45 && (
                            (self.hasSyncedVolumeWithAmp && (newVol - self._currentVolume) >= 25) ||
                            (!self.hasSyncedVolumeWithAmp && newVol >= max(75, effectiveMax - 4) && self._baseListeningVolume > 0 && (newVol - self._baseListeningVolume) >= 40)
                        )
                        var shouldProcessVolume = true
                        if isUncommandedUpwardSpike {
                            if let pending = self.pendingUncommandedSpike,
                               abs(pending.volume - newVol) <= 2,
                               now.timeIntervalSince(pending.timestamp) < 10.0 {
                                self.pendingUncommandedSpike = nil
                            } else {
                                self.pendingUncommandedSpike = (volume: newVol, timestamp: now)
                                deferredVerifyQueryProfile = self._profile
                                NSLog(
                                    "[ExternalAmpTCP] 🛡 Spike guard: holding uncommanded volume jump (%d -> %d) pending confirmation",
                                    self.hasSyncedVolumeWithAmp ? self._currentVolume : self._baseListeningVolume,
                                    newVol
                                )
                                shouldProcessVolume = false
                            }
                        } else {
                            self.pendingUncommandedSpike = nil
                        }

                        if shouldProcessVolume {
                            if !self.hasSyncedVolumeWithAmp {
                                if newVol == 0 && self._baseListeningVolume > 0 {
                                    // Zero-jump guard on initial connect: amplifier in Standby / relay mute reports volume=00; preserve saved _baseListeningVolume
                                    NSLog("[ExternalAmpTCP] Zero-jump guard: ignoring initial volume=0 report while saved base=%d", self._baseListeningVolume)
                                } else {
                                    self.hasSyncedVolumeWithAmp = true
                                    self._currentVolume = min(effectiveMax, newVol)
                                    if self._isSoundCheckEnabled && self.lastPersistedAmpVolume > 0 && newVol == self.lastPersistedAmpVolume {
                                        self.appliedVolumeOffset = newVol - self._baseListeningVolume
                                    } else {
                                        let offsetToSubtract = self._isSoundCheckEnabled ? self.appliedVolumeOffset : 0
                                        self._baseListeningVolume = max(0, min(effectiveMax, newVol - offsetToSubtract))
                                        AppStorageProvider.shared.set(self._baseListeningVolume, forKey: self.kBaseVolumeKey)
                                    }
                                    if self._isSoundCheckEnabled {
                                        self._currentTrackVolumeOffset = Self.computeVolumeOffset(
                                            forGainDb: self._currentTrackGainDb,
                                            baseVolume: self._baseListeningVolume,
                                            smartLowVolume: self._isLowVolumeSmartNormEnabled,
                                            compressionCompensation: self._isCompressionCompensationEnabled,
                                            crestFactorDb: self._currentTrackCrestDb,
                                            digitalSoundCheckAlreadyActive: self._isDigitalSoundCheckAlreadyActive,
                                            postFilterRestoredPeakDb: postAdj.restoredPeakDb,
                                            postFilterDigitalPadDb: postAdj.digitalPadDb
                                        )
                                    }
                                    if self._isSoundCheckEnabled && !self._currentTrackKey.isEmpty && !self._isMuted && (self._baseListeningVolume > 0 || self._currentVolume > 0) && self.appliedVolumeOffset != self._currentTrackVolumeOffset {
                                        let minAutoVol = self._baseListeningVolume > 0 ? 1 : 0
                                        let targetVol = max(minAutoVol, min(effectiveMax, self._baseListeningVolume + self._currentTrackVolumeOffset))
                                        self.appliedVolumeOffset = self._currentTrackVolumeOffset
                                        if targetVol != self._currentVolume {
                                            self.lastAutoNormPreviousVolume = self._currentVolume
                                            self.lastAutoNormTargetVolume = targetVol
                                            self._currentVolume = targetVol
                                            self.lastAutoNormCommandTime = now
                                            self.lastPersistedAmpVolume = targetVol
                                            AppStorageProvider.shared.set(targetVol, forKey: self.kLastSentAmpVolumeKey)
                                            deferredAutoNormTarget = (targetVol, self._profile)
                                            NSLog("[ExternalAmpTCP] Initial sync SoundCheck '%@': gain=%+.2f dB, offset=%+d, base=%d -> ampVol=%d",
                                                  self._currentTrackKey, self._currentTrackGainDb ?? 0.0, self._currentTrackVolumeOffset, self._baseListeningVolume, targetVol)
                                        }
                                    }
                                    modified = true
                                }
                            } else if let target = self.lastAutoNormTargetVolume, sinceAutoCmd < 2.5, newVol == target {
                                self.lastAutoNormTargetVolume = nil
                                self.lastAutoNormPreviousVolume = nil
                                self.lastUserCommandTime = .distantPast
                                if self._currentVolume != newVol {
                                    self._currentVolume = newVol
                                    modified = true
                                }
                            } else if self.lastAutoNormTargetVolume != nil, let prev = self.lastAutoNormPreviousVolume, sinceAutoCmd < 0.85, newVol == prev {
                                // Ignore stale in-flight poll echo of the previous track's volume
                            } else if newVol == 0 && self._currentVolume >= 6 {
                                NSLog("[ExternalAmpTCP] Zero-jump guard: ignoring sudden uncommanded drop from %d to 0", self._currentVolume)
                            } else if sinceUserCmd > 0.45 && self._currentVolume != newVol && !isDucked {
                                self._currentVolume = min(effectiveMax, newVol)
                                self.lastAutoNormTargetVolume = nil
                                self.lastAutoNormPreviousVolume = nil
                                let resolved = self.resolveBaseAndOffsetForManualVolume(self._currentVolume, effectiveMax: effectiveMax)
                                self._baseListeningVolume = resolved.base
                                if self._isSoundCheckEnabled {
                                    self._currentTrackVolumeOffset = resolved.offset
                                    self.appliedVolumeOffset = resolved.offset
                                } else {
                                    self.appliedVolumeOffset = 0
                                }
                                self.lastPersistedAmpVolume = self._currentVolume
                                AppStorageProvider.shared.set(self._baseListeningVolume, forKey: self.kBaseVolumeKey)
                                AppStorageProvider.shared.set(self._currentVolume, forKey: self.kLastSentAmpVolumeKey)
                                NSLog("[ExternalAmpTCP] Physical knob/remote volume=%d (offset=%+d) -> new base=%d",
                                      self._currentVolume, resolved.offset, self._baseListeningVolume)
                                modified = true
                            }
                        }
                    }
                    if let newMute = parsed.muted {
                        if sinceUserCmd > 0.35 || newMute == self._isMuted {
                            if self._isMuted != newMute {
                                self._isMuted = newMute
                                modified = true
                            }
                        }
                    }
                    return modified
                }
                if let verifyProf = deferredVerifyQueryProfile {
                    sendQueryStatusIfConnected(profile: verifyProf)
                }
                if let v = deferredAutoNormTarget {
                    sendVolumeCommand(v.vol, profile: v.profile)
                }
                if changed {
                    stateUpdated = true
                }
            }
        }

        if receiveBuffer.count > 4096 {
            receiveBuffer.removeAll(keepingCapacity: false)
        }

        if stateUpdated {
            notifyStateChanged()
        }
    }

    internal func startPollTimerOnQueue() {
        pollTimer?.cancel()
        pollCycleCounter = 0
        // Supported TCP amplifiers (especially Rotel on port 9590) push real-time status frames asynchronously on knob/IR
        // events. Keep background reconciliation gentle (30s default) so embedded RS232-to-Ethernet UART bridges never throttle,
        // and only trigger a liveness watchdog reset after multiple unanswered polls (120s default).
        let interval = max(0.05, lock.withLock { pollIntervalForTesting } ?? 30.0)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(400))
        timer.setEventHandler { [weak self] in
            guard let self, let conn = self.connection else { return }
            self.pollCycleCounter &+= 1
            let tick = self.pollCycleCounter
            let (connected, prof, watchdogSec, includePower, isStandby, hasTestWatchdog) = self.lock.withLock {
                let standby = (self._isPoweredOn == false)
                let needPwr = (self._isPoweredOn == nil) || standby || (tick % 2 == 0)
                return (
                    self._isConnected,
                    self._profile,
                    self.pollWatchdogTimeoutForTesting ?? 120.0,
                    needPwr,
                    standby,
                    self.pollWatchdogTimeoutForTesting != nil
                )
            }
            guard connected else { return }

            // In Standby (`_isPoweredOn == false`), many amplifier Network-Standby MCUs power down their preamp query
            // responder while keeping the TCP socket alive via kernel TCP Keepalive (`25s + 3×10s`).
            // Poll power gently every 60s without tearing down healthy Standby sockets every 2 minutes.
            if isStandby && !hasTestWatchdog {
                if tick % 2 == 0 {
                    let pwrQuery: String = (prof == .rotel) ? "power?" : prof.buildQueryStatusCommand(includePower: true)
                    self.sendRawCommandOnQueue(pwrQuery, profile: prof, on: conn)
                }
                return
            }

            let silenceSec = Date().timeIntervalSince(self.lastInboundWireActivityAt)
            if silenceSec >= watchdogSec {
                NSLog(
                    "[ExternalAmpTCP] ⚠️ Poll liveness watchdog timeout (%.1fs without response from %@) — reconnecting...",
                    silenceSec,
                    prof.displayName
                )
                self.lock.withLock {
                    self._isConnected = false
                    self._lastError = AMRLocalization.tr(
                        "No response from amplifier (reconnecting...)",
                        "Нет ответа от усилителя (переподключение...)"
                    )
                }
                self.notifyStateChanged()
                self.scheduleReconnectOnQueue(reason: "poll-watchdog")
                return
            }

            if silenceSec >= interval * 0.85,
               tick % 2 == 0,
               let legacyCmd = prof.legacyFallbackQueryStatusCommand {
                self.sendRawCommandOnQueue(legacyCmd, profile: prof, on: conn)
            } else {
                self.sendRawCommandOnQueue(prof.buildQueryStatusCommand(includePower: includePower), profile: prof, on: conn)
            }
        }
        pollTimer = timer
        timer.resume()
    }

    internal static func computeReconnectDelaySeconds(
        forAttempt attempt: Int,
        customSchedule: [TimeInterval]? = nil,
        addJitter: Bool = true
    ) -> TimeInterval {
        let schedule = (customSchedule?.isEmpty == false)
            ? customSchedule!
            : ExternalAmpTCPController.defaultReconnectBackoffScheduleSec
        let idx = max(0, min(max(1, attempt) - 1, schedule.count - 1))
        let base = max(0.04, schedule[idx])
        guard addJitter else { return base }
        let jitterFactor = Double.random(in: 0.90...1.10)
        return max(0.10, base * jitterFactor)
    }

    internal func scheduleReconnectOnQueue(
        reason: String = "disconnect",
        immediateOverrideDelay: TimeInterval? = nil
    ) {
        pollTimer?.cancel()
        pollTimer = nil
        connectTimeoutTimer?.cancel()
        connectTimeoutTimer = nil
        connectionVerifyTimer?.cancel()
        connectionVerifyTimer = nil
        stableReadyResetTimer?.cancel()
        stableReadyResetTimer = nil
        isCurrentConnectionVerified = false
        if let conn = connection {
            conn.stateUpdateHandler = nil
            conn.viabilityUpdateHandler = nil
            conn.betterPathUpdateHandler = nil
            conn.cancel()
            connection = nil
        }

        reconnectTimer?.cancel()
        reconnectTimer = nil

        let lockedTo100 = PlaybackStateStore.shared.isVolumeLockedTo100
        let plan: (shouldRetry: Bool, attempt: Int, delaySec: TimeInterval, prof: ExternalAmpProfile, host: String, port: UInt16) = lock.withLock {
            _cachedVolumeLockedTo100 = lockedTo100
            _lastDisconnectAt = Date()
            let trimmed = _host.trimmingCharacters(in: .whitespacesAndNewlines)
            let active = _isEnabled && lockedTo100 && !trimmed.isEmpty
            guard active else {
                _isReconnecting = false
                _reconnectAttemptCount = 0
                _nextReconnectAt = nil
                return (false, 0, 0, _profile, trimmed, _port)
            }
            _reconnectAttemptCount += 1
            let attempt = _reconnectAttemptCount
            let delay: TimeInterval
            if let overrideDelay = immediateOverrideDelay {
                delay = max(0.04, overrideDelay)
            } else {
                delay = Self.computeReconnectDelaySeconds(
                    forAttempt: attempt,
                    customSchedule: customReconnectBackoffScheduleForTesting,
                    addJitter: customReconnectBackoffScheduleForTesting == nil
                )
            }
            _isReconnecting = true
            _nextReconnectAt = Date().addingTimeInterval(delay)
            return (true, attempt, delay, _profile, trimmed, _port)
        }

        notifyStateChanged()
        guard plan.shouldRetry else { return }

        NSLog(
            "[ExternalAmpTCP] 🔄 Reconnect retry #%d to %@ (%@:%u) scheduled in %.2fs [reason=%@]",
            plan.attempt,
            plan.prof.displayName,
            plan.host,
            plan.port,
            plan.delaySec,
            reason
        )

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + plan.delaySec, leeway: .milliseconds(60))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.reconnectTimer = nil
            let locked = PlaybackStateStore.shared.isVolumeLockedTo100
            let (shouldConnect, host, port) = self.lock.withLock { () -> (Bool, String, UInt16) in
                self._cachedVolumeLockedTo100 = locked
                self._nextReconnectAt = nil
                let active = self._isEnabled &&
                    locked &&
                    !self._host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if !active {
                    self._isReconnecting = false
                    self._reconnectAttemptCount = 0
                }
                return (active, self._host, self._port)
            }
            if shouldConnect {
                self.connectOnQueue(host: host, port: port)
            }
        }
        reconnectTimer = timer
        timer.resume()
    }

    /// Accelerates reconnection immediately when the user explicitly sends a Power/Volume/Mute command or starts playback
    /// while the socket is waiting in backoff or stalled mid-handshake, without resetting backoff progression on repeated failures.
    internal func triggerImmediateReconnectIfDisconnectedOnQueue(
        host: String,
        port: UInt16,
        reason: String
    ) {
        let now = Date()
        guard now.timeIntervalSince(lastFastReconnectTriggeredAt) >= 1.5 else {
            return
        }
        let isWaitingInBackoff = (reconnectTimer != nil)
        let isStalledAttempt = (connection != nil) && (now.timeIntervalSince(connectStartedAt) >= 1.5)
        guard connection == nil || isWaitingInBackoff || isStalledAttempt else {
            return
        }
        lastFastReconnectTriggeredAt = now
        lock.withLock {
            _nextReconnectAt = nil
            _isReconnecting = true
        }
        NSLog("[ExternalAmpTCP] ⚡ Fast reconnect triggered on %@ (%@:%u)", reason, host, port)
        connectOnQueue(host: host, port: port)
    }

    // MARK: - Command Dispatch with Independent Pending Power, Volume & Mute Slots

    internal func sendPowerCommand(_ targetPower: Bool, profile: ExternalAmpProfile) {
        let cmd = profile.buildPowerCommand(on: targetPower)
        queue.async { [weak self] in
            guard let self else { return }
            if targetPower {
                self.lastInboundWireActivityAt = Date()
            }
            if let conn = self.connection, self.lock.withLock({ self._isConnected }) {
                self.sendRawCommandOnQueue(cmd, profile: profile, on: conn)
            } else {
                let lockedTo100 = PlaybackStateStore.shared.isVolumeLockedTo100
                let (shouldConnect, host, port) = self.lock.withLock { () -> (Bool, String, UInt16) in
                    self._cachedVolumeLockedTo100 = lockedTo100
                    self.pendingPowerCommand = targetPower
                    let active = self._isEnabled &&
                        lockedTo100 &&
                        !self._host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    return (active, self._host, self._port)
                }
                if shouldConnect {
                    self.triggerImmediateReconnectIfDisconnectedOnQueue(host: host, port: port, reason: "power-command")
                }
            }
        }
    }

    internal func sendVolumeCommand(_ targetVolume: Int, profile: ExternalAmpProfile, fastReconnect: Bool = true) {
        let cmd = profile.buildSetVolumeCommand(targetVolume)
        queue.async { [weak self] in
            guard let self else { return }
            if let conn = self.connection, self.lock.withLock({ self._isConnected }) {
                self.sendRawCommandOnQueue(cmd, profile: profile, on: conn)
            } else {
                let lockedTo100 = PlaybackStateStore.shared.isVolumeLockedTo100
                let (shouldConnect, host, port) = self.lock.withLock { () -> (Bool, String, UInt16) in
                    self._cachedVolumeLockedTo100 = lockedTo100
                    self.pendingVolumeCommand = Double(targetVolume)
                    let active = self._isEnabled &&
                        lockedTo100 &&
                        !self._host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    return (active, self._host, self._port)
                }
                if shouldConnect && fastReconnect {
                    self.triggerImmediateReconnectIfDisconnectedOnQueue(host: host, port: port, reason: "volume-command")
                }
            }
        }
    }

    internal func sendMuteCommand(_ targetMuted: Bool, profile: ExternalAmpProfile) {
        let cmd = profile.buildMuteCommand(muted: targetMuted)
        queue.async { [weak self] in
            guard let self else { return }
            if let conn = self.connection, self.lock.withLock({ self._isConnected }) {
                self.sendRawCommandOnQueue(cmd, profile: profile, on: conn)
            } else {
                let lockedTo100 = PlaybackStateStore.shared.isVolumeLockedTo100
                let (shouldConnect, host, port) = self.lock.withLock { () -> (Bool, String, UInt16) in
                    self._cachedVolumeLockedTo100 = lockedTo100
                    self.pendingMuteCommand = targetMuted
                    let active = self._isEnabled &&
                        lockedTo100 &&
                        !self._host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    return (active, self._host, self._port)
                }
                if shouldConnect {
                    self.triggerImmediateReconnectIfDisconnectedOnQueue(host: host, port: port, reason: "mute-command")
                }
            }
        }
    }

    internal func sendQueryStatusIfConnected(profile: ExternalAmpProfile) {
        let cmd = profile.buildQueryStatusCommand(includePower: true)
        queue.async { [weak self] in
            guard let self, let conn = self.connection, self.lock.withLock({ self._isConnected }) else { return }
            self.sendRawCommandOnQueue(cmd, profile: profile, on: conn)
        }
    }

    internal func sendRawCommandOnQueue(_ command: String, profile: ExternalAmpProfile? = nil, on conn: NWConnection) {
        let resolvedProf = profile ?? lock.withLock { _profile }
        guard let data = resolvedProf.encodeWireData(command) else { return }
        conn.send(content: data, completion: .contentProcessed { [weak self, weak conn] error in
            if let error {
                NSLog("[ExternalAmpTCP] Send error: %@", error.localizedDescription)
                self?.queue.async { [weak self, weak conn] in
                    guard let self, let conn, self.connection === conn else { return }
                    self.lock.withLock {
                        self._isConnected = false
                        self._lastError = error.localizedDescription
                    }
                    self.notifyStateChanged()
                    self.scheduleReconnectOnQueue(reason: "send-error")
                }
            }
        })
    }
}
