//
//  SettingsWindow+DSPStateAndActions.swift
//  AMRMac
//
//  Hybrid DSP Engine state refresh, parameter actions, and non-blocking sheet
//  alerts for preset creation / rename / deletion.
//

import AppKit

extension SettingsWindow {
    internal func refreshDSPControlsState() {
        guard dspModePopUp != nil else { return }
        let cfg = AudioEngineController.shared.latestStagedOrCurrentConfigurationSnapshot()
        let tel = AudioEngineController.shared.latestTelemetrySnapshot()
        let activeDLNARenderer = DLNADiscoveryManager.shared.getActiveRenderer()
        let isDLNAActive = DLNADiscoveryManager.shared.hasActiveRenderer
        let outAvail = AudioEngineController.shared.currentOutputDSPAvailability(targetDeviceUID: cfg.targetDeviceUID)
        let isUPnPNativeDSD = (outAvail.activeTransportType == "upnp_native_dsd")
        let isBlockedDLNA = isDLNAActive && !isUPnPNativeDSD
        var effectiveDisplayCfg = cfg
        if effectiveDisplayCfg.mode == .sdmDoP,
           outAvail.maxDSDRate >= 64,
           effectiveDisplayCfg.dsdRate.rawValue > outAvail.maxDSDRate,
           let clampedMult = DSDRateMultiplier(rawValue: outAvail.maxDSDRate) {
            effectiveDisplayCfg.dsdRate = clampedMult
        }

        if dspPresetPopUp != nil {
            dspPresetPopUp.autoenablesItems = false
            dspPresetPopUp.removeAllItems()
            let builtIns = DSPPresetManager.builtInPresets
            let customs = DSPPresetManager.shared.customPresets()
            let matched = DSPPresetManager.shared.matchingPreset(for: effectiveDisplayCfg)

            for preset in builtIns {
                dspPresetPopUp.addItem(withTitle: preset.name)
                dspPresetPopUp.lastItem?.representedObject = preset.id
                dspPresetPopUp.lastItem?.toolTip = preset.subtitle
                let supported = outAvail.isModeSupported(preset.configuration.mode, dsdRate: preset.configuration.dsdRate)
                dspPresetPopUp.lastItem?.isEnabled = !isBlockedDLNA && supported
            }

            if !customs.isEmpty {
                dspPresetPopUp.menu?.addItem(NSMenuItem.separator())
                for preset in customs {
                    dspPresetPopUp.addItem(withTitle: "★ \(preset.name)")
                    dspPresetPopUp.lastItem?.representedObject = preset.id
                    dspPresetPopUp.lastItem?.toolTip = preset.subtitle
                    let supported = outAvail.isModeSupported(preset.configuration.mode, dsdRate: preset.configuration.dsdRate)
                    dspPresetPopUp.lastItem?.isEnabled = !isBlockedDLNA && supported
                }
            }

            if isBlockedDLNA {
                if let bpItem = dspPresetPopUp.itemArray.first {
                    dspPresetPopUp.select(bpItem)
                }
                dspPresetPopUp.isEnabled = false
                dspSaveNewPresetButton.isEnabled = false
                dspUpdatePresetButton.isEnabled = false
                dspRenamePresetButton.isEnabled = false
                dspDeletePresetButton.isEnabled = false
                dspPresetSubtitleLabel.stringValue = isEn
                    ? "DSP preset selection is disabled when streaming to a PCM-only BluOS / DLNA player (DSD/NOS unsupported)"
                    : "Выбор пресета DSP отключён при выводе на PCM-плеер BluOS / DLNA (не поддерживает Native DSD / NOS)"
            } else if !outAvail.hasEligibleUSBDAC {
                if let bpItem = dspPresetPopUp.itemArray.first {
                    dspPresetPopUp.select(bpItem)
                }
                dspPresetPopUp.isEnabled = false
                dspSaveNewPresetButton.isEnabled = false
                dspUpdatePresetButton.isEnabled = false
                dspRenamePresetButton.isEnabled = false
                dspDeletePresetButton.isEnabled = false
                if let unselectedName = outAvail.unselectedConnectedDACName, !unselectedName.isEmpty {
                    dspPresetSubtitleLabel.stringValue = isEn
                        ? "DAC '\(unselectedName)' is connected, but not selected as Default Output — select it in 'Playback → Audio Output' to unlock DSD & HQ NOS"
                        : "ЦАП «\(unselectedName)» подключён, но не выбран по умолчанию — выберите его во вкладке «Воспроизведение → Аудиовыход» для разблокировки DSD и HQ NOS"
                } else {
                    dspPresetSubtitleLabel.stringValue = isEn
                        ? "DSD (DoP / UPnP Native) and HQ NOS PCM require an external USB DAC (≥ 24-bit / 176.4 kHz) or a Native-DSD UPnP renderer"
                        : "Режимы DSD (DoP / UPnP Native) и HQ NOS PCM доступны при выборе внешнего USB ЦАП (≥ 24-бит / 176.4 кГц) или сетевого UPnP Native DSD рендерера"
                }
            } else {
                dspPresetPopUp.isEnabled = true
                dspSaveNewPresetButton.isEnabled = true
                if let matched {
                    if let item = dspPresetPopUp.itemArray.first(where: { ($0.representedObject as? String) == matched.id }) {
                        dspPresetPopUp.select(item)
                    }
                    if matched.configuration.mode == .sdmDoP && matched.configuration.dsdRate == .dsd512 && !isUPnPNativeDSD {
                        dspPresetSubtitleLabel.stringValue = isEn
                            ? "Local CoreAudio DoP automatically clamps DSD512 → DSD256 (DSD512 requires UPnP Native DSD)"
                            : "Для локального CoreAudio DoP кратность автоматически снижена DSD512 → DSD256 (DSD512 активен по UPnP Native DSD)"
                    } else {
                        dspPresetSubtitleLabel.stringValue = isEn
                            ? "Preset details: \(matched.subtitle)"
                            : "Описание пресета: \(matched.subtitle)"
                    }
                    let isCustomSelected = !matched.isBuiltIn
                    dspUpdatePresetButton.isEnabled = false
                    dspRenamePresetButton.isEnabled = isCustomSelected
                    dspDeletePresetButton.isEnabled = isCustomSelected
                } else {
                    dspPresetPopUp.menu?.addItem(NSMenuItem.separator())
                    dspPresetPopUp.addItem(withTitle: isEn ? "✏️ Custom (Unsaved)" : "✏️ Пользовательский (не сохранён)")
                    dspPresetPopUp.lastItem?.representedObject = DSPPresetManager.unsavedCustomPresetID
                    if let last = dspPresetPopUp.lastItem {
                        dspPresetPopUp.select(last)
                    }
                    if cfg.mode == .sdmDoP && cfg.dsdRate == .dsd512 && !isUPnPNativeDSD {
                        dspPresetSubtitleLabel.stringValue = isEn
                            ? "Local CoreAudio DoP automatically clamps DSD512 → DSD256 (\(DSPPresetManager.summarizeConfiguration(effectiveDisplayCfg)))"
                            : "Для локального CoreAudio DoP кратность автоматически снижена DSD512 → DSD256 (\(DSPPresetManager.summarizeConfiguration(effectiveDisplayCfg)))"
                    } else {
                        dspPresetSubtitleLabel.stringValue = isEn
                            ? "Current settings: \(DSPPresetManager.summarizeConfiguration(effectiveDisplayCfg)) — click '+ Save…' to store"
                            : "Текущие параметры: \(DSPPresetManager.summarizeConfiguration(effectiveDisplayCfg)) — нажмите «+ Сохранить как новый…»"
                    }
                    let prefCustomID = DSPPresetManager.shared.preferredCustomPresetID()
                    dspUpdatePresetButton.isEnabled = (prefCustomID != nil)
                    dspRenamePresetButton.isEnabled = (prefCustomID != nil)
                    dspDeletePresetButton.isEnabled = (prefCustomID != nil)
                }
            }
        }

        dspModePopUp.autoenablesItems = false
        for item in dspModePopUp.itemArray {
            if let modeRaw = item.representedObject as? String, let m = DSPEngineMode(rawValue: modeRaw) {
                item.isEnabled = !isBlockedDLNA && outAvail.isModeSupported(m)
            }
        }
        let effectiveDisplayedMode: DSPEngineMode = (!isBlockedDLNA && outAvail.isModeSupported(cfg.mode))
            ? cfg.mode
            : .bitPerfectPassthrough
        if let item = dspModePopUp.itemArray.first(where: { ($0.representedObject as? String) == effectiveDisplayedMode.rawValue }) {
            dspModePopUp.select(item)
        }
        dspRatePopUp.autoenablesItems = false
        for item in dspRatePopUp.itemArray {
            if item.tag > 256 {
                item.isEnabled = !isBlockedDLNA && outAvail.supportsDSDDoP && outAvail.maxDSDRate >= item.tag
            } else {
                item.isEnabled = !isBlockedDLNA && outAvail.supportsDSDDoP && (outAvail.maxDSDRate == 0 || item.tag <= outAvail.maxDSDRate)
            }
        }
        let maxAllowedRateTag = isUPnPNativeDSD ? (outAvail.maxDSDRate >= 64 ? outAvail.maxDSDRate : 256) : 256
        let displayedDSDRateTag: Int = {
            if outAvail.maxDSDRate >= 64 && cfg.dsdRate.rawValue > outAvail.maxDSDRate {
                return min(maxAllowedRateTag, outAvail.maxDSDRate)
            }
            return min(maxAllowedRateTag, cfg.dsdRate.rawValue)
        }()
        if dspRatePopUp.indexOfItem(withTag: displayedDSDRateTag) != -1 {
            dspRatePopUp.selectItem(withTag: displayedDSDRateTag)
        }
        if dspProfilePopUp.indexOfItem(withTag: cfg.profile.rawValue) != -1 {
            dspProfilePopUp.selectItem(withTag: cfg.profile.rawValue)
        }
        if dspTrellisPopUp.indexOfItem(withTag: cfg.trellisOrder.rawValue) != -1 {
            dspTrellisPopUp.selectItem(withTag: cfg.trellisOrder.rawValue)
        }

        let osKey: String = {
            if cfg.oversamplerBackend == .metalOverlapSave {
                return (cfg.phaseMode == .minimumPhase) ? "metal:min" : "metal:lin"
            }
            return (cfg.phaseMode == .linearPhase) ? "amx:lin" : "amx:min"
        }()
        if let item = dspOversamplerPopUp.itemArray.first(where: { ($0.representedObject as? String) == osKey }) {
            dspOversamplerPopUp.select(item)
        }
        if let item = dspClockPolicyPopUp.itemArray.first(where: { ($0.representedObject as? String) == cfg.clockPolicy.rawValue }) {
            dspClockPolicyPopUp.select(item)
        }
        if let item = dspHeadroomPopUp.itemArray.first(where: {
            guard let val = $0.representedObject as? Double else { return false }
            return abs(val - cfg.headroomDB) < 0.05
        }) {
            dspHeadroomPopUp.select(item)
        }
        if dspNosMaxRatePopUp != nil {
            let normalizedNosTag: Int
            if cfg.maxNOSPCMRateHz >= 705_600 {
                normalizedNosTag = 768_000
            } else if cfg.maxNOSPCMRateHz >= 352_800 {
                normalizedNosTag = 384_000
            } else {
                normalizedNosTag = 192_000
            }
            if dspNosMaxRatePopUp.indexOfItem(withTag: normalizedNosTag) != -1 {
                dspNosMaxRatePopUp.selectItem(withTag: normalizedNosTag)
            }
        }
        if let item = dspNosDitherPopUp.itemArray.first(where: { ($0.representedObject as? String) == cfg.nosDitherMode.rawValue }) {
            dspNosDitherPopUp.select(item)
        }
        dspIsiSwitch.state = cfg.isiRegularizerEnabled ? .on : .off
        dspZohSwitch?.state = cfg.zohCompensationEnabled ? .on : .off
        dspIspSwitch.state = cfg.ispProtectionEnabled ? .on : .off
        dspHogSwitch.state = cfg.hogModeEnabled ? .on : .off

        let roomSvc = RoomAcousticService.shared
        let roomProfiles = roomSvc.allProfiles()
        let activeRoomProfile = roomSvc.activeProfile
        let isRoomEQActive = roomSvc.isCorrectionEnabled && activeRoomProfile != nil
        if dspRoomProfilePopUp != nil {
            dspRoomProfilePopUp.removeAllItems()
            if roomProfiles.isEmpty {
                dspRoomProfilePopUp.addItem(withTitle: isEn ? "No Measured Profiles" : "Нет профилей замера")
                dspRoomProfilePopUp.isEnabled = false
                dspRoomCorrectionSwitch.state = .off
                dspRoomCorrectionSwitch.isEnabled = false
                dspRoomInspectButton.isEnabled = false
                dspRoomRenameButton.isEnabled = false
                dspRoomDeleteButton.isEnabled = false
                dspRoomStatusLabel.stringValue = isEn
                    ? "Open 'Signal Path' in the PWA on iPhone / iPad for a quick room acoustic measurement"
                    : "Откройте «Тракт сигнала» в PWA на iPhone / iPad для быстрого замера АЧХ"
                dspRoomStatusLabel.textColor = .secondaryLabelColor
            } else {
                dspRoomProfilePopUp.isEnabled = true
                for prof in roomProfiles {
                    dspRoomProfilePopUp.addItem(withTitle: "\(prof.name) (\(prof.eqBands.count) PEQ)")
                    dspRoomProfilePopUp.lastItem?.representedObject = prof.id
                    dspRoomProfilePopUp.lastItem?.toolTip = String(
                        format: isEn
                            ? "%@ • %d PEQ bands • Headroom %.1f dB • Max deviation ±%.1f dB"
                            : "%@ • %d полос PEQ • Запас %.1f дБ • Макс. отклонение ±%.1f дБ",
                        prof.measuredOnDevice, prof.eqBands.count, prof.preampGainDB, prof.maxPeakDeviationDB
                    )
                }
                if let activeID = activeRoomProfile?.id,
                   let matchItem = dspRoomProfilePopUp.itemArray.first(where: { ($0.representedObject as? String) == activeID }) {
                    dspRoomProfilePopUp.select(matchItem)
                }
                dspRoomCorrectionSwitch.isEnabled = true
                dspRoomCorrectionSwitch.state = isRoomEQActive ? .on : .off
                dspRoomInspectButton.isEnabled = (activeRoomProfile != nil)
                dspRoomRenameButton.isEnabled = (activeRoomProfile != nil)
                dspRoomDeleteButton.isEnabled = (activeRoomProfile != nil)

                if let prof = activeRoomProfile {
                    if isRoomEQActive {
                        dspRoomStatusLabel.stringValue = String(
                            format: isEn
                                ? "🟢 Active: %d PEQ • Preamp %.1f dB • %@ (iCloud)"
                                : "🟢 Активна: %d PEQ • Preamp %.1f дБ • %@ (iCloud)",
                            prof.eqBands.count, prof.preampGainDB, prof.measuredOnDevice
                        )
                        dspRoomStatusLabel.textColor = .systemGreen
                    } else {
                        dspRoomStatusLabel.stringValue = String(
                            format: isEn
                                ? "⚪ Off: '%@' (%d PEQ, %.1f dB) — check the box above"
                                : "⚪ Выкл: «%@» (%d PEQ, %.1f дБ) — отметьте флажок выше",
                            prof.name, prof.eqBands.count, prof.preampGainDB
                        )
                        dspRoomStatusLabel.textColor = .secondaryLabelColor
                    }
                }
            }
        }

        let (isDSD, isNOS) = applyDSPEngineModeRowActivation(
            mode: cfg.mode,
            clockPolicy: cfg.clockPolicy,
            outAvail: outAvail,
            isBlockedDLNA: isBlockedDLNA,
            isUPnPNativeDSD: isUPnPNativeDSD
        )
        let isActiveDSP = isDSD || isNOS

        let mrSvc = MasteringRestorationService.shared
        let activeDeClipMode = mrSvc.deClipMode
        let activeDeEsserMode = mrSvc.deEsserMode
        if dspDeClipPopUp != nil {
            dspDeClipPopUp.isEnabled = true
            if let matchItem = dspDeClipPopUp.itemArray.first(where: { ($0.representedObject as? String) == activeDeClipMode.rawValue }) {
                dspDeClipPopUp.select(matchItem)
            }
        }
        if dspDeEsserPopUp != nil {
            dspDeEsserPopUp.isEnabled = true
            if let matchItem = dspDeEsserPopUp.itemArray.first(where: { ($0.representedObject as? String) == activeDeEsserMode.rawValue }) {
                dspDeEsserPopUp.select(matchItem)
            }
        }

        let activeDRCMode = LateNightDRCService.shared.mode
        if dspLateNightPopUp != nil {
            dspLateNightPopUp.isEnabled = true
            if let matchItem = dspLateNightPopUp.itemArray.first(where: { ($0.representedObject as? String) == activeDRCMode.rawValue }) {
                dspLateNightPopUp.select(matchItem)
            }
        }

        var preDspChainItems: [String] = []
        if activeDeClipMode.isEnabled {
            preDspChainItems.append("⚡️ \(activeDeClipMode.shortLabel(isEnglish: isEn))")
        }
        if activeDeEsserMode.isEnabled {
            preDspChainItems.append("💎 \(activeDeEsserMode.shortLabel(isEnglish: isEn))")
        }
        if isRoomEQActive, let prof = activeRoomProfile {
            preDspChainItems.append("Auto-PEQ «\(prof.name)»")
        }
        if activeDRCMode.isEnabled {
            preDspChainItems.append("🌙 DRC (\(activeDRCMode.shortLabel(isEnglish: isEn)))")
        }
        let drcSuffix = activeDRCMode.isEnabled ? " + 🌙 DRC (\(activeDRCMode.shortLabel(isEnglish: isEn)))" : ""
        let preDspChainLine: String = preDspChainItems.isEmpty
            ? ""
            : (isEn
                ? "\nPre-DSP: \(preDspChainItems.joined(separator: " • "))"
                : "\nЦепочка Pre-DSP: \(preDspChainItems.joined(separator: " • "))")

        let prevDspStatusText = dspStatusLabel?.stringValue ?? ""

        if isBlockedDLNA {
            if isRoomEQActive, let prof = activeRoomProfile {
                dspStatusLabel.stringValue = String(
                    format: isEn
                        ? "🟢 BluOS / DLNA: 64-bit room correction '%@'%@ active\nPreamp %.1f dB • DSD/NOS off"
                        : "🟢 BluOS / DLNA: активна 64-bit коррекция комнаты «%@»%@\nPreamp %.1f дБ • DSD/NOS откл.",
                    prof.name, drcSuffix, prof.preampGainDB
                )
                dspStatusLabel.textColor = .systemGreen
            } else if activeDRCMode.isEnabled {
                dspStatusLabel.stringValue = isEn
                    ? "🟢 BluOS / DLNA: 64-bit Late-Night DRC '\(activeDRCMode.shortLabel(isEnglish: isEn))' active (DSD/NOS off)"
                    : "🟢 BluOS / DLNA: активен 64-bit ночной контроль динамики «\(activeDRCMode.shortLabel(isEnglish: isEn))» (DSD/NOS откл.)"
                dspStatusLabel.textColor = .systemGreen
            } else {
                dspStatusLabel.stringValue = isEn
                    ? "ℹ️ BluOS / DLNA network output active: DSD / HQ NOS presets disabled (Bit-Perfect PCM stream)"
                    : "ℹ️ Активен сетевой вывод BluOS / DLNA: пресеты DSD / HQ NOS отключены (поток Bit-Perfect PCM)"
                dspStatusLabel.textColor = .secondaryLabelColor
            }
        } else if !isActiveDSP {
            if cfg.mode != .bitPerfectPassthrough && !outAvail.isModeSupported(cfg.mode) {
                if let unselectedName = outAvail.unselectedConnectedDACName, !unselectedName.isEmpty {
                    dspStatusLabel.stringValue = isEn
                        ? "ℹ️ DAC '\(unselectedName)' is not selected as Default Output\nDSD / HQ NOS paused, Bit-Perfect PCM output active\(preDspChainLine)"
                        : "ℹ️ ЦАП «\(unselectedName)» не выбран устройством вывода по умолчанию\nDSD / HQ NOS приостановлены, активен вывод Bit-Perfect PCM\(preDspChainLine)"
                } else {
                    dspStatusLabel.stringValue = isEn
                        ? "ℹ️ No external USB DAC connected: DSD / HQ NOS paused, Bit-Perfect PCM output active\(preDspChainLine)"
                        : "ℹ️ Внешний USB ЦАП не подключён: DSD / HQ NOS приостановлены, активен вывод Bit-Perfect PCM\(preDspChainLine)"
                }
                dspStatusLabel.textColor = .secondaryLabelColor
            } else if isUPnPNativeDSD {
                let dmrName = activeDLNARenderer?.friendlyName ?? "UPnP DMR"
                let maxDSD = activeDLNARenderer?.effectiveMaxDSDRate ?? 0
                let maxPCMKhz = (activeDLNARenderer?.effectiveMaxPCMRateHz ?? 768_000) / 1_000
                if activeDLNARenderer?.isSDMLink == true {
                    let sdmMode = (activeDLNARenderer?.sdmLink?.supportsUDPIso == true) ? "UDP-ISO" : "TCP"
                    if maxDSD >= 64 {
                        let dsdKind = (activeDLNARenderer?.supportsNativeDSD == true) ? "Native DSD" : "DoP DSD"
                        dspStatusLabel.stringValue = isEn
                            ? "🟢 SDM-Link \(sdmMode) '\(dmrName)': Bit-Perfect PCM stream (\(dsdKind) up to DSD\(maxDSD) ready)\(preDspChainLine)"
                            : "🟢 SDM-Link \(sdmMode) «\(dmrName)»: поток Bit-Perfect PCM (доступен \(dsdKind) до DSD\(maxDSD))\(preDspChainLine)"
                    } else {
                        dspStatusLabel.stringValue = isEn
                            ? "🟢 SDM-Link \(sdmMode) '\(dmrName)': Bit-Perfect PCM stream (HQ NOS PCM up to \(maxPCMKhz) kHz ready)\(preDspChainLine)"
                            : "🟢 SDM-Link \(sdmMode) «\(dmrName)»: поток Bit-Perfect PCM (доступен HQ NOS PCM до \(maxPCMKhz) кГц)\(preDspChainLine)"
                    }
                } else {
                    if maxDSD >= 64 {
                        dspStatusLabel.stringValue = isEn
                            ? "🟢 UPnP Renderer '\(dmrName)': Bit-Perfect PCM stream (Native DSD up to DSD\(maxDSD) ready)\(preDspChainLine)"
                            : "🟢 UPnP Рендерер «\(dmrName)»: поток Bit-Perfect PCM (доступен Native DSD до DSD\(maxDSD))\(preDspChainLine)"
                    } else {
                        dspStatusLabel.stringValue = isEn
                            ? "🟢 UPnP Renderer '\(dmrName)': Bit-Perfect PCM stream (HQ NOS PCM up to \(maxPCMKhz) kHz ready)\(preDspChainLine)"
                            : "🟢 UPnP Рендерер «\(dmrName)»: поток Bit-Perfect PCM (доступен HQ NOS PCM до \(maxPCMKhz) кГц)\(preDspChainLine)"
                    }
                }
                dspStatusLabel.textColor = .systemGreen
            } else if isRoomEQActive, let prof = activeRoomProfile {
                dspStatusLabel.stringValue = String(
                    format: isEn
                        ? "🟢 Local output + 64-bit Auto-PEQ '%@'%@ (%d bands, Preamp %.1f dB)"
                        : "🟢 Локальный вывод + 64-bit Auto-PEQ комнаты «%@»%@ (%d полос, Preamp %.1f дБ)",
                    prof.name, drcSuffix, prof.eqBands.count, prof.preampGainDB
                )
                dspStatusLabel.textColor = .systemGreen
            } else if activeDRCMode.isEnabled {
                dspStatusLabel.stringValue = isEn
                    ? "🟢 Local output + 64-bit Late-Night DRC '\(activeDRCMode.title(isEnglish: isEn))'"
                    : "🟢 Локальный вывод + 64-bit Ночной режим DRC «\(activeDRCMode.title(isEnglish: isEn))»"
                dspStatusLabel.textColor = .systemGreen
            } else {
                dspStatusLabel.stringValue = isEn
                    ? "DSP Status: Bit-Perfect Passthrough (bit-exact transfer without oversampling)\(preDspChainLine)"
                    : "Статус DSP: Bit-Perfect Passthrough (побитовая передача без оверсэмплинга)\(preDspChainLine)"
                dspStatusLabel.textColor = .secondaryLabelColor
            }
        } else if tel.isRunning {
            let hogStr = tel.isHogModeActive ? "Hog Mode" : "Shared"
            let intStr = tel.isIntegerModeActive ? "Integer" : "Float"
            let cpuStr = String(format: "%.1f%%", tel.processingLoadPercent)
            let bufStr = String(format: "%.0f%%", tel.ringBufferFillPercent)
            let dmrName = activeDLNARenderer?.friendlyName ?? "UPnP DMR"
            let containerExt = activeDLNARenderer?.preferredDSDContainer.rawValue ?? "dff"
            if tel.activeMode == .sdmDoP {
                let mhz = Double(tel.outputSampleRateHz) / 1_000_000.0
                let dopKhz = Double(tel.dopCarrierRateHz) / 1_000.0
                let effectiveDSDMult: Int = {
                    if tel.outputSampleRateHz >= 2_822_400 {
                        let gridBase = (tel.outputSampleRateHz % 48_000 == 0) ? 48_000 : 44_100
                        return max(64, tel.outputSampleRateHz / gridBase)
                    }
                    return cfg.dsdRate.rawValue
                }()
                let cfgBr = cfg.trellisOrder.radix4BranchCount
                let activeBr = tel.activeTrellisBranches > 0 ? tel.activeTrellisBranches : cfgBr
                let branchLabel: String = {
                    if tel.isTrellisGovernorActive && activeBr < cfgBr {
                        return isEn ? "\(activeBr)/\(cfgBr) branches" : "\(activeBr)/\(cfgBr) ветвей"
                    }
                    return isEn ? "\(activeBr) branches" : "\(activeBr) \(activeBr == 4 ? "ветви" : "ветвей")"
                }()
                if isUPnPNativeDSD {
                    if activeDLNARenderer?.isSDMLink == true {
                        let sdmTel = SDMLinkTransportManager.shared.latestTelemetry()
                        let sdmMode = (sdmTel?.isUDPIsoMode ?? (activeDLNARenderer?.sdmLink?.supportsUDPIso == true)) ? "UDP-ISO" : "TCP"
                        let isNativeWire = sdmTel?.wireFormat.isNativeDSD ?? (activeDLNARenderer?.supportsNativeDSD == true)
                        if isNativeWire {
                            let wireStr = (sdmTel?.wireFormat ?? activeDLNARenderer?.sdmLink?.preferredNativeDSDWireFormat ?? .dsdU32BE).tokenName.uppercased()
                            dspStatusLabel.stringValue = String(
                                format: isEn
                                    ? "🟢 SDM-Link %@ Native DSD%d (%.2f MHz • %@ • %@)%@\nEndpoint: %@ • CPU %@ • ALSA %@"
                                    : "🟢 SDM-Link %@ Native DSD%d (%.2f МГц • %@ • %@)%@\nЭндпоинт: %@ • CPU %@ • ALSA %@",
                                sdmMode, effectiveDSDMult, mhz, wireStr, branchLabel, preDspChainLine, dmrName, cpuStr, bufStr
                            )
                        } else {
                            dspStatusLabel.stringValue = String(
                                format: isEn
                                    ? "🟢 SDM-Link %@ DoP DSD%d (%.2f MHz / DoP %.1f kHz • %@)%@\nEndpoint: %@ • CPU %@ • ALSA %@"
                                    : "🟢 SDM-Link %@ DoP DSD%d (%.2f МГц / DoP %.1f кГц • %@)%@\nЭндпоинт: %@ • CPU %@ • ALSA %@",
                                sdmMode, effectiveDSDMult, mhz, dopKhz, branchLabel, preDspChainLine, dmrName, cpuStr, bufStr
                            )
                        }
                    } else {
                        dspStatusLabel.stringValue = String(
                            format: isEn
                                ? "🟢 UPnP Native DSD%d (%.2f MHz • .%@ • %@)%@\nRenderer: %@ • CPU %@"
                                : "🟢 UPnP Native DSD%d (%.2f МГц • .%@ • %@)%@\nРендерер: %@ • CPU %@",
                            effectiveDSDMult, mhz, containerExt, branchLabel, preDspChainLine, dmrName, cpuStr
                        )
                    }
                } else {
                    dspStatusLabel.stringValue = String(
                        format: isEn
                            ? "🟢 DSD%d (%.2f MHz / DoP %.1f kHz • %@)%@\nTransport: %@ • %@ • CPU %@ • Buffer %@"
                            : "🟢 DSD%d (%.2f МГц / DoP %.1f кГц • %@)%@\nТранспорт: %@ • %@ • CPU %@ • Буфер %@",
                        effectiveDSDMult, mhz, dopKhz, branchLabel, preDspChainLine, hogStr, intStr, cpuStr, bufStr
                    )
                }
            } else {
                let khz = Double(tel.outputSampleRateHz) / 1_000.0
                let tapsTag = (cfg.oversamplerBackend == .metalOverlapSave) ? "262k" : "64k"
                let zohTag = cfg.zohCompensationEnabled ? " • ZOH" : ""
                let hybridTag = (cfg.mode == .sdmDoP) ? "DXD Bypass • " : ""
                if isUPnPNativeDSD {
                    if activeDLNARenderer?.isSDMLink == true {
                        let sdmTel = SDMLinkTransportManager.shared.latestTelemetry()
                        let sdmMode = (sdmTel?.isUDPIsoMode ?? (activeDLNARenderer?.sdmLink?.supportsUDPIso == true)) ? "UDP-ISO" : "TCP"
                        let wireStr = (sdmTel?.wireFormat ?? .s32LE).tokenName.uppercased()
                        dspStatusLabel.stringValue = String(
                            format: isEn
                                ? "🟢 SDM-Link %@ HQ NOS PCM %.1f kHz (%@ • %@%@ • %@%@)%@\nEndpoint: %@ • CPU %@ • ALSA %@"
                                : "🟢 SDM-Link %@ HQ NOS PCM %.1f кГц (%@ • %@%@ • %@%@)%@\nЭндпоинт: %@ • CPU %@ • ALSA %@",
                            sdmMode, khz, wireStr, hybridTag, cfg.nosDitherMode.shortBadgeName, tapsTag, zohTag, preDspChainLine, dmrName, cpuStr, bufStr
                        )
                    } else {
                        dspStatusLabel.stringValue = String(
                            format: isEn
                                ? "🟢 UPnP HQ NOS PCM %.1f kHz (24-bit WAV • %@%@ • %@%@)%@\nRenderer: %@ • CPU %@"
                                : "🟢 UPnP HQ NOS PCM %.1f кГц (24-bit WAV • %@%@ • %@%@)%@\nРендерер: %@ • CPU %@",
                            khz, hybridTag, cfg.nosDitherMode.shortBadgeName, tapsTag, zohTag, preDspChainLine, dmrName, cpuStr
                        )
                    }
                } else {
                    dspStatusLabel.stringValue = String(
                        format: isEn
                            ? "🟢 HQ NOS PCM %.1f kHz (%@%@ • %@%@)%@\nTransport: %@ • %@ • CPU %@ • Buffer %@"
                            : "🟢 HQ NOS PCM %.1f кГц (%@%@ • %@%@)%@\nТранспорт: %@ • %@ • CPU %@ • Буфер %@",
                        khz, hybridTag, cfg.nosDitherMode.shortBadgeName, tapsTag, zohTag, preDspChainLine, hogStr, intStr, cpuStr, bufStr
                    )
                }
            }
            dspStatusLabel.textColor = .systemGreen
        } else {
            dspStatusLabel.stringValue = isEn
                ? "🟠 DSP configured (waiting for Music.app audio stream)\(preDspChainLine)"
                : "🟠 DSP сконфигурирован (ожидание захвата аудиопотока Music.app)\(preDspChainLine)"
            dspStatusLabel.textColor = .systemOrange
        }

        refreshHiResBridgeControlsState()
        if dspStatusLabel.stringValue != prevDspStatusText && currentTab == .dsp {
            relayoutCurrentTabHeightIfVisible()
        }
    }

