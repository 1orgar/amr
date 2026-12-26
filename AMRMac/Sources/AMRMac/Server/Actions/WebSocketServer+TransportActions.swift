//
//  WebSocketServer+TransportActions.swift
//  AMRMac
//
//  Transport controls, volume/ducking/amp-mute, DAC guard, digital booklet,
//  search_and_play, player status, and Up Next queue actions.
//

import Foundation
import Network

extension WebSocketServer {
    internal func handleTransportOrQueueAction(
        action: String,
        actionLower: String,
        id: String?,
        params: [String: Any],
        clientId: UUID,
        connection: NWConnection
    ) async -> Bool {
        let bridge = MusicBridge.shared

        switch actionLower {
        case "play", "start":
            guard await ExternalAmpTCPController.shared.ensurePoweredOnBeforePlayback() else {
                sendSuccess(action: action, data: ["status": "cancelled"], id: id, to: connection)
                broadcastStatus(includeQueue: false)
                return true
            }
            let ok = bridge.play()
            var status = PlayerStatusEngine.shared.getPlayerStatus()
            status.playerState = "playing"
            if DLNADiscoveryManager.shared.hasActiveRenderer {
                DLNADiscoveryManager.shared.play()
            }
            broadcastStatus(status: status, includeQueue: false)
            sendSuccess(action: action, data: ["status": ok ? "ok" : "error"], id: id, to: connection)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.broadcastStatus(includeQueue: false)
            }
            return true

        case "pause":
            let ok = bridge.pause()
            var status = PlayerStatusEngine.shared.getPlayerStatus()
            status.playerState = "paused"
            if DLNADiscoveryManager.shared.hasActiveRenderer {
                DLNADiscoveryManager.shared.pause()
            }
            broadcastStatus(status: status, includeQueue: false)
            sendSuccess(action: action, data: ["status": ok ? "ok" : "error"], id: id, to: connection)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.broadcastStatus(includeQueue: false)
            }
            return true

