//
//  SettingsWindow+StateAndSnapshot.swift
//  AMRMac
//
//  Transactional Cancel/OK preference snapshot capture & restore, plus visibility-gated
//  refreshState() and performRefreshState() across all Settings tabs.
//

import AppKit
import CoreAudio

extension SettingsWindow {
    internal struct PreferencesSnapshot {
        let launchAtLoginEnabled: Bool
        let aiCuratorEnabled: Bool
        let tvLibraryConfig: TVLibraryConfiguration
        let bitPerfectEnabled: Bool
        let stereoMasterEnabled: Bool
        let lockVolume100: Bool
        let dacMutingGuardEnabled: Bool
        let dacMutingGuardDurationMs: Int
        let spectralAnalyzerEnabled: Bool
        let discoverDLNAEnabled: Bool
        let sdmLinkTransportEnabled: Bool
        let manualDLNAHosts: [String]
        let activeDLNARendererUID: String?
        let defaultCoreAudioDeviceID: AudioDeviceID?
        let defaultCoreAudioSampleRate: Double?
        let dspConfiguration: EngineConfiguration
        let roomCorrectionEnabled: Bool
        let roomActiveProfileID: String?
        let deClipMode: MasteringDeClipMode
        let deEsserMode: MasteringDeEsserMode
        let lateNightMode: LateNightDRCMode
        let extAmpEnabled: Bool
        let extAmpProfile: ExternalAmpProfile
        let extAmpHost: String
        let extAmpPort: UInt16
        let extAmpMaxCap: Int
        let extAmpSoundCheck: Bool
        let extAmpLowVolSmartNorm: Bool
        let extAmpCompressionComp: Bool
        let extAmpAutoWake: Bool
        let extAmpPowerOnDelaySec: Int
        let extAmpIdleStandbySec: Int
        let wledEnabled: Bool
        let wledIP: String
        let wledLedCount: Int
        let wledMode: String
        let wledIdleAutoOffSeconds: Int
        let cloudSyncEnabled: Bool
        let cloudSyncCustomFolderPath: String?
        let localDMREnabled: Bool
        let upnpFriendlyName: String
        let fileLoggingEnabled: Bool
        let fileLoggingMaxSizeMB: Int
        let fileLoggingMaxBackups: Int
        let signalPathCatalog: SignalPathTopologyCatalog
    }

    internal func capturePreferencesSnapshot() -> PreferencesSnapshot {
        let amp = ExternalAmpTCPController.shared
        let wled = WLEDDDPController.shared
        let dspSnap = AudioEngineController.shared.latestStagedOrCurrentConfigurationSnapshot()
        let defOut = CoreAudioDeviceManager.shared.getDefaultOutputDevice()
        let snapDeviceID: AudioDeviceID? = (dspSnap.mode != .bitPerfectPassthrough)
            ? (AudioEngineController.shared.activeHardwareOutputDeviceInfo?.id ?? defOut?.id)
            : defOut?.id
        // В режимах `HQ NOS PCM` / `HQ SDM DoP` физический ЦАП работает на несущей DSP (`176.4 .. 768 кГц`) —
        // никогда не сохраняем несущую DSP как ручную частоту системного вывода CoreAudio!
        let snapSampleRate: Double? = (dspSnap.mode == .bitPerfectPassthrough) ? defOut?.currentSampleRate : nil
        return PreferencesSnapshot(
            launchAtLoginEnabled: LaunchAtLoginManager.shared.isEnabled,
            aiCuratorEnabled: NativeMusicCuratorService.shared.isEnabled,
            tvLibraryConfig: TVLibraryConfigurationStore.shared.current,
            bitPerfectEnabled: BitPerfectLogMonitor.shared.isEnabled,
            stereoMasterEnabled: BitPerfectLogMonitor.shared.isStereoMasterEnforcementEnabled,
            lockVolume100: PlaybackStateStore.shared.isVolumeLockedTo100,
            dacMutingGuardEnabled: CoreAudioDeviceManager.shared.isMutingGuardEnabled,
            dacMutingGuardDurationMs: CoreAudioDeviceManager.shared.mutingGuardDurationMs,
            spectralAnalyzerEnabled: SpectralIntegrityAnalyzer.shared.isEnabled,
            discoverDLNAEnabled: DLNADiscoveryManager.shared.isEnabled,
            sdmLinkTransportEnabled: DLNADiscoveryManager.shared.isSDMLinkEnabled,
            manualDLNAHosts: DLNADiscoveryManager.shared.manualDLNAHosts,
            activeDLNARendererUID: DLNADiscoveryManager.shared.activeRendererUID,
            defaultCoreAudioDeviceID: snapDeviceID,
            defaultCoreAudioSampleRate: snapSampleRate,
            dspConfiguration: dspSnap,
            roomCorrectionEnabled: RoomAcousticService.shared.isCorrectionEnabled,
            roomActiveProfileID: RoomAcousticService.shared.activeProfile?.id,
            deClipMode: MasteringRestorationService.shared.deClipMode,
            deEsserMode: MasteringRestorationService.shared.deEsserMode,
            lateNightMode: LateNightDRCService.shared.mode,
            extAmpEnabled: amp.isEnabled,
            extAmpProfile: amp.profile,
            extAmpHost: amp.host,
            extAmpPort: amp.port,
            extAmpMaxCap: amp.maxVolumeCap,
            extAmpSoundCheck: amp.isSoundCheckEnabled,
            extAmpLowVolSmartNorm: amp.isLowVolumeSmartNormEnabled,
            extAmpCompressionComp: amp.isCompressionCompensationEnabled,
            extAmpAutoWake: amp.isAutoWakeOnPlayEnabled,
            extAmpPowerOnDelaySec: amp.powerOnDelaySeconds,
            extAmpIdleStandbySec: amp.idleStandbySeconds,
            wledEnabled: wled.isEnabled,
            wledIP: wled.ipAddress,
            wledLedCount: wled.ledCount,
            wledMode: wled.mode,
            wledIdleAutoOffSeconds: wled.idleAutoOffSeconds,
            cloudSyncEnabled: CloudSettingsSyncService.shared.isEnabled,
            cloudSyncCustomFolderPath: CloudSettingsSyncService.shared.customFolderPath,
            localDMREnabled: UPnPMediaRendererServer.shared.isEnabled,
            upnpFriendlyName: SSDPService.shared.friendlyName,
            fileLoggingEnabled: DiagnosticLogger.shared.isEnabled,
            fileLoggingMaxSizeMB: DiagnosticLogger.shared.maxFileSizeMB,
            fileLoggingMaxBackups: DiagnosticLogger.shared.maxBackupCount,
            signalPathCatalog: SignalPathTopologyStore.shared.catalogSnapshot
        )
    }