    internal func refreshHiResBridgeControlsState() {
        guard dspHiResBridgeInstallButton != nil, dspHiResBridgeStatusLabel != nil else { return }
        let isEn = SettingsTab.isEn
        let activeHogID = AudioEngineController.shared.activeHardwareOutputDeviceID
        let uiState = AMRHiResBridgeManager.shared.resolveUIState(activeHoggedDeviceID: activeHogID)

        let setSpinning: (Bool) -> Void = { [weak self] active in
            guard let spinner = self?.dspHiResBridgeSpinner else { return }
            if active {
                spinner.isHidden = false
                spinner.startAnimation(nil)
            } else {
                spinner.stopAnimation(nil)
                spinner.isHidden = true
            }
        }

        switch uiState {
        case .installing:
            setSpinning(true)
            dspHiResBridgeInstallButton.isHidden = false
            dspHiResBridgeInstallButton.title = isEn ? "Installing…" : "Установка…"
            dspHiResBridgeInstallButton.isEnabled = false
            dspHiResBridgeRemoveButton?.isHidden = true
            dspHiResBridgeRemoveButton?.isEnabled = false
            dspHiResBridgeStatusLabel.stringValue = isEn
                ? "⏳ Installing driver to /Library/Audio/Plug-Ins/HAL and reloading CoreAudio…"
                : "⏳ Установка драйвера в /Library/Audio/Plug-Ins/HAL и перезапуск CoreAudio…"
            dspHiResBridgeStatusLabel.textColor = .secondaryLabelColor

        case .uninstalling:
            setSpinning(true)
            dspHiResBridgeInstallButton.isHidden = true
            dspHiResBridgeInstallButton.isEnabled = false
            dspHiResBridgeRemoveButton?.isHidden = false
            dspHiResBridgeRemoveButton?.title = isEn ? "Uninstalling…" : "Удаление…"
            dspHiResBridgeRemoveButton?.isEnabled = false
            dspHiResBridgeStatusLabel.stringValue = isEn
                ? "⏳ Removing driver and reloading CoreAudio…"
                : "⏳ Удаление драйвера и перезапуск CoreAudio…"
            dspHiResBridgeStatusLabel.textColor = .secondaryLabelColor

        case .engagedInHogMode(let version, let sampleRateHz):
            setSpinning(false)
            dspHiResBridgeInstallButton.isHidden = false
            dspHiResBridgeInstallButton.title = isEn ? "✓ Installed (v\(version))" : "✓ Установлен (v\(version))"
            dspHiResBridgeInstallButton.isEnabled = false
            dspHiResBridgeRemoveButton?.isHidden = false
            dspHiResBridgeRemoveButton?.title = isEn ? "Uninstall…" : "Удалить драйвер…"
            dspHiResBridgeRemoveButton?.isEnabled = true
            let khzStr = String(format: "%.1f", sampleRateHz / 1000.0)
            let isDLNABridge = DLNADiscoveryManager.shared.hasActiveRenderer
            dspHiResBridgeStatusLabel.stringValue = isEn
                ? "🟢 Engaged in signal path: \(khzStr) kHz • 1:1 Bit-Perfect capture \(isDLNABridge ? "(UPnP / DLNA)" : "in Hog Mode")"
                : "🟢 Активен сейчас в тракте: \(khzStr) кГц • захват 1:1 без передискретизации \(isDLNABridge ? "(UPnP / DLNA)" : "в Hog Mode")"
            dspHiResBridgeStatusLabel.textColor = .systemGreen

        case .installedReady(let version):
            setSpinning(false)
            dspHiResBridgeInstallButton.isHidden = false
            dspHiResBridgeInstallButton.title = isEn ? "✓ Installed (v\(version))" : "✓ Установлен (v\(version))"
            dspHiResBridgeInstallButton.isEnabled = false
            dspHiResBridgeRemoveButton?.isHidden = false
            dspHiResBridgeRemoveButton?.title = isEn ? "Uninstall…" : "Удалить драйвер…"
            dspHiResBridgeRemoveButton?.isEnabled = true
            dspHiResBridgeStatusLabel.stringValue = isEn
                ? "🟢 Installed & ready (44.1–384 kHz) • Auto-engages only during DSP Hog Mode"
                : "🟢 Установлен и готов (44.1–384 кГц) • Включается автоматически при активном DSP Hog Mode"
            dspHiResBridgeStatusLabel.textColor = .systemGreen

        case .updateAvailable(let installedVer, let bundledVer, let isEngaged):
            setSpinning(false)
            dspHiResBridgeInstallButton.isHidden = false
            let sameMarketingVersion = (installedVer == bundledVer)
            dspHiResBridgeInstallButton.title = sameMarketingVersion
                ? (isEn ? "Update Driver…" : "Обновить драйвер…")
                : (isEn ? "Update to v\(bundledVer)…" : "Обновить до v\(bundledVer)…")
            dspHiResBridgeInstallButton.isEnabled = true
            dspHiResBridgeRemoveButton?.isHidden = false
            dspHiResBridgeRemoveButton?.title = isEn ? "Uninstall…" : "Удалить драйвер…"
            dspHiResBridgeRemoveButton?.isEnabled = true
            let modeNote = isEngaged
                ? (isEn ? "active in Hog Mode" : "работает в Hog Mode")
                : (isEn ? "loaded in CoreAudio" : "загружен в CoreAudio")
            dspHiResBridgeStatusLabel.stringValue = sameMarketingVersion
                ? (isEn
                    ? "🔵 Driver v\(installedVer) (\(modeNote)) • Driver code update available"
                    : "🔵 Драйвер v\(installedVer) (\(modeNote)) • Доступно обновление кода драйвера")
                : (isEn
                    ? "🔵 Driver v\(installedVer) (\(modeNote)) • Update v\(bundledVer) available"
                    : "🔵 Драйвер v\(installedVer) (\(modeNote)) • Доступно обновление до v\(bundledVer)")
            dspHiResBridgeStatusLabel.textColor = .systemBlue

        case .installedPendingReload(let version):
            setSpinning(false)
            dspHiResBridgeInstallButton.isHidden = false
            dspHiResBridgeInstallButton.title = isEn ? "Activate in CoreAudio…" : "Активировать в CoreAudio…"
            dspHiResBridgeInstallButton.isEnabled = true
            dspHiResBridgeRemoveButton?.isHidden = false
            dspHiResBridgeRemoveButton?.title = isEn ? "Uninstall…" : "Удалить драйвер…"
            dspHiResBridgeRemoveButton?.isEnabled = true
            dspHiResBridgeStatusLabel.stringValue = isEn
                ? "🟠 Driver files (v\(version)) are on disk, CoreAudio reload required"
                : "🟠 Файлы драйвера (v\(version)) на диске, требуется перезапуск CoreAudio"
            dspHiResBridgeStatusLabel.textColor = .systemOrange

        case .notInstalledUsingThirdParty(let deviceName, let maxRateHz):
            setSpinning(false)
            dspHiResBridgeInstallButton.isHidden = false
            dspHiResBridgeInstallButton.title = isEn ? "Install AMR Driver…" : "Установить драйвер AMR…"
            dspHiResBridgeInstallButton.isEnabled = true
            dspHiResBridgeRemoveButton?.isHidden = true
            dspHiResBridgeRemoveButton?.isEnabled = false
            let maxKhz = Int((maxRateHz / 1000.0).rounded())
            dspHiResBridgeStatusLabel.stringValue = isEn
                ? "ℹ️ AMR driver not installed (using third-party virtual bridge '\(deviceName)' up to \(maxKhz) kHz)"
                : "ℹ️ Драйвер AMR не установлен (доступен сторонний мост «\(deviceName)» до \(maxKhz) кГц)"
            dspHiResBridgeStatusLabel.textColor = .secondaryLabelColor

        case .notInstalled:
            setSpinning(false)
            dspHiResBridgeInstallButton.isHidden = false
            dspHiResBridgeInstallButton.title = isEn ? "Install Driver (192/384 kHz)…" : "Установить драйвер (192/384 кГц)…"
            dspHiResBridgeInstallButton.isEnabled = true
            dspHiResBridgeRemoveButton?.isHidden = true
            dspHiResBridgeRemoveButton?.isEnabled = false
            dspHiResBridgeStatusLabel.stringValue = isEn
                ? "🟠 Not installed: built-in Mac fallback caps 176.4 / 192 kHz tracks at 88.2 / 96 kHz in Hog Mode"
                : "🟠 Не установлен: в Hog Mode треки 176.4 / 192 кГц ограничены потолком 88.2 / 96 кГц динамиков Mac"
            dspHiResBridgeStatusLabel.textColor = .systemOrange
        }
    }