        case "stop":
            let ok = bridge.stop()
            var status = PlayerStatusEngine.shared.getPlayerStatus()
            status.playerState = "stopped"
            if DLNADiscoveryManager.shared.hasActiveRenderer {
                DLNADiscoveryManager.shared.stopPlayback()
            }
            broadcastStatus(status: status, includeQueue: false)
            sendSuccess(action: action, data: ["status": ok ? "ok" : "error"], id: id, to: connection)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.broadcastStatus(includeQueue: false)
            }
            return true

        case "play_pause", "toggle_play_pause":
            if ExternalAmpTCPController.shared.isWarmingUp {
                let ok = bridge.pause()
                let status = PlayerStatusEngine.shared.getPlayerStatus()
                broadcastStatus(status: status, includeQueue: false)
                sendSuccess(action: action, data: ["status": ok ? "ok" : "error"], id: id, to: connection)
                return true
            }
            let curStatus = PlayerStatusEngine.shared.getPlayerStatus()
            if !curStatus.isPlaying {
                guard await ExternalAmpTCPController.shared.ensurePoweredOnBeforePlayback() else {
                    sendSuccess(action: action, data: ["status": "cancelled"], id: id, to: connection)
                    broadcastStatus(includeQueue: false)
                    return true
                }
            }
            let ok = curStatus.isPlaying ? bridge.pause() : bridge.play()
            let status = PlayerStatusEngine.shared.getPlayerStatus()
            if DLNADiscoveryManager.shared.hasActiveRenderer {
                if status.isPlaying {
                    DLNADiscoveryManager.shared.play()
                } else {
                    DLNADiscoveryManager.shared.pause()
                }
            }
            broadcastStatus(status: status, includeQueue: false)
            sendSuccess(action: action, data: ["status": ok ? "ok" : "error"], id: id, to: connection)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.broadcastStatus(includeQueue: false)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.broadcastStatus(includeQueue: false)
            }
            return true

        case "next", "next_track":
            let ok = bridge.nextTrack()
            sendSuccess(action: action, data: ["status": ok ? "ok" : "error"], id: id, to: connection)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.8) { [weak self] in
                let isRadio = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isRadioPlayback }
                self?.broadcastStatus(includeQueue: !isRadio)
            }
            return true

        case "previous", "prev", "previous_track":
            let ok = bridge.previousTrack()
            sendSuccess(action: action, data: ["status": ok ? "ok" : "error"], id: id, to: connection)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.8) { [weak self] in
                let isRadio = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isRadioPlayback }
                self?.broadcastStatus(includeQueue: !isRadio)
            }
            return true

        case "seek":
            let pos = (params["position"] as? Double) ?? (params["pos"] as? Double) ?? 0
            let ok = bridge.seek(to: pos)
            sendSuccess(action: action, data: ["status": ok ? "ok" : "error", "position": pos], id: id, to: connection)
            broadcastStatus(includeQueue: false)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.broadcastStatus(includeQueue: false)
            }
            return true

        case "set_volume", "volume":
            var parsedVol: Int?
            if let num = params["volume"] as? NSNumber {
                parsedVol = num.intValue
            } else if let num = params["vol"] as? NSNumber {
                parsedVol = num.intValue
            } else if let d = params["volume"] as? Double, d.isFinite {
                parsedVol = Int(d)
            } else if let d = params["vol"] as? Double, d.isFinite {
                parsedVol = Int(d)
            } else if let s = params["volume"] as? String, let parsed = Int(s) {
                parsedVol = parsed
            }
            guard var volInt = parsedVol else {
                sendError(action: action, error: "Invalid volume value", id: id, to: connection)
                return true
            }
            let maxAllowed = ExternalAmpTCPController.shared.isActive ? ExternalAmpTCPController.shared.maxVolumeCap : 100
            volInt = max(0, min(maxAllowed, volInt))
            let ok = bridge.setVolume(volInt)
            sendSuccess(action: action, data: ["status": ok ? "ok" : "error", "volume": volInt], id: id, to: connection)
            broadcastStatus(includeQueue: false)
            return true

        case "step_volume", "amp_step_volume":
            let rawDelta = (params["delta"] as? Int)
                ?? ((params["delta"] as? NSNumber)?.intValue)
                ?? (params["step"] as? Int)
                ?? ((params["step"] as? NSNumber)?.intValue)
                ?? 1
            let clampedDelta = max(-10, min(10, rawDelta))
            if ExternalAmpTCPController.shared.isActive {
                ExternalAmpTCPController.shared.stepVolume(by: clampedDelta)
                let newVol = ExternalAmpTCPController.shared.currentVolume
                sendSuccess(action: action, data: [
                    "status": "ok",
                    "volume": newVol,
                    "amp_volume": newVol
                ], id: id, to: connection)
                broadcastStatus(includeQueue: false)
                return true
            }
            let curStatus = bridge.getPlayerStatus()
            let nextVol = max(0, min(100, curStatus.volume + clampedDelta))
            let ok = bridge.setVolume(nextVol)
            sendSuccess(action: action, data: ["status": ok ? "ok" : "error", "volume": nextVol], id: id, to: connection)
            broadcastStatus(includeQueue: false)
            return true

        case "set_amp_power", "toggle_amp_power":
            guard ClientDeviceManager.shared.canConnectionModifyLibrary(connectionId: clientId) else {
                if let record = ClientDeviceManager.shared.getDeviceForConnection(connectionId: clientId) {
                    sendEvent(name: "device_auth_status", data: record.dictionary, to: connection)
                }
                sendError(
                    action: action,
                    error: AMRLocalization.tr(
                        "Amplifier control is disabled for this device in Mac settings",
                        "Управление усилителем отключено для этого устройства в настройках Mac"
                    ),
                    id: id,
                    to: connection
                )
                return true
            }
            let explicitPower = (params["power"] as? Bool)
                ?? (params["powered_on"] as? Bool)
                ?? (params["on"] as? Bool)
                ?? (params["enabled"] as? Bool)
            let ok = ExternalAmpTCPController.shared.setPower(explicitPower, reason: "remote-ui")
            let pwrState = ExternalAmpTCPController.shared.isPoweredOn ?? true
            sendSuccess(action: action, data: [
                "status": ok ? "ok" : "error",
                "amp_powered_on": pwrState,
                "amp_volume": ExternalAmpTCPController.shared.currentVolume,
                "amp_muted": ExternalAmpTCPController.shared.isMuted
            ], id: id, to: connection)
            broadcastStatus(includeQueue: false)
            return true

        case "toggle_amp_mute", "set_amp_mute":
            guard ClientDeviceManager.shared.canConnectionModifyLibrary(connectionId: clientId) else {
                if let record = ClientDeviceManager.shared.getDeviceForConnection(connectionId: clientId) {
                    sendEvent(name: "device_auth_status", data: record.dictionary, to: connection)
                }
                sendError(
                    action: action,
                    error: AMRLocalization.tr(
                        "Amplifier control is disabled for this device in Mac settings",
                        "Управление усилителем отключено для этого устройства в настройках Mac"
                    ),
                    id: id,
                    to: connection
                )
                return true
            }
            let explicitMute = (params["muted"] as? Bool) ?? (params["mute"] as? Bool)
            ExternalAmpTCPController.shared.setMuted(explicitMute)
            sendSuccess(action: action, data: [
                "status": "ok",
                "amp_muted": ExternalAmpTCPController.shared.isMuted,
                "amp_volume": ExternalAmpTCPController.shared.currentVolume
            ], id: id, to: connection)
            broadcastStatus(includeQueue: false)
            return true

        case "reconnect_amp", "amp_reconnect":
            guard ClientDeviceManager.shared.isConnectionAuthorized(connectionId: clientId) else {
                sendError(action: action, error: "Device pending authorization on Mac", id: id, to: connection)
                return true
            }
            ExternalAmpTCPController.shared.reconnectNow(reason: "remote-ui")
            sendSuccess(action: action, data: [
                "status": "ok",
                "amp_connected": ExternalAmpTCPController.shared.isConnected,
                "amp_reconnecting": ExternalAmpTCPController.shared.isReconnecting
            ], id: id, to: connection)
            broadcastStatus(includeQueue: false)
            return true

        case "duck", "activate_ducking":
            let reduction = (params["reduction"] as? Double) ?? ((params["reduction"] as? NSNumber)?.doubleValue) ?? (params["percent"] as? Double) ?? ((params["percent"] as? NSNumber)?.doubleValue) ?? 80.0
            let timeout = (params["timeout"] as? Double) ?? ((params["timeout"] as? NSNumber)?.doubleValue) ?? (params["duration"] as? Double) ?? ((params["duration"] as? NSNumber)?.doubleValue)
            let res = bridge.activateDucking(reductionPercent: reduction, timeout: timeout)
            sendSuccess(action: action, data: [
                "status": "ok",
                "is_ducked": true,
                "original_volume": res.originalVolume,
                "ducked_volume": res.duckedVolume,
                "volume": res.duckedVolume
            ], id: id, to: connection)
            broadcastStatus(includeQueue: false)
            return true

        case "unduck", "deactivate_ducking":
            let res = bridge.deactivateDucking()
            sendSuccess(action: action, data: [
                "status": "ok",
                "is_ducked": false,
                "restored_volume": res.restoredVolume,
                "volume": res.restoredVolume
            ], id: id, to: connection)
            broadcastStatus(includeQueue: false)
            return true

        case "set_ducking", "ducking":
            let enabled = (params["enabled"] as? Bool) ?? (params["active"] as? Bool) ?? true
            if enabled {
                let reduction = (params["reduction"] as? Double) ?? ((params["reduction"] as? NSNumber)?.doubleValue) ?? (params["percent"] as? Double) ?? ((params["percent"] as? NSNumber)?.doubleValue) ?? 80.0
                let timeout = (params["timeout"] as? Double) ?? ((params["timeout"] as? NSNumber)?.doubleValue) ?? (params["duration"] as? Double) ?? ((params["duration"] as? NSNumber)?.doubleValue)
                let res = bridge.activateDucking(reductionPercent: reduction, timeout: timeout)
                sendSuccess(action: action, data: [
                    "status": "ok",
                    "is_ducked": true,
                    "original_volume": res.originalVolume,
                    "ducked_volume": res.duckedVolume,
                    "volume": res.duckedVolume
                ], id: id, to: connection)
            } else {
                let res = bridge.deactivateDucking()
                sendSuccess(action: action, data: [
                    "status": "ok",
                    "is_ducked": false,
                    "restored_volume": res.restoredVolume,
                    "volume": res.restoredVolume
                ], id: id, to: connection)
            }
            broadcastStatus(includeQueue: false)
            return true

        case "set_shuffle", "shuffle":
            let enabled = (params["enabled"] as? Bool) ?? (params["shuffle"] as? Bool) ?? false
            let ok = bridge.setShuffle(enabled)
            sendSuccess(action: action, data: ["status": ok ? "ok" : "error", "shuffle": enabled], id: id, to: connection)
            return true

        case "set_repeat", "repeat":
            let mode = (params["mode"] as? String) ?? (params["repeat"] as? String) ?? "off"
            let reqSeq = (params["req_seq"] as? Int) ?? ((params["req_seq"] as? NSNumber)?.intValue)
            let ok = bridge.setRepeat(mode: mode)
            let appliedMode = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.repeatMode }
            var ackPayload: [String: Any] = ["status": ok ? "ok" : "error", "repeat": appliedMode]
            if let reqSeq {
                ackPayload["req_seq"] = reqSeq
            }
            sendSuccess(action: action, data: ackPayload, id: id, to: connection)
            return true

        case "favorite", "toggle_favorite":
            let ok: Bool
            if let explicitFav = (params["favorited"] as? Bool) ?? (params["enabled"] as? Bool) {
                ok = bridge.setFavorite(explicitFav)
            } else {
                ok = bridge.toggleFavorite()
            }
            let newFav = PlayerStatusEngine.shared.currentFavoritedState().isFavorited
            broadcastStatus(includeQueue: false)
            sendSuccess(action: action, data: ["status": ok ? "ok" : "error", "favorited": newFav], id: id, to: connection)
            return true

        case "set_lock_volume_100", "lock_volume_100":
            guard ClientDeviceManager.shared.canConnectionSelectDAC(connectionId: clientId) else {
                if let record = ClientDeviceManager.shared.getDeviceForConnection(connectionId: clientId) {
                    sendEvent(name: "device_auth_status", data: record.dictionary, to: connection)
                }
                sendError(
                    action: action,
                    error: AMRLocalization.tr(
                        "DAC and audio output configuration is disabled for this device in Mac settings",
                        "Выбор ЦАП и параметров аудиовыхода отключён для этого устройства в настройках Mac"
                    ),
                    id: id,
                    to: connection
                )
                return true
            }
            let enabled = (params["enabled"] as? Bool) ?? (params["lock"] as? Bool) ?? (params["lock_volume_100"] as? Bool) ?? true
            PlaybackStateStore.shared.isVolumeLockedTo100 = enabled
            if enabled {
                PlaybackTransportController.shared.checkAndEnforceVolumeLock()
            }
            broadcastStatus(includeQueue: false)
            sendSuccess(action: action, data: ["status": "ok", "lock_volume_100": enabled], id: id, to: connection)
            return true

        case "set_dac_muting_guard", "dac_muting_guard":
            guard ClientDeviceManager.shared.canConnectionSelectDAC(connectionId: clientId) else {
                if let record = ClientDeviceManager.shared.getDeviceForConnection(connectionId: clientId) {
                    sendEvent(name: "device_auth_status", data: record.dictionary, to: connection)
                }
                sendError(
                    action: action,
                    error: AMRLocalization.tr(
                        "DAC and audio output configuration is disabled for this device in Mac settings",
                        "Выбор ЦАП и параметров аудиовыхода отключён для этого устройства в настройках Mac"
                    ),
                    id: id,
                    to: connection
                )
                return true
            }
            if let enabled = (params["enabled"] as? Bool) ?? (params["dac_muting_guard_enabled"] as? Bool) {
                CoreAudioDeviceManager.shared.isMutingGuardEnabled = enabled
            }
            if let duration = (params["duration_ms"] as? Int) ?? (params["dac_muting_guard_ms"] as? Int) {
                CoreAudioDeviceManager.shared.mutingGuardDurationMs = duration
            }
            broadcastStatus(includeQueue: false)
            sendSuccess(action: action, data: [
                "status": "ok",
                "dac_muting_guard_enabled": CoreAudioDeviceManager.shared.isMutingGuardEnabled,
                "dac_muting_guard_ms": CoreAudioDeviceManager.shared.mutingGuardDurationMs
            ], id: id, to: connection)
            return true

        case "get_dac_muting_guard":
            sendSuccess(action: action, data: [
                "status": "ok",
                "dac_muting_guard_enabled": CoreAudioDeviceManager.shared.isMutingGuardEnabled,
                "dac_muting_guard_ms": CoreAudioDeviceManager.shared.mutingGuardDurationMs
            ], id: id, to: connection)
            return true

        case "set_stereo_master_enforcement", "stereo_master_enforcement":
            guard ClientDeviceManager.shared.canConnectionSelectDAC(connectionId: clientId) else {
                if let record = ClientDeviceManager.shared.getDeviceForConnection(connectionId: clientId) {
                    sendEvent(name: "device_auth_status", data: record.dictionary, to: connection)
                }
                sendError(
                    action: action,
                    error: AMRLocalization.tr(
                        "DAC and audio output configuration is disabled for this device in Mac settings",
                        "Выбор ЦАП и параметров аудиовыхода отключён для этого устройства в настройках Mac"
                    ),
                    id: id,
                    to: connection
                )
                return true
            }
            if let enabled = (params["enabled"] as? Bool) ?? (params["stereo_master_enforced"] as? Bool) {
                BitPerfectLogMonitor.shared.isStereoMasterEnforcementEnabled = enabled
            }
            PlaybackStateStore.shared.invalidateStatusCache()
            broadcastStatus(includeQueue: false)
            DispatchQueue.main.async {
                SettingsWindow.refreshIfVisible()
            }
            sendSuccess(action: action, data: [
                "status": "ok",
                "stereo_master_enforced": BitPerfectLogMonitor.shared.isStereoMasterEnforcementEnabled
            ], id: id, to: connection)
            return true

        case "get_stereo_master_enforcement":
            sendSuccess(action: action, data: [
                "status": "ok",
                "stereo_master_enforced": BitPerfectLogMonitor.shared.isStereoMasterEnforcementEnabled
            ], id: id, to: connection)
            return true

        case "get_digital_booklet", "get_booklet":
            let reqAlbum = params["album"] as? String
            let reqArtist = params["artist"] as? String
            let reqAlbumId = (params["album_id"] as? String) ?? (params["id"] as? String)
            let reqTrack = (params["track"] as? String) ?? (params["name"] as? String)
            let reqRefresh = (params["refresh"] as? Bool) ?? false
            let info = await DigitalBookletService.shared.resolveBooklet(
                album: reqAlbum,
                artist: reqArtist,
                albumId: reqAlbumId,
                trackName: reqTrack,
                forceRefresh: reqRefresh
            )
            sendSuccess(action: action, data: info, id: id, to: connection)
            return true

        case "search_and_play":
            guard await ExternalAmpTCPController.shared.ensurePoweredOnBeforePlayback() else {
                sendSuccess(action: action, data: ["status": "cancelled"], id: id, to: connection)
                broadcastStatus(includeQueue: false)
                return true
            }
            DLNADiscoveryManager.shared.noteManualTrackDiscontinuity()
            let query = (params["query"] as? String) ?? (params["q"] as? String) ?? ""
            let res = await bridge.searchAndPlayDetailed(query: query)
            var respData: [String: Any] = [
                "status": res.success ? "ok" : "error",
                "success": res.success
            ]
            if let st = res.station {
                respData["station"] = st
                respData["mode"] = "random_station"
            }
            if let q = res.query {
                respData["query"] = q
                respData["mode"] = "search"
                if let cnt = res.count {
                    respData["count"] = cnt
                }
            }
            sendSuccess(action: action, data: respData, id: id, to: connection)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.broadcastStatus(includeQueue: true)
            }
            return true

        case "get_status", "status", "player_status":
            let status = bridge.getPlayerStatus()
            sendSuccess(action: action, data: status, id: id, to: connection)
            return true

        case "set_stop_after_current", "toggle_stop_after_current", "stop_after_current":
            let explicitEnabled = (params["enabled"] as? Bool) ?? (params["stop_after_current"] as? Bool)
            let clientMutId = (params["client_mutation_id"] as? Int) ?? ((params["client_mutation_id"] as? NSNumber)?.intValue)
            let applied = bridge.setStopAfterCurrent(explicitEnabled)
            let rev = PlaybackStateStore.shared.withLock { Int(truncatingIfNeeded: PlaybackStateStore.shared.queueRevision) }
            broadcastStatus(includeQueue: true)
            var resp: [String: Any] = [
                "status": "ok",
                "stop_after_current": applied,
                "queue_revision": rev
            ]
            if let clientMutId {
                resp["client_mutation_id"] = clientMutId
            }
            sendSuccess(action: action, data: resp, id: id, to: connection)
            return true

        case "queue_add", "add_to_queue":
            let clientMutId = (params["client_mutation_id"] as? Int) ?? ((params["client_mutation_id"] as? NSNumber)?.intValue)
            var ok = false
            if let rawTracks = params["tracks"] as? [[String: Any]] {
                let trackInfos = rawTracks.map { parseTrackInfo($0) }
                ok = await bridge.enqueueTracks(trackInfos, playNext: false)
            } else if let rawTrack = params["track"] as? [String: Any] {
                let trackInfo = parseTrackInfo(rawTrack)
                ok = await bridge.enqueueTrack(trackInfo, playNext: false)
            }
            let rev = PlaybackStateStore.shared.withLock { Int(truncatingIfNeeded: PlaybackStateStore.shared.queueRevision) }
            broadcastStatus(includeQueue: true)
            var resp: [String: Any] = [
                "status": ok ? "ok" : "error",
                "queue_revision": rev
            ]
            if let clientMutId { resp["client_mutation_id"] = clientMutId }
            sendSuccess(action: action, data: resp, id: id, to: connection)
            return true

        case "queue_play_next":
            let clientMutId = (params["client_mutation_id"] as? Int) ?? ((params["client_mutation_id"] as? NSNumber)?.intValue)
            var ok = false
            if let rawTracks = params["tracks"] as? [[String: Any]] {
                let trackInfos = rawTracks.map { parseTrackInfo($0) }
                ok = await bridge.enqueueTracks(trackInfos, playNext: true)
            } else if let rawTrack = params["track"] as? [String: Any] {
                let trackInfo = parseTrackInfo(rawTrack)
                ok = await bridge.enqueueTrack(trackInfo, playNext: true)
            }
            let rev = PlaybackStateStore.shared.withLock { Int(truncatingIfNeeded: PlaybackStateStore.shared.queueRevision) }
            broadcastStatus(includeQueue: true)
            var resp: [String: Any] = [
                "status": ok ? "ok" : "error",
                "queue_revision": rev
            ]
            if let clientMutId { resp["client_mutation_id"] = clientMutId }
            sendSuccess(action: action, data: resp, id: id, to: connection)
            return true

        case "queue_move", "move_queue_track", "move_queue_item":
            let fromIdx = (params["from"] as? Int)
                ?? ((params["from"] as? NSNumber)?.intValue)
                ?? (params["from_index"] as? Int)
                ?? 0
            let toIdx = (params["to"] as? Int)
                ?? ((params["to"] as? NSNumber)?.intValue)
                ?? (params["to_index"] as? Int)
                ?? 0
            let clientMutId = (params["client_mutation_id"] as? Int) ?? ((params["client_mutation_id"] as? NSNumber)?.intValue)
            let ok = await bridge.moveQueueTrack(from: fromIdx, to: toIdx)
            let rev = PlaybackStateStore.shared.withLock { Int(truncatingIfNeeded: PlaybackStateStore.shared.queueRevision) }
            broadcastStatus(includeQueue: true)
            var resp: [String: Any] = [
                "status": ok ? "ok" : "error",
                "from": fromIdx,
                "to": toIdx,
                "queue_revision": rev
            ]
            if let clientMutId { resp["client_mutation_id"] = clientMutId }
            sendSuccess(action: action, data: resp, id: id, to: connection)
            return true

        case "queue_remove":
            let idx = (params["index"] as? Int) ?? ((params["index"] as? NSNumber)?.intValue) ?? 0
            let clientMutId = (params["client_mutation_id"] as? Int) ?? ((params["client_mutation_id"] as? NSNumber)?.intValue)
            let ok = await bridge.removeQueueTrack(at: idx)
            let rev = PlaybackStateStore.shared.withLock { Int(truncatingIfNeeded: PlaybackStateStore.shared.queueRevision) }
            broadcastStatus(includeQueue: true)
            var resp: [String: Any] = [
                "status": ok ? "ok" : "error",
                "queue_revision": rev
            ]
            if let clientMutId { resp["client_mutation_id"] = clientMutId }
            sendSuccess(action: action, data: resp, id: id, to: connection)
            return true

        case "queue_clear":
            let clientMutId = (params["client_mutation_id"] as? Int) ?? ((params["client_mutation_id"] as? NSNumber)?.intValue)
            let ok = await bridge.clearUpcomingQueue()
            let rev = PlaybackStateStore.shared.withLock { Int(truncatingIfNeeded: PlaybackStateStore.shared.queueRevision) }
            broadcastStatus(includeQueue: true)
            var resp: [String: Any] = [
                "status": ok ? "ok" : "error",
                "queue_revision": rev
            ]
            if let clientMutId { resp["client_mutation_id"] = clientMutId }
            sendSuccess(action: action, data: resp, id: id, to: connection)
            return true

        case "queue_play_index", "play_queue_index":
            guard await ExternalAmpTCPController.shared.ensurePoweredOnBeforePlayback() else {
                sendSuccess(action: action, data: ["status": "cancelled"], id: id, to: connection)
                broadcastStatus(includeQueue: false)
                return true
            }
            let idx = (params["index"] as? Int) ?? 0
            let ok = await bridge.playQueueIndex(idx)
            broadcastStatus(includeQueue: true)
            sendSuccess(action: action, data: ["status": ok ? "ok" : "error"], id: id, to: connection)
            return true

        case "get_queue", "queue":
            let q = await bridge.getPlaybackQueue()
            sendSuccess(action: action, data: q, id: id, to: connection)
            return true

        default:
            return false
        }
    }
}