    internal func commitPendingTextFields() {
        if DLNADiscoveryManager.shared.isEnabled, let field = dlnaManualHostsField {
            let parsed = DLNADiscoveryManager.parseManualHostList(field.stringValue)
            if parsed.invalid.isEmpty && parsed.valid != DLNADiscoveryManager.shared.manualDLNAHosts {
                _ = DLNADiscoveryManager.shared.setManualDLNAHosts(parsed.valid)
            }
        }
        if UPnPMediaRendererServer.shared.isEnabled, let field = upnpFriendlyNameField {
            let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = text.isEmpty ? "AMR — Audio & Music Remote (Mac)" : text
            if name != SSDPService.shared.friendlyName {
                SSDPService.shared.friendlyName = name
                SSDPService.shared.sendAliveNotifications()
            }
        }
        if PlaybackStateStore.shared.isVolumeLockedTo100 && ExternalAmpTCPController.shared.isEnabled,
           extAmpIPField != nil, extAmpPortField != nil, extAmpMaxCapField != nil {
            let selectedProf = (extAmpProfilePopUp?.selectedItem?.representedObject as? String).flatMap(ExternalAmpProfile.init(rawValue:)) ?? ExternalAmpTCPController.shared.profile
            let host = extAmpIPField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedPort = UInt16(extAmpPortField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? selectedProf.defaultPort
            let parsedCap = Int(extAmpMaxCapField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? ExternalAmpTCPController.shared.maxVolumeCap
            ExternalAmpTCPController.shared.updateConfiguration(
                profile: selectedProf,
                host: host,
                port: parsedPort,
                maxVolumeCap: parsedCap
            )
        }
        if WLEDDDPController.shared.isEnabled, wledIPField != nil, wledLedCountField != nil {
            let ip = wledIPField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedLeds = Int(wledLedCountField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
            let updated = WLEDDDPController.shared.updateSettings(ip: ip, ledCount: parsedLeds)
            WebSocketServer.shared.broadcastEvent(name: "wled_settings", data: updated)
        }
        if activeSignalPathSheetWindow != nil {
            commitSignalPathDacOverrideFields()
            WebSocketServer.shared.broadcastEvent(
                name: "signal_path_topology",
                data: SignalPathTopologyStore.shared.toDictionary()
            )
        }
    }

    internal func restorePreferencesSnapshot(_ snap: PreferencesSnapshot) {
        var didChangeStatus = false

        if LaunchAtLoginManager.shared.isEnabled != snap.launchAtLoginEnabled {
            LaunchAtLoginManager.shared.setEnabled(snap.launchAtLoginEnabled)
        }
        if NativeMusicCuratorService.shared.isEnabled != snap.aiCuratorEnabled {
            NativeMusicCuratorService.shared.isEnabled = snap.aiCuratorEnabled
            WebSocketServer.shared.broadcastEvent(name: "ai_curator_settings", data: NativeMusicCuratorService.shared.getSettingsDictionary())
        }
        if TVLibraryConfigurationStore.shared.current != snap.tvLibraryConfig {
            TVLibraryConfigurationStore.shared.update { $0 = snap.tvLibraryConfig }
            WebSocketServer.shared.broadcastEvent(name: "tv_library_config", data: TVLibraryConfigurationStore.shared.toDictionary())
        }
        if BitPerfectLogMonitor.shared.isEnabled != snap.bitPerfectEnabled {
            BitPerfectLogMonitor.shared.isEnabled = snap.bitPerfectEnabled
        }
        if BitPerfectLogMonitor.shared.isStereoMasterEnforcementEnabled != snap.stereoMasterEnabled {
            BitPerfectLogMonitor.shared.isStereoMasterEnforcementEnabled = snap.stereoMasterEnabled
            didChangeStatus = true
        }
        if PlaybackStateStore.shared.isVolumeLockedTo100 != snap.lockVolume100 {
            PlaybackStateStore.shared.isVolumeLockedTo100 = snap.lockVolume100
            if snap.lockVolume100 {
                PlaybackTransportController.shared.checkAndEnforceVolumeLock()
            }
            didChangeStatus = true
        }
        if CoreAudioDeviceManager.shared.isMutingGuardEnabled != snap.dacMutingGuardEnabled {
            CoreAudioDeviceManager.shared.isMutingGuardEnabled = snap.dacMutingGuardEnabled
            didChangeStatus = true
        }
        if CoreAudioDeviceManager.shared.mutingGuardDurationMs != snap.dacMutingGuardDurationMs {
            CoreAudioDeviceManager.shared.mutingGuardDurationMs = snap.dacMutingGuardDurationMs
            didChangeStatus = true
        }
        if SpectralIntegrityAnalyzer.shared.isEnabled != snap.spectralAnalyzerEnabled {
            SpectralIntegrityAnalyzer.shared.isEnabled = snap.spectralAnalyzerEnabled
            didChangeStatus = true
        }
        if DLNADiscoveryManager.shared.manualDLNAHosts != snap.manualDLNAHosts {
            _ = DLNADiscoveryManager.shared.setManualDLNAHosts(snap.manualDLNAHosts)
        }
        if DLNADiscoveryManager.shared.isSDMLinkEnabled != snap.sdmLinkTransportEnabled {
            DLNADiscoveryManager.shared.setSDMLinkEnabled(snap.sdmLinkTransportEnabled)
            didChangeStatus = true
        }

        let hadActiveDLNA = DLNADiscoveryManager.shared.hasActiveRenderer
        let dlnaEnabledChanged = DLNADiscoveryManager.shared.isEnabled != snap.discoverDLNAEnabled
        let dlnaRendererChanged = DLNADiscoveryManager.shared.activeRendererUID != snap.activeDLNARendererUID
        if dlnaEnabledChanged || dlnaRendererChanged {
            let shouldTearDownDLNA = hadActiveDLNA && (!snap.discoverDLNAEnabled || snap.activeDLNARendererUID == nil)
            var wasMutedForDLNA = false
            var restoreVolForDLNA = 100
            if shouldTearDownDLNA {
                DLNADiscoveryManager.shared.stopPlayback()
                DLNADiscoveryManager.shared.deselectRenderer()
                let muteState = PlaybackStateStore.shared.withLock { () -> (Bool, Int) in
                    let m = PlaybackStateStore.shared.isDLNAMuted
                    let v = PlaybackStateStore.shared.preDLNAVolume > 0 ? PlaybackStateStore.shared.preDLNAVolume : 100
                    PlaybackStateStore.shared.isDLNAMuted = false
                    return (m, v)
                }
                wasMutedForDLNA = muteState.0
                restoreVolForDLNA = muteState.1
                AudioProcessTapService.shared.setMutingGuardZeroFill(false)
            }
            if dlnaEnabledChanged {
                DLNADiscoveryManager.shared.setEnabled(snap.discoverDLNAEnabled)
            }
            if snap.discoverDLNAEnabled, let targetUID = snap.activeDLNARendererUID,
               DLNADiscoveryManager.shared.activeRendererUID != targetUID {
                _ = DLNADiscoveryManager.shared.selectRenderer(uid: targetUID)
                Task.detached(priority: .userInitiated) {
                    await AudioEngineController.shared.suspendForDLNARouting()
                    let status = MusicBridge.shared.getPlayerStatus()
                    if status.isPlaying {
                        DLNADiscoveryManager.shared.play(forceStreamRefresh: true)
                    }
                    RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
                    WebSocketServer.shared.broadcastAudioDevices()
                    WebSocketServer.shared.broadcastStatus(includeQueue: false)
                }
            }
            if shouldTearDownDLNA {
                let shouldResumeDSP = snap.dspConfiguration.mode != .bitPerfectPassthrough
                let shouldUnmute = wasMutedForDLNA
                let vol = restoreVolForDLNA
                Task.detached(priority: .userInitiated) {
                    if shouldUnmute {
                        Self.restoreMutedPlaybackVolume(restoreVol: vol)
                    }
                    if shouldResumeDSP {
                        _ = await AudioEngineController.shared.startOrReconfigurePipeline()
                    }
                    RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
                    AudioProcessTapService.shared.reconcileCaptureAfterRouteChange()
                    WebSocketServer.shared.broadcastAudioDevices()
                    WebSocketServer.shared.broadcastStatus(includeQueue: false)
                }
            } else {
                WebSocketServer.shared.broadcastAudioDevices()
            }
            didChangeStatus = true
        }

        let currentDSPBeforeRestore = AudioEngineController.shared.latestStagedOrCurrentConfigurationSnapshot()
        let isPurePassthroughRestore = (snap.activeDLNARendererUID == nil)
            && (snap.dspConfiguration.mode == .bitPerfectPassthrough)
            && (currentDSPBeforeRestore.mode == .bitPerfectPassthrough)

        if isPurePassthroughRestore {
            let curOut = CoreAudioDeviceManager.shared.getDefaultOutputDevice()
            var didChangeCoreAudioOut = false
            if let snapDevID = snap.defaultCoreAudioDeviceID, curOut?.id != snapDevID {
                if CoreAudioDeviceManager.shared.setDefaultOutputDevice(id: snapDevID) {
                    didChangeCoreAudioOut = true
                }
            }
            if !snap.bitPerfectEnabled,
               let snapDevID = snap.defaultCoreAudioDeviceID,
               let snapRate = snap.defaultCoreAudioSampleRate,
               abs((CoreAudioDeviceManager.shared.getDefaultOutputDevice()?.currentSampleRate ?? snapRate) - snapRate) > 1.0 {
                if CoreAudioDeviceManager.shared.setSampleRate(snapRate, for: snapDevID) {
                    didChangeCoreAudioOut = true
                }
            }
            if didChangeCoreAudioOut {
                WebSocketServer.shared.broadcastAudioDevices()
                didChangeStatus = true
            }
        }

        var didChangeDSP = false
        var didChangeRoom = false
        var didChangeRestoration = false
        var didChangeDRC = false
        if RoomAcousticService.shared.activeProfile?.id != snap.roomActiveProfileID {
            _ = RoomAcousticService.shared.selectProfile(id: snap.roomActiveProfileID)
            didChangeDSP = true
            didChangeRoom = true
        }
        if RoomAcousticService.shared.isCorrectionEnabled != snap.roomCorrectionEnabled {
            RoomAcousticService.shared.setCorrectionEnabled(snap.roomCorrectionEnabled)
            didChangeDSP = true
            didChangeRoom = true
        }
        if MasteringRestorationService.shared.deClipMode != snap.deClipMode {
            MasteringRestorationService.shared.setDeClipMode(snap.deClipMode)
            didChangeDSP = true
            didChangeRestoration = true
        }
        if MasteringRestorationService.shared.deEsserMode != snap.deEsserMode {
            MasteringRestorationService.shared.setDeEsserMode(snap.deEsserMode)
            didChangeDSP = true
            didChangeRestoration = true
        }
        if LateNightDRCService.shared.mode != snap.lateNightMode {
            LateNightDRCService.shared.setMode(snap.lateNightMode)
            didChangeDSP = true
            didChangeDRC = true
        }
        if didChangeRoom {
            WebSocketServer.shared.broadcastEvent(name: "room_acoustic_settings", data: RoomAcousticService.shared.statusDictionary())
        }
        if didChangeRestoration {
            WebSocketServer.shared.broadcastEvent(name: "mastering_restoration_settings", data: MasteringRestorationService.shared.statusDictionary())
        }
        if didChangeDRC {
            WebSocketServer.shared.broadcastEvent(name: "late_night_drc_settings", data: LateNightDRCService.shared.statusDictionary())
        }
        let needsAsyncDSPOrDeviceRestore = (currentDSPBeforeRestore != snap.dspConfiguration)
            || (!isPurePassthroughRestore && snap.activeDLNARendererUID == nil)
        if needsAsyncDSPOrDeviceRestore {
            let targetDSP = snap.dspConfiguration
            let snapDevID = snap.defaultCoreAudioDeviceID
            let snapRate = snap.defaultCoreAudioSampleRate
            let snapBitPerfect = snap.bitPerfectEnabled
            let snapHasDLNA = (snap.activeDLNARendererUID != nil)
            let staged = AudioEngineController.shared.stageConfigurationUpdate(targetDSP)
            Task {
                if staged.shouldSpawnDrain {
                    await AudioEngineController.shared.drainStagedConfigurationUpdates()
                }
                if !snapHasDLNA, let devID = snapDevID {
                    if targetDSP.mode == .bitPerfectPassthrough {
                        if CoreAudioDeviceManager.shared.getDefaultOutputDevice()?.id != devID {
                            _ = CoreAudioDeviceManager.shared.setDefaultOutputDevice(id: devID)
                        }
                        if !snapBitPerfect,
                           let rate = snapRate,
                           abs((CoreAudioDeviceManager.shared.getDefaultOutputDevice()?.currentSampleRate ?? rate) - rate) > 1.0 {
                            _ = CoreAudioDeviceManager.shared.setSampleRate(rate, for: devID)
                        }
                    } else if AudioEngineController.shared.activeHardwareOutputDeviceID != devID {
                        await AudioEngineController.shared.handleUserSelectedLocalDevice(id: devID)
                    }
                }
                WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
                WebSocketServer.shared.broadcastAudioDevices()
                WebSocketServer.shared.broadcastStatus(includeQueue: false)
                await MainActor.run { MenuManager.shared.updateMenuState() }
            }
        } else if didChangeDSP {
            WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
            didChangeStatus = true
        }

        let amp = ExternalAmpTCPController.shared
        if amp.isEnabled != snap.extAmpEnabled || amp.profile != snap.extAmpProfile || amp.host != snap.extAmpHost || amp.port != snap.extAmpPort || amp.maxVolumeCap != snap.extAmpMaxCap {
            amp.updateConfiguration(profile: snap.extAmpProfile, host: snap.extAmpHost, port: snap.extAmpPort, maxVolumeCap: snap.extAmpMaxCap, isEnabled: snap.extAmpEnabled)
            didChangeStatus = true
        }
        if amp.isSoundCheckEnabled != snap.extAmpSoundCheck {
            amp.isSoundCheckEnabled = snap.extAmpSoundCheck
            didChangeStatus = true
        }
        if amp.isLowVolumeSmartNormEnabled != snap.extAmpLowVolSmartNorm {
            amp.isLowVolumeSmartNormEnabled = snap.extAmpLowVolSmartNorm
            didChangeStatus = true
        }
        if amp.isCompressionCompensationEnabled != snap.extAmpCompressionComp {
            amp.isCompressionCompensationEnabled = snap.extAmpCompressionComp
            didChangeStatus = true
        }
        if amp.isAutoWakeOnPlayEnabled != snap.extAmpAutoWake {
            amp.isAutoWakeOnPlayEnabled = snap.extAmpAutoWake
            didChangeStatus = true
        }
        if amp.powerOnDelaySeconds != snap.extAmpPowerOnDelaySec {
            amp.powerOnDelaySeconds = snap.extAmpPowerOnDelaySec
            didChangeStatus = true
        }
        if amp.idleStandbySeconds != snap.extAmpIdleStandbySec {
            amp.idleStandbySeconds = snap.extAmpIdleStandbySec
            didChangeStatus = true
        }

        let wled = WLEDDDPController.shared
        if wled.isEnabled != snap.wledEnabled
            || wled.ipAddress != snap.wledIP
            || wled.ledCount != snap.wledLedCount
            || wled.mode != snap.wledMode
            || wled.idleAutoOffSeconds != snap.wledIdleAutoOffSeconds {
            let updated = wled.updateSettings(
                enabled: snap.wledEnabled,
                ip: snap.wledIP,
                mode: snap.wledMode,
                ledCount: snap.wledLedCount,
                idleAutoOffSeconds: snap.wledIdleAutoOffSeconds
            )
            WebSocketServer.shared.broadcastEvent(name: "wled_settings", data: updated)
        }

        if CloudSettingsSyncService.shared.customFolderPath != snap.cloudSyncCustomFolderPath {
            CloudSettingsSyncService.shared.customFolderPath = snap.cloudSyncCustomFolderPath
        }
        if CloudSettingsSyncService.shared.isEnabled != snap.cloudSyncEnabled {
            CloudSettingsSyncService.shared.isEnabled = snap.cloudSyncEnabled
        }
        if SSDPService.shared.friendlyName != snap.upnpFriendlyName {
            SSDPService.shared.friendlyName = snap.upnpFriendlyName
        }
        if UPnPMediaRendererServer.shared.isEnabled != snap.localDMREnabled {
            UPnPMediaRendererServer.shared.setEnabled(snap.localDMREnabled)
        }
        if DiagnosticLogger.shared.maxFileSizeMB != snap.fileLoggingMaxSizeMB
            || DiagnosticLogger.shared.maxBackupCount != snap.fileLoggingMaxBackups {
            DiagnosticLogger.shared.updateRotationPolicy(
                maxFileSizeMB: snap.fileLoggingMaxSizeMB,
                maxBackupCount: snap.fileLoggingMaxBackups
            )
        }
        if DiagnosticLogger.shared.isEnabled != snap.fileLoggingEnabled {
            DiagnosticLogger.shared.isEnabled = snap.fileLoggingEnabled
        }
        if SignalPathTopologyStore.shared.catalogSnapshot != snap.signalPathCatalog {
            SignalPathTopologyStore.shared.replaceCatalog(snap.signalPathCatalog)
            WebSocketServer.shared.broadcastEvent(
                name: "signal_path_topology",
                data: SignalPathTopologyStore.shared.toDictionary()
            )
        }

        if didChangeStatus {
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
        }
        MenuManager.shared.updateMenuState()
    }

    // MARK: - Visibility-Gated State Refresh

    public func refreshState() {
        guard let win = window, win.isVisible else {
            needsRefreshOnShow = true
            return
        }
        performRefreshState()
    }

    internal func performRefreshState() {
        needsRefreshOnShow = false
        let isEn = SettingsTab.isEn

        LaunchAtLoginManager.shared.refreshStatus()
        launchAtLoginSwitch.state = LaunchAtLoginManager.shared.isEnabled ? .on : .off
        aiCuratorSwitch?.state = NativeMusicCuratorService.shared.isEnabled ? .on : .off
        aiCuratorSwitch?.isHidden = !NativeMusicCuratorService.shared.isAppleSilicon
        let isMusicRunning = MusicAppProvider.shared.isMusicAppRunning
        musicAppStatusLabel.stringValue = isMusicRunning
            ? (isEn ? "🟢 Music.app is running and ready" : "🟢 Music.app запущен и готов к работе")
            : (isEn ? "⚪ Music.app is not running" : "⚪ Music.app не запущен")
        launchMusicButton.isHidden = isMusicRunning
        permissionsStatusLabel?.stringValue = SystemPermissionsManager.shared.formattedStatusLine(isEn: isEn)
        refreshSoftwareUpdateControls(updateWindowSize: false)

        devices = CoreAudioDeviceManager.shared.getOutputDevices()
        devicePopUp.removeAllItems()

        let activeDLNA = DLNADiscoveryManager.shared.getActiveRenderer()
        let isLiveDLNAActive = (activeDLNA != nil)
        let dspActiveDev = isLiveDLNAActive ? nil : AudioEngineController.shared.activeHardwareOutputDeviceInfo

        for dev in devices {
            let isEffectiveActive = isLiveDLNAActive ? false : (dspActiveDev != nil ? (dev.id == dspActiveDev?.id) : dev.isDefault)
            let defSuffix: String
            if isEffectiveActive {
                defSuffix = dspActiveDev != nil ? (isEn ? " (Active DSP)" : " (Активен DSP)") : (isEn ? " (Default)" : " (По умолчанию)")
            } else {
                defSuffix = ""
            }
            devicePopUp.addItem(withTitle: "\(dev.name)\(defSuffix)")
            devicePopUp.lastItem?.tag = Int(dev.id)
            devicePopUp.lastItem?.representedObject = "coreaudio:\(dev.id)"
        }

        let dlnaDevices = DLNADiscoveryManager.shared.isEnabled ? DLNADiscoveryManager.shared.getDiscoveredRenderers() : []
        if !dlnaDevices.isEmpty {
            devicePopUp.menu?.addItem(NSMenuItem.separator())
            for dlna in dlnaDevices {
                let activeSuffix = dlna.isSelected ? (isEn ? " (Active)" : " (Активен)") : ""
                let protoLabel: String = {
                    if dlna.isBluOS { return "BluOS" }
                    if dlna.isSDMLink {
                        return (dlna.sdmLink?.supportsUDPIso == true) ? "SDM-Link UDP" : "SDM-Link TCP"
                    }
                    if dlna.supportsNativeDSD { return "UPnP Native DSD" }
                    return "DLNA"
                }()
                devicePopUp.addItem(withTitle: "🌐 \(dlna.friendlyName) (\(protoLabel))\(activeSuffix)")
                devicePopUp.lastItem?.tag = dlna.numericId
                devicePopUp.lastItem?.representedObject = "dlna:\(dlna.id)"
            }
        }

        let activeLocalDev = dspActiveDev.flatMap { dsp in devices.first(where: { $0.id == dsp.id }) }
            ?? devices.first(where: { $0.isDefault })

        if let active = activeDLNA {
            if let item = devicePopUp.itemArray.first(where: { ($0.representedObject as? String) == "dlna:\(active.id)" }) {
                devicePopUp.select(item)
            }
            sampleRatePopUp.removeAllItems()
            sampleRatePopUp.isEnabled = false
            bitPerfectSwitch.isEnabled = false
            let dspCfg = AudioEngineController.shared.latestStagedOrCurrentConfigurationSnapshot()
            let dspTel = AudioEngineController.shared.latestTelemetrySnapshot()
            let sdmTel = active.isSDMLink ? SDMLinkTransportManager.shared.latestTelemetry() : nil
            let sdmModeTag = (sdmTel?.isUDPIsoMode ?? (active.sdmLink?.supportsUDPIso == true)) ? "UDP-ISO" : "TCP"
            if active.supportsNetworkDSPEngine && dspCfg.mode != .bitPerfectPassthrough {
                let effMode = (dspTel.isRunning && dspTel.activeMode != .bitPerfectPassthrough) ? dspTel.activeMode : dspCfg.mode
                if effMode == .sdmDoP && active.effectiveMaxDSDRate >= 64 {
                    let outHz = (dspTel.isRunning && dspTel.outputSampleRateHz >= 2_822_400)
                        ? dspTel.outputSampleRateHz
                        : (min(dspCfg.dsdRate.rawValue, active.effectiveMaxDSDRate) * 44_100)
                    let gridBase = (outHz % 48_000 == 0) ? 48_000 : 44_100
                    let effMult = max(64, outHz / gridBase)
                    let mhzStr = String(format: "%.2f", Double(outHz) / 1_000_000.0)
                    if active.isSDMLink {
                        let wireStr = (sdmTel?.wireFormat ?? active.sdmLink?.preferredNativeDSDWireFormat ?? .dsdU32BE).tokenName.uppercased()
                        sampleRatePopUp.addItem(withTitle: isEn
                            ? "DSD\(effMult) (\(mhzStr) MHz • SDM-Link \(sdmModeTag))"
                            : "DSD\(effMult) (\(mhzStr) МГц • SDM-Link \(sdmModeTag))")
                        streamQualityLabel.stringValue = isEn
                            ? "Current output: SDM-Link \(sdmModeTag) Native DSD\(effMult) (\(wireStr) • \(mhzStr) MHz)"
                            : "Текущий вывод: SDM-Link \(sdmModeTag) Native DSD\(effMult) (\(wireStr) • \(mhzStr) МГц)"
                    } else {
                        let extStr = active.preferredDSDContainer.rawValue
                        sampleRatePopUp.addItem(withTitle: isEn
                            ? "DSD\(effMult) (\(mhzStr) MHz • UPnP .\(extStr))"
                            : "DSD\(effMult) (\(mhzStr) МГц • UPnP .\(extStr))")
                        streamQualityLabel.stringValue = isEn
                            ? "Current output: UPnP Native DSD\(effMult) (.\(extStr) • \(mhzStr) MHz / 1-bit)"
                            : "Текущий вывод: UPnP Native DSD\(effMult) (.\(extStr) • \(mhzStr) МГц / 1-бит)"
                    }
                } else {
                    let inHz = max(44_100, AudioEngineController.shared.currentSourceSampleRateHz)
                    let previewGrid: BaseClockGrid = ((inHz % 48_000 == 0) && (inHz % 44_100 != 0)) ? .grid48k : .grid44k1
                    let previewMaxHz = SampleRateRouter.resolveGridMatchedNOSMaxRateHz(
                        configuredMaxHz: min(active.effectiveMaxPCMRateHz, dspCfg.maxNOSPCMRateHz),
                        grid: previewGrid
                    )
                    let outHz = (dspTel.isRunning && dspTel.outputSampleRateHz >= 176_400)
                        ? dspTel.outputSampleRateHz
                        : max(inHz, previewMaxHz)
                    let khzStr = String(format: "%.1f", Double(outHz) / 1_000.0)
                    if active.isSDMLink {
                        let wireStr = (sdmTel?.wireFormat ?? .s32LE).tokenName.uppercased()
                        sampleRatePopUp.addItem(withTitle: isEn ? "\(khzStr) kHz (SDM-Link \(sdmModeTag) NOS)" : "\(khzStr) кГц (SDM-Link \(sdmModeTag) NOS)")
                        streamQualityLabel.stringValue = isEn
                            ? "Current output: SDM-Link \(sdmModeTag) HQ NOS PCM (\(wireStr) • \(khzStr) kHz)"
                            : "Текущий вывод: SDM-Link \(sdmModeTag) HQ NOS PCM (\(wireStr) • \(khzStr) кГц)"
                    } else {
                        sampleRatePopUp.addItem(withTitle: isEn ? "\(khzStr) kHz (UPnP HQ NOS)" : "\(khzStr) кГц (UPnP HQ NOS)")
                        streamQualityLabel.stringValue = isEn
                            ? "Current output: UPnP HQ NOS PCM (WAV \(khzStr) kHz / 24-bit)"
                            : "Текущий вывод: UPnP HQ NOS PCM (WAV \(khzStr) кГц / 24-бит)"
                    }
                }
            } else if active.isSDMLink {
                let curTapHz = max(44_100, AudioProcessTapService.shared.sampleRate)
                let khzStr = String(format: "%.1f", Double(curTapHz) / 1_000.0)
                sampleRatePopUp.addItem(withTitle: isEn ? "\(khzStr) kHz (SDM-Link \(sdmModeTag))" : "\(khzStr) кГц (SDM-Link \(sdmModeTag))")
                streamQualityLabel.stringValue = isEn
                    ? "Current output: SDM-Link \(sdmModeTag) Bit-Perfect PCM (\(khzStr) kHz)"
                    : "Текущий вывод: SDM-Link \(sdmModeTag) Bit-Perfect PCM (\(khzStr) кГц)"
            } else {
                sampleRatePopUp.addItem(withTitle: isEn ? "192 kHz (DLNA Stream)" : "192 кГц (DLNA Stream)")
                streamQualityLabel.stringValue = isEn
                    ? "Current output: DLNA Network Streaming (WAV up to 192 kHz / 24-bit)"
                    : "Текущий вывод: DLNA Сетевой стриминг (WAV до 192 кГц / 24-бит)"
            }
        } else if let selectedDev = activeLocalDev {
            if let item = devicePopUp.itemArray.first(where: { ($0.representedObject as? String) == "coreaudio:\(selectedDev.id)" }) {
                devicePopUp.select(item)
            }
            populateSampleRates(for: selectedDev)
            bitPerfectSwitch.isEnabled = true
            let isLocalDSPConfigured = (AudioEngineController.shared.latestStagedOrCurrentConfigurationSnapshot().mode != .bitPerfectPassthrough)
            sampleRatePopUp.isEnabled = !BitPerfectLogMonitor.shared.isEnabled && (dspActiveDev == nil) && !isLocalDSPConfigured
            streamQualityLabel.stringValue = isEn
                ? "Current stream: \(BitPerfectLogMonitor.shared.currentQualityDescription)"
                : "Текущий поток: \(BitPerfectLogMonitor.shared.currentQualityDescription)"
        }

        bitPerfectSwitch.state = BitPerfectLogMonitor.shared.isEnabled ? .on : .off
        stereoMasterSwitch?.state = BitPerfectLogMonitor.shared.isStereoMasterEnforcementEnabled ? .on : .off
        let guardEnabled = CoreAudioDeviceManager.shared.isMutingGuardEnabled
        let guardMs = CoreAudioDeviceManager.shared.mutingGuardDurationMs
        dacMutingGuardSwitch.state = guardEnabled ? .on : .off
        dacMutingGuardPopUp.isEnabled = guardEnabled
        dacMutingGuardPopUp.selectItem(withTag: dacMutingGuardPopUp.indexOfItem(withTag: guardMs) != -1 ? guardMs : 100)

        let isVolLocked = PlaybackStateStore.shared.isVolumeLockedTo100
        lockVolume100Switch.state = isVolLocked ? .on : .off
        spectralAnalyzerSwitch.state = SpectralIntegrityAnalyzer.shared.isEnabled ? .on : .off
        discoverDLNASwitch.state = DLNADiscoveryManager.shared.isEnabled ? .on : .off
        updateDLNAStatusLabel()
        refreshSignalPathSummaryLabel()
        if activeSignalPathSheetWindow != nil {
            refreshSignalPathSheetControls()
        }
        refreshDSPControlsState()

        let ampCtrl = ExternalAmpTCPController.shared
        let ampEnabled = isVolLocked && ampCtrl.isEnabled
        let soundCheckEnabled = ampEnabled && ampCtrl.isSoundCheckEnabled
        enableExtAmpSwitch.isEnabled = isVolLocked
        enableExtAmpSwitch.state = ampEnabled ? .on : .off
        extAmpSoundCheckSwitch.isEnabled = ampEnabled
        extAmpSoundCheckSwitch.state = soundCheckEnabled ? .on : .off
        extAmpLowVolSmartNormSwitch.isEnabled = soundCheckEnabled
        extAmpLowVolSmartNormSwitch.state = (soundCheckEnabled && ampCtrl.isLowVolumeSmartNormEnabled) ? .on : .off
        extAmpCompressionCompSwitch.isEnabled = soundCheckEnabled
        extAmpCompressionCompSwitch.state = (soundCheckEnabled && ampCtrl.isCompressionCompensationEnabled) ? .on : .off
        if let item = extAmpProfilePopUp.itemArray.first(where: { ($0.representedObject as? String) == ampCtrl.profile.rawValue }) {
            extAmpProfilePopUp.select(item)
        }
        if extAmpIPField.currentEditor() == nil { extAmpIPField.stringValue = ampCtrl.host }
        if extAmpPortField.currentEditor() == nil { extAmpPortField.stringValue = "\(ampCtrl.port)" }
        if extAmpMaxCapField.currentEditor() == nil { extAmpMaxCapField.stringValue = "\(ampCtrl.maxVolumeCap)" }
        extAmpMaxCapStepper.integerValue = ampCtrl.maxVolumeCap
        extAmpProfilePopUp.isEnabled = ampEnabled
        extAmpIPField.isEnabled = ampEnabled
        extAmpPortField.isEnabled = ampEnabled
        extAmpMaxCapField.isEnabled = ampEnabled
        extAmpMaxCapStepper.isEnabled = ampEnabled
        saveExtAmpButton.isEnabled = ampEnabled
        testExtAmpConnectionButton.isEnabled = ampEnabled
        let hasAmpEndpoint = ampEnabled && !ampCtrl.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        extAmpPowerOnButton?.isEnabled = hasAmpEndpoint
        extAmpStandbyButton?.isEnabled = hasAmpEndpoint
        extAmpReconnectButton?.isEnabled = hasAmpEndpoint
        extAmpAutoWakeSwitch?.isEnabled = ampEnabled
        extAmpAutoWakeSwitch?.state = (ampEnabled && ampCtrl.isAutoWakeOnPlayEnabled) ? .on : .off
        if let warmupPopUp = extAmpWarmupDelayPopUp {
            warmupPopUp.isEnabled = ampEnabled && ampCtrl.isAutoWakeOnPlayEnabled
            let d = ampCtrl.powerOnDelaySeconds
            warmupPopUp.selectItem(withTag: warmupPopUp.indexOfItem(withTag: d) != -1 ? d : 5)
        }
        if let idlePopUp = extAmpIdleStandbyPopUp {
            idlePopUp.isEnabled = ampEnabled
            let idle = ampCtrl.idleStandbySeconds
            idlePopUp.selectItem(withTag: idlePopUp.indexOfItem(withTag: idle) != -1 ? idle : 900)
        }
        refreshAmpStatusLabel()

        let isDMREnabled = UPnPMediaRendererServer.shared.isEnabled
        enableLocalDMRSwitch.state = isDMREnabled ? .on : .off
        if upnpFriendlyNameField.currentEditor() == nil {
            upnpFriendlyNameField.stringValue = SSDPService.shared.friendlyName
        }
        upnpFriendlyNameField.isEnabled = isDMREnabled
        saveNameButton.isEnabled = isDMREnabled
        copyUpnpButton.isEnabled = isDMREnabled

        let upnpPort = UPnPMediaRendererServer.shared.port
        let primaryIP = WebSocketServer.shared.getLANIPAddresses().first ?? "127.0.0.1"
        upnpUrlField.stringValue = "http://\(primaryIP):\(upnpPort)/description.xml"
        if isDMREnabled {
            upnpStatusLabel.stringValue = isEn
                ? "🟢 Port \(upnpPort) • SSDP Discovery active\nUDN: \(SSDPService.shared.deviceUDN)"
                : "🟢 Порт \(upnpPort) • SSDP Discovery активен\nUDN: \(SSDPService.shared.deviceUDN)"
            upnpStatusLabel.textColor = .systemGreen
        } else {
            upnpStatusLabel.stringValue = isEn ? "Status: Local DMR disabled" : "Статус: Локальный DMR отключен"
            upnpStatusLabel.textColor = .secondaryLabelColor
        }

        refreshFileLoggingStatusLabelAsync()
        refreshCloudSyncStatusLabel()

        let wsPort = WebSocketServer.shared.port
        wsUrlField.stringValue = "http://\(primaryIP):\(wsPort)"
        let clientCount = WebSocketServer.shared.clientCount
        let pendingCount = ClientDeviceManager.shared.pendingCount
        if pendingCount > 0 {
            clientsLabel.stringValue = isEn
                ? "🟠 Active connections: \(clientCount) • Pending authorization: \(pendingCount)"
                : "🟠 Активных подключений: \(clientCount) • Ожидают авторизации: \(pendingCount)"
            clientsLabel.textColor = .systemOrange
        } else {
            clientsLabel.stringValue = isEn
                ? "🟢 Active WebSocket connections: \(clientCount)"
                : "🟢 Активных подключений по WebSocket: \(clientCount)"
            clientsLabel.textColor = .secondaryLabelColor
        }
        refreshTVLibraryControlsState()
        refreshClientDevicesSection(updateWindowSize: true)
        if let editingId = activeEditingDeviceId,
           let dev = ClientDeviceManager.shared.getDevice(deviceId: editingId) {
            activeDeviceLockSwitch?.state = dev.lockScreenControls ? .on : .off
            activeDeviceAllowDACSwitch?.state = dev.allowDACSelection ? .on : .off
            activeDeviceAllowDSPSwitch?.state = dev.allowDSPPresetSelection ? .on : .off
            activeDeviceAllowRoomSwitch?.state = dev.allowRoomMeasurement ? .on : .off
            activeDeviceAllowLateNightSwitch?.state = dev.allowLateNightMode ? .on : .off
            activeDeviceAllowLibrarySwitch?.state = dev.allowLibraryModification ? .on : .off
        }

        let wled = WLEDDDPController.shared
        enableWLEDSwitch.state = wled.isEnabled ? .on : .off
        if wledIPField.currentEditor() == nil { wledIPField.stringValue = wled.ipAddress }
        if wledLedCountField.currentEditor() == nil { wledLedCountField.stringValue = "\(wled.ledCount)" }
        wledIPField.isEnabled = wled.isEnabled
        wledLedCountField.isEnabled = wled.isEnabled
        saveWLEDIPButton.isEnabled = wled.isEnabled
        wledModePopUp.isEnabled = wled.isEnabled
        wledIdleTimeoutPopUp?.isEnabled = wled.isEnabled
        if let item = wledModePopUp.itemArray.first(where: { ($0.representedObject as? String) == wled.mode }) {
            wledModePopUp.select(item)
        }
        if let idlePopUp = wledIdleTimeoutPopUp {
            let idleSec = wled.idleAutoOffSeconds
            if idlePopUp.indexOfItem(withTag: idleSec) == -1 {
                let customTitle = isEn ? "After \(idleSec) seconds" : "Через \(idleSec) сек"
                idlePopUp.addItem(withTitle: customTitle)
                idlePopUp.lastItem?.tag = idleSec
            }
            idlePopUp.selectItem(withTag: idleSec)
        }
        if wled.isEnabled && !wled.ipAddress.isEmpty && wled.mode != "off" {
            if wled.isIdleSleeping {
                wledStatusLabel.stringValue = isEn
                    ? "🌙 Idle Sleep (Paused/Stopped): strip \(wled.ipAddress) off\nWakes automatically on Play"
                    : "🌙 Спящий режим (пауза/стоп): лента \(wled.ipAddress) погашена\nВключится при старте музыки"
                wledStatusLabel.textColor = .secondaryLabelColor
            } else {
                wledStatusLabel.stringValue = isEn
                    ? "🟢 Active: UDP \(wled.ipAddress):\(wled.udpPort)\n\(wled.ledCount) LED • 16 zones • DRGB Realtime (Gamma 2.0)"
                    : "🟢 Активен: UDP \(wled.ipAddress):\(wled.udpPort)\n\(wled.ledCount) LED • 16 зон • DRGB Realtime (Gamma 2.0)"
                wledStatusLabel.textColor = .systemGreen
            }
        } else if wled.isEnabled && wled.ipAddress.isEmpty {
            wledStatusLabel.stringValue = isEn
                ? "🟠 Enter WLED controller IP address and click 'Apply'"
                : "🟠 Укажите IP-адрес контроллера WLED и нажмите «Применить»"
            wledStatusLabel.textColor = .systemOrange
        } else if wled.isEnabled && wled.mode == "off" {
            wledStatusLabel.stringValue = isEn
                ? "⚪ Ambilight off ('Off' mode • Heartbeat OFF active)"
                : "⚪ Подсветка выключена (режим «Без подсветки» • Heartbeat OFF активен)"
            wledStatusLabel.textColor = .secondaryLabelColor
        } else if !wled.ipAddress.isEmpty {
            wledStatusLabel.stringValue = isEn
                ? "WLED Status: Disabled (Heartbeat OFF keeps strip \(wled.ipAddress) off)"
                : "Статус WLED: Отключено (Heartbeat OFF удерживает ленту \(wled.ipAddress) выключенной)"
            wledStatusLabel.textColor = .secondaryLabelColor
        } else {
            wledStatusLabel.stringValue = isEn
                ? "WLED Status: Disabled (WLED buttons hidden in Web UI)"
                : "Статус WLED: Отключено (кнопки WLED скрыты в веб-интерфейсе)"
            wledStatusLabel.textColor = .secondaryLabelColor
        }
    }
}