    @objc internal func installHiResBridgeDriverClicked() {
        guard AMRHiResBridgeManager.shared.currentOperation == .idle else { return }
        let isEn = SettingsTab.isEn
        dspHiResBridgeInstallButton.isEnabled = false
        dspHiResBridgeInstallButton.title = isEn ? "Installing…" : "Установка…"
        dspHiResBridgeRemoveButton?.isEnabled = false
        dspHiResBridgeRemoveButton?.isHidden = true
        dspHiResBridgeSpinner?.isHidden = false
        dspHiResBridgeSpinner?.startAnimation(nil)
        dspHiResBridgeStatusLabel.stringValue = isEn
            ? "⏳ Installing driver to /Library/Audio/Plug-Ins/HAL and reloading CoreAudio…"
            : "⏳ Установка драйвера в /Library/Audio/Plug-Ins/HAL и перезапуск CoreAudio…"
        dspHiResBridgeStatusLabel.textColor = .secondaryLabelColor

        Task { @MainActor in
            let outcome = await AMRHiResBridgeManager.shared.installBundledDriverWithAdminPrompt()
            self.refreshDSPControlsState()
            WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
            MenuManager.shared.updateMenuState()
            if case .failed(let message) = outcome, !message.isEmpty {
                self.dspHiResBridgeStatusLabel.stringValue = "❌ \(message)"
                self.dspHiResBridgeStatusLabel.textColor = .systemRed
            }
        }
    }

    @MainActor
    internal func promptToInstallHiResBridgeForDSPIfNeeded(selectedMode: DSPEngineMode) {
        guard selectedMode == .sdmDoP || selectedMode == .hqNOSPCM else { return }
        guard !DLNADiscoveryManager.shared.hasActiveRenderer else { return }
        guard !AMRHiResBridgeManager.shared.isBridgeLoadedInCoreAudio,
              AMRHiResBridgeManager.shared.currentOperation == .idle else {
            return
        }

        let isEn = SettingsTab.isEn
        let modeTitle = (selectedMode == .sdmDoP) ? "DSD (DoP)" : "HQ NOS PCM"
        let isPendingReload = AMRHiResBridgeManager.shared.isDriverInstalledOnDisk

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = isPendingReload
            ? (isEn
                ? "Activate AMR Hi-Res Driver for \(modeTitle)?"
                : "Активировать драйвер AMR Hi-Res для режима \(modeTitle)?")
            : (isEn
                ? "Install AMR Hi-Res Driver (192/384 kHz) for \(modeTitle)?"
                : "Установить драйвер AMR Hi-Res (192/384 кГц) для режима \(modeTitle)?")
        alert.informativeText = isEn
            ? "In \(modeTitle) mode, AMR locks your external DAC in Exclusive Hog Mode. Without the AMR Hi-Res Virtual Transport driver, macOS falls back to the built-in speaker clock (≤ 96 kHz), downsampling 176.4 / 192 kHz tracks in Music.app before DSP."
            : "В режиме \(modeTitle) внешний ЦАП захватывается монопольно (Hog Mode). Без виртуального транспорта AMR Hi-Res macOS переводит системный вывод на встроенные динамики Mac (≤ 96 кГц), из-за чего треки 176.4 / 192 кГц в Music.app урезаются вдвое ещё до DSP."
        alert.addButton(
            withTitle: isPendingReload
                ? (isEn ? "Activate Driver…" : "Активировать драйвер…")
                : (isEn ? "Install Driver…" : "Установить драйвер…")
        )
        alert.addButton(withTitle: isEn ? "Not Now" : "Позже")

        presentAlert(alert) { [weak self] response in
            guard let self = self, response == .alertFirstButtonReturn else { return }
            self.installHiResBridgeDriverClicked()
        }
    }

    @objc internal func removeHiResBridgeDriverClicked() {
        guard AMRHiResBridgeManager.shared.currentOperation == .idle else { return }
        let isEn = SettingsTab.isEn

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = isEn
            ? "Uninstall AMR Hi-Res Virtual Transport?"
            : "Удалить драйвер AMR Hi-Res Virtual Transport?"
        alert.informativeText = isEn
            ? "The driver will be removed from /Library/Audio/Plug-Ins/HAL and CoreAudio will briefly reload. Without it, 176.4 / 192 kHz tracks in Exclusive Hog Mode fall back to the 96 kHz built-in Mac clock."
            : "Пакет драйвера будет удалён из /Library/Audio/Plug-Ins/HAL с коротким перезапуском CoreAudio. Без него треки 176.4 / 192 кГц в режиме Hog Mode будут ограничены частотой 88.2 / 96 кГц встроенных динамиков Mac."
        alert.addButton(withTitle: isEn ? "Uninstall" : "Удалить")
        alert.addButton(withTitle: isEn ? "Cancel" : "Отмена")

        presentAlert(alert) { [weak self] response in
            guard let self = self, response == .alertFirstButtonReturn else { return }
            guard AMRHiResBridgeManager.shared.currentOperation == .idle else { return }

            self.dspHiResBridgeInstallButton.isEnabled = false
            self.dspHiResBridgeInstallButton.isHidden = true
            self.dspHiResBridgeRemoveButton?.isEnabled = false
            self.dspHiResBridgeRemoveButton?.title = isEn ? "Uninstalling…" : "Удаление…"
            self.dspHiResBridgeSpinner?.isHidden = false
            self.dspHiResBridgeSpinner?.startAnimation(nil)
            self.dspHiResBridgeStatusLabel.stringValue = isEn
                ? "⏳ Removing driver and reloading CoreAudio…"
                : "⏳ Удаление драйвера и перезапуск CoreAudio…"
            self.dspHiResBridgeStatusLabel.textColor = .secondaryLabelColor

            Task { @MainActor in
                let outcome = await AMRHiResBridgeManager.shared.uninstallDriverWithAdminPrompt()
                self.refreshDSPControlsState()
                WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
                WebSocketServer.shared.broadcastStatus(includeQueue: false)
                MenuManager.shared.updateMenuState()
                if case .failed(let message) = outcome, !message.isEmpty {
                    self.dspHiResBridgeStatusLabel.stringValue = "❌ \(message)"
                    self.dspHiResBridgeStatusLabel.textColor = .systemRed
                }
            }
        }
    }

    @discardableResult
    internal func applyDSPEngineModeRowActivation(
        mode: DSPEngineMode,
        clockPolicy: ClockGridPolicy,
        outAvail: AudioEngineController.USBDACAvailabilitySummary,
        isBlockedDLNA: Bool,
        isUPnPNativeDSD: Bool
    ) -> (isDSD: Bool, isNOS: Bool) {
        let canSelectMode = !isBlockedDLNA && outAvail.hasEligibleUSBDAC
        let isDSD = !isBlockedDLNA && outAvail.supportsDSDDoP && (mode == .sdmDoP)
        let isNOS = !isBlockedDLNA && outAvail.supportsNOS && (mode == .hqNOSPCM)
        let isActiveDSP = isDSD || isNOS
        let isNOSBranchEnabled = isNOS
        let isHogEnabled = isActiveDSP && !isUPnPNativeDSD

        dspModePopUp.isEnabled = canSelectMode
        dspEngineModeRow?.alphaValue = canSelectMode ? 1.0 : 0.42

        // Общие опции активного DSP (DSD и NOS)
        dspOversamplerPopUp.isEnabled = isActiveDSP
        dspHeadroomPopUp.autoenablesItems = false
        dspHeadroomPopUp.isEnabled = isActiveDSP
        for item in dspHeadroomPopUp.itemArray {
            let dbVal = (item.representedObject as? Double) ?? -3.5
            // В режиме 1-битного DSD SDM7 уровни выше -2.0 дБ (0.0 / -0.5 / -1.0 дБ) перегружают интеграторы 7-го порядка — доступны только для HQ NOS PCM
            item.isEnabled = isActiveDSP && (isNOS || dbVal <= -2.0)
        }
        dspIspSwitch.isEnabled = isActiveDSP
        for row in dspSharedEngineRows {
            row.alphaValue = isActiveDSP ? 1.0 : 0.38
        }
        dspHogSwitch.isEnabled = isHogEnabled
        dspHogModeRow?.alphaValue = isHogEnabled ? 1.0 : 0.38

        // Опции модулятора DSD 7EC (активны строго при выборе движка DSD)
        dspRatePopUp.isEnabled = isDSD
        dspProfilePopUp.isEnabled = isDSD
        dspTrellisPopUp.isEnabled = isDSD
        dspClockPolicyPopUp.isEnabled = isDSD
        dspIsiSwitch.isEnabled = isDSD
        for row in dspDsdOptionRows {
            row.alphaValue = isDSD ? 1.0 : 0.38
        }

        // Опции мультибитного R-2R NOS (активны при выборе HQ NOS PCM или гибридной сетки DSD 48k -> NOS)
        dspNosMaxRatePopUp?.isEnabled = isNOSBranchEnabled
        dspNosDitherPopUp.isEnabled = isNOSBranchEnabled
        dspZohSwitch?.isEnabled = isNOSBranchEnabled
        for row in dspNosOptionRows {
            row.alphaValue = isNOSBranchEnabled ? 1.0 : 0.38
        }

        return (isDSD, isNOS)
    }

    // MARK: - DSP Actions & Sheet Preset Dialogs

    @objc internal func dspSettingsControlChanged(_ sender: Any?) {
        let prevCfg = AudioEngineController.shared.latestStagedOrCurrentConfigurationSnapshot()
        var cfg = prevCfg
        let outAvail = AudioEngineController.shared.currentOutputDSPAvailability(targetDeviceUID: cfg.targetDeviceUID)
        let isUPnPNativeDSD = (outAvail.activeTransportType == "upnp_native_dsd")
        let isBlockedDLNA = DLNADiscoveryManager.shared.hasActiveRenderer && !isUPnPNativeDSD
        guard !isBlockedDLNA else {
            refreshDSPControlsState()
            return
        }

        if let modeRaw = dspModePopUp.selectedItem?.representedObject as? String,
           let mode = DSPEngineMode(rawValue: modeRaw) {
            guard outAvail.isModeSupported(mode) else {
                refreshDSPControlsState()
                return
            }
            cfg.mode = mode
        }
        let didSwitchEngineMode = ((sender as? NSPopUpButton) === dspModePopUp) && (prevCfg.mode != cfg.mode)
        let didSelectRateControl = ((sender as? NSPopUpButton) === dspRatePopUp)
        if let rate = DSDRateMultiplier(rawValue: dspRatePopUp.selectedTag()) {
            if !didSelectRateControl && cfg.dsdRate == .dsd512 && outAvail.maxDSDRate < 512 {
                // Preserve configured DSD512 for UPnP Native DSD when editing unrelated parameters on a local USB DAC
            } else if rate == .dsd512 && outAvail.maxDSDRate < 512 {
                cfg.dsdRate = .dsd256
            } else {
                cfg.dsdRate = rate
            }
        }
        if let prof = SDM7Profile(rawValue: dspProfilePopUp.selectedTag()) {
            cfg.profile = prof
        }
        if let trellis = TrellisOrder(rawValue: dspTrellisPopUp.selectedTag()) {
            cfg.trellisOrder = trellis
        }
        if let osRep = dspOversamplerPopUp.selectedItem?.representedObject as? String {
            switch osRep {
            case "metal:min":
                cfg.oversamplerBackend = .metalOverlapSave
                cfg.phaseMode = .minimumPhase
            case "metal:lin":
                cfg.oversamplerBackend = .metalOverlapSave
                cfg.phaseMode = .linearPhase
            case "amx:lin":
                cfg.oversamplerBackend = .accelerateAMX
                cfg.phaseMode = .linearPhase
            default:
                cfg.oversamplerBackend = .accelerateAMX
                cfg.phaseMode = .minimumPhase
            }
        }
        if let clockRaw = dspClockPolicyPopUp.selectedItem?.representedObject as? String,
           let pol = ClockGridPolicy(rawValue: clockRaw) {
            cfg.clockPolicy = pol
        }
        if let headroomVal = dspHeadroomPopUp.selectedItem?.representedObject as? Double {
            let popupUnchangedFromPrev = abs(headroomVal - prevCfg.headroomDB) < 0.05
            if didSwitchEngineMode && popupUnchangedFromPrev {
                if cfg.mode == .hqNOSPCM && (abs(headroomVal - (-3.5)) < 0.05 || abs(headroomVal - (-3.0)) < 0.05) {
                    cfg.headroomDB = -0.5
                } else if cfg.mode == .sdmDoP && headroomVal > -2.0 {
                    cfg.headroomDB = -3.5
                } else {
                    cfg.headroomDB = headroomVal
                }
            } else if cfg.mode == .sdmDoP && headroomVal > -2.0 {
                cfg.headroomDB = -3.5
            } else {
                cfg.headroomDB = headroomVal
            }
            if abs(cfg.headroomDB - headroomVal) >= 0.05,
               let matchItem = dspHeadroomPopUp.itemArray.first(where: {
                   guard let v = $0.representedObject as? Double else { return false }
                   return abs(v - cfg.headroomDB) < 0.05
               }) {
                dspHeadroomPopUp.select(matchItem)
            }
        }
        if let nosRatePop = dspNosMaxRatePopUp {
            let nosTag = nosRatePop.selectedTag()
            if nosTag >= 176_400 {
                cfg.maxNOSPCMRateHz = max(176_400, min(768_000, nosTag))
            }
        }
        if let ditherRaw = dspNosDitherPopUp.selectedItem?.representedObject as? String,
           let dm = NOSPCMDitherMode(rawValue: ditherRaw) {
            cfg.nosDitherMode = dm
        }
        cfg.isiRegularizerEnabled = (dspIsiSwitch.state == .on)
        if let zohBtn = dspZohSwitch {
            cfg.zohCompensationEnabled = (zohBtn.state == .on)
        }
        cfg.ispProtectionEnabled = (dspIspSwitch.state == .on)
        cfg.hogModeEnabled = (dspHogSwitch.state == .on)

        // Мгновенно активируем/приглушаем опции DSD vs NOS в UI, не дожидаясь асинхронного переключения HAL
        _ = applyDSPEngineModeRowActivation(
            mode: cfg.mode,
            clockPolicy: cfg.clockPolicy,
            outAvail: outAvail,
            isBlockedDLNA: isBlockedDLNA,
            isUPnPNativeDSD: isUPnPNativeDSD
        )

        let didSelectModeControl = ((sender as? NSPopUpButton) === dspModePopUp)
        if didSelectModeControl {
            pendingModeInstallPromptSelection = cfg.mode
        }

        let staged = AudioEngineController.shared.stageConfigurationUpdate(cfg)
        guard staged.shouldSpawnDrain else { return }

        Task {
            await AudioEngineController.shared.drainStagedConfigurationUpdates()
            let payload = WebSocketServer.buildDSPSettingsDictionary()
            WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: payload)
            WebSocketServer.shared.broadcastAudioDevices()
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
            await MainActor.run {
                self.refreshState()
                MenuManager.shared.updateMenuState()
                if let promptMode = self.pendingModeInstallPromptSelection {
                    self.pendingModeInstallPromptSelection = nil
                    self.promptToInstallHiResBridgeForDSPIfNeeded(selectedMode: promptMode)
                }
            }
        }
    }

    @objc internal func dspDeClipModeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let newMode = MasteringDeClipMode(rawValue: raw) else { return }
        MasteringRestorationService.shared.setDeClipMode(newMode)
        WebSocketServer.shared.broadcastEvent(name: "mastering_restoration_settings", data: MasteringRestorationService.shared.statusDictionary())
        WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
        MenuManager.shared.updateMenuState()
        refreshState()
    }

    @objc internal func dspDeEsserModeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let newMode = MasteringDeEsserMode(rawValue: raw) else { return }
        MasteringRestorationService.shared.setDeEsserMode(newMode)
        WebSocketServer.shared.broadcastEvent(name: "mastering_restoration_settings", data: MasteringRestorationService.shared.statusDictionary())
        WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
        MenuManager.shared.updateMenuState()
        refreshState()
    }

    @objc internal func dspLateNightModeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let newMode = LateNightDRCMode(rawValue: raw) else { return }
        LateNightDRCService.shared.setMode(newMode)
        WebSocketServer.shared.broadcastEvent(name: "late_night_drc_settings", data: LateNightDRCService.shared.statusDictionary())
        WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
        MenuManager.shared.updateMenuState()
        refreshState()
    }

    @objc internal func dspPresetSelectionChanged(_ sender: NSPopUpButton) {
        let cfg = AudioEngineController.shared.currentConfigurationSnapshot()
        let outAvail = AudioEngineController.shared.currentOutputDSPAvailability(targetDeviceUID: cfg.targetDeviceUID)
        let isBlockedDLNA = DLNADiscoveryManager.shared.hasActiveRenderer && (outAvail.activeTransportType != "upnp_native_dsd")
        guard !isBlockedDLNA else {
            refreshDSPControlsState()
            return
        }
        guard let presetID = sender.selectedItem?.representedObject as? String,
              presetID != DSPPresetManager.unsavedCustomPresetID else { return }
        if let targetPreset = DSPPresetManager.shared.preset(withID: presetID),
           targetPreset.configuration.mode != .bitPerfectPassthrough {
            guard outAvail.isModeSupported(targetPreset.configuration.mode, dsdRate: targetPreset.configuration.dsdRate) else {
                refreshDSPControlsState()
                return
            }
        }
        Task {
            guard let appliedPreset = await DSPPresetManager.shared.applyPreset(id: presetID) else { return }
            let payload = WebSocketServer.buildDSPSettingsDictionary()
            WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: payload)
            WebSocketServer.shared.broadcastAudioDevices()
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
            await MainActor.run {
                self.refreshState()
                MenuManager.shared.updateMenuState()
                self.promptToInstallHiResBridgeForDSPIfNeeded(selectedMode: appliedPreset.configuration.mode)
            }
        }
    }

    @objc internal func saveNewDSPPresetClicked() {
        let cfg = AudioEngineController.shared.currentConfigurationSnapshot()
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = isEn ? "Save New DSP Preset" : "Сохранить новый пресет DSP"
        alert.informativeText = isEn
            ? "Enter a preset name (\(DSPPresetManager.summarizeConfiguration(cfg))). It will immediately appear in the Web PWA and macOS menu bar:"
            : "Введите название пресета (\(DSPPresetManager.summarizeConfiguration(cfg))). Он сразу появится в Web PWA и верхнем меню macOS:"
        alert.addButton(withTitle: isEn ? "Save" : "Сохранить")
        alert.addButton(withTitle: isEn ? "Cancel" : "Отмена")

        let inputField = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        let defaultName: String
        switch cfg.mode {
        case .bitPerfectPassthrough:
            defaultName = isEn ? "Custom Bit-Perfect" : "Bit-Perfect Польз."
        case .sdmDoP:
            defaultName = isEn ? "My DSD\(cfg.dsdRate.rawValue) (\(cfg.profile.displayName))" : "Мой DSD\(cfg.dsdRate.rawValue) (\(cfg.profile.displayName))"
        case .hqNOSPCM:
            defaultName = isEn ? "My HQ NOS (\(cfg.nosDitherMode.displayName))" : "Мой HQ NOS (\(cfg.nosDitherMode.displayName))"
        }
        inputField.stringValue = defaultName
        inputField.placeholderString = isEn ? "e.g. Headphones DSD256 Super" : "Например: Наушники DSD256 Super"
        alert.accessoryView = inputField
        alert.window.initialFirstResponder = inputField

        presentAlert(alert) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            _ = DSPPresetManager.shared.saveCustomPreset(name: inputField.stringValue, configuration: cfg)
            self?.broadcastDSPPresetsChanged()
        }
    }

    @objc internal func updateSelectedDSPPresetClicked() {
        let cfg = AudioEngineController.shared.currentConfigurationSnapshot()
        guard let targetID = DSPPresetManager.shared.preferredCustomPresetID(),
              let existing = DSPPresetManager.shared.preset(withID: targetID),
              !existing.isBuiltIn else { return }

        _ = DSPPresetManager.shared.saveCustomPreset(
            name: existing.name,
            configuration: cfg,
            updatingPresetID: targetID
        )
        broadcastDSPPresetsChanged()
    }

    @objc internal func renameSelectedDSPPresetClicked() {
        let cfg = AudioEngineController.shared.currentConfigurationSnapshot()
        let candidateID = DSPPresetManager.shared.matchingPreset(for: cfg).flatMap { $0.isBuiltIn ? nil : $0.id }
            ?? DSPPresetManager.shared.preferredCustomPresetID()
        guard let targetID = candidateID,
              let existing = DSPPresetManager.shared.preset(withID: targetID),
              !existing.isBuiltIn else { return }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = isEn ? "Rename DSP Preset" : "Переименовать пресет DSP"
        alert.informativeText = isEn
            ? "Enter a new name for '\(existing.name)':"
            : "Укажите новое имя для пресета «\(existing.name)»:"
        alert.addButton(withTitle: isEn ? "Save" : "Сохранить")
        alert.addButton(withTitle: isEn ? "Cancel" : "Отмена")

        let inputField = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        inputField.stringValue = existing.name
        alert.accessoryView = inputField
        alert.window.initialFirstResponder = inputField

        presentAlert(alert) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            _ = DSPPresetManager.shared.renameCustomPreset(id: targetID, newName: inputField.stringValue)
            self?.broadcastDSPPresetsChanged()
        }
    }

    @objc internal func deleteSelectedDSPPresetClicked() {
        let cfg = AudioEngineController.shared.currentConfigurationSnapshot()
        let candidateID = DSPPresetManager.shared.matchingPreset(for: cfg).flatMap { $0.isBuiltIn ? nil : $0.id }
            ?? DSPPresetManager.shared.preferredCustomPresetID()
        guard let targetID = candidateID,
              let existing = DSPPresetManager.shared.preset(withID: targetID),
              !existing.isBuiltIn else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = isEn ? "Delete preset '\(existing.name)'?" : "Удалить пресет «\(existing.name)»?"
        alert.informativeText = isEn
            ? "The preset will be removed from macOS and Web PWA (current DSP parameters will remain active)."
            : "Пресет будет удалён из списка в macOS и Web PWA (текущие параметры DSP останутся активными)."
        alert.addButton(withTitle: isEn ? "Delete" : "Удалить")
        alert.addButton(withTitle: isEn ? "Cancel" : "Отмена")

        presentAlert(alert) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            _ = DSPPresetManager.shared.deleteCustomPreset(id: targetID)
            self?.broadcastDSPPresetsChanged()
        }
    }

    internal func broadcastDSPPresetsChanged() {
        let payload = WebSocketServer.buildDSPSettingsDictionary()
        WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: payload)
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
        refreshDSPControlsState()
        MenuManager.shared.updateMenuState()
    }
}
