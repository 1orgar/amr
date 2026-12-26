//
//  SettingsWindow+PlaybackAndAudio.swift
//  AMRMac
//
//  Playback tab builder and CoreAudio / Bit-Perfect / DAC Muting Guard /
//  Spectral Analyzer / DLNA renderer selection actions.
//

import AppKit
import CoreAudio

extension SettingsWindow {
    internal func buildPlaybackTabView() -> NSView {
        let isEn = SettingsTab.isEn

        devicePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        devicePopUp.controlSize = .regular
        devicePopUp.target = self
        devicePopUp.action = #selector(deviceSelectionChanged(_:))
        devicePopUp.widthAnchor.constraint(equalToConstant: 325).isActive = true

        sampleRatePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        sampleRatePopUp.controlSize = .regular
        sampleRatePopUp.target = self
        sampleRatePopUp.action = #selector(sampleRateSelectionChanged(_:))
        sampleRatePopUp.widthAnchor.constraint(equalToConstant: 190).isActive = true

        streamQualityLabel = makeStatusCaption(isEn ? "Current stream: 44.1 kHz (Lossless)" : "Текущий поток: 44.1 кГц (Lossless)")

        let rateRightStack = NSStackView(views: [sampleRatePopUp, streamQualityLabel])
        rateRightStack.orientation = .vertical
        rateRightStack.alignment = .leading
        rateRightStack.spacing = 5
        streamQualityLabel.widthAnchor.constraint(equalTo: rateRightStack.widthAnchor).isActive = true

        signalPathConfigButton = NSButton(
            title: isEn ? "Configure Signal Path Devices…" : "Настроить устройства тракта…",
            target: self,
            action: #selector(openSignalPathConfigClicked)
        )
        signalPathConfigButton.bezelStyle = .rounded
        signalPathConfigButton.controlSize = .regular

        signalPathSummaryLabel = makeStatusCaption(
            SignalPathTopologyStore.shared.summaryText(isEn: isEn)
        )
        let signalPathRightStack = NSStackView(views: [signalPathConfigButton, signalPathSummaryLabel])
        signalPathRightStack.orientation = .vertical
        signalPathRightStack.alignment = .leading
        signalPathRightStack.spacing = 4
        signalPathSummaryLabel.widthAnchor.constraint(equalTo: signalPathRightStack.widthAnchor).isActive = true

        bitPerfectSwitch = makeCheckbox(
            title: isEn ? "Automatic Bit-Perfect sample rate switching" : "Автоматическое переключение частоты ЦАП (Bit-Perfect)",
            action: #selector(bitPerfectToggled(_:))
        )
        stereoMasterSwitch = makeCheckbox(
            title: isEn ? "Enforce Stereo Master & Hi-Res 24/192 (disable Dolby Atmos)" : "Принудительный стерео-мастер и Hi-Res 24/192 (выкл. Dolby Atmos)",
            action: #selector(stereoMasterToggled(_:))
        )
        lockVolume100Switch = makeCheckbox(
            title: isEn ? "Lock Music.app volume at 100%" : "Фиксировать громкость Music.app на 100%",
            action: #selector(lockVolume100Toggled(_:))
        )
        dacMutingGuardSwitch = makeCheckbox(
            title: isEn ? "DAC relay muting guard:" : "Защита реле ЦАП (DAC Muting Guard):",
            action: #selector(dacMutingGuardToggled(_:))
        )

        dacMutingGuardPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        dacMutingGuardPopUp.controlSize = .regular
        dacMutingGuardPopUp.target = self
        dacMutingGuardPopUp.action = #selector(dacMutingGuardDurationChanged(_:))
        dacMutingGuardPopUp.widthAnchor.constraint(equalToConstant: 185).isActive = true
        let guardOptions: [(title: String, ms: Int)] = isEn
            ? [
                ("50 ms (Fast PLL)", 50),
                ("100 ms (Standard DAC)", 100),
                ("150 ms (Relay DAC)", 150),
                ("250 ms (R2R / Tube)", 250)
            ]
            : [
                ("50 мс (Быстрый PLL)", 50),
                ("100 мс (Стандарт ЦАП)", 100),
                ("150 мс (Реле ЦАП)", 150),
                ("250 мс (R2R / Лампа)", 250)
            ]
        for opt in guardOptions {
            dacMutingGuardPopUp.addItem(withTitle: opt.title)
            dacMutingGuardPopUp.lastItem?.tag = opt.ms
        }

        let dacGuardLine = NSStackView(views: [dacMutingGuardSwitch, dacMutingGuardPopUp])
        dacGuardLine.orientation = .horizontal
        dacGuardLine.alignment = .centerY
        dacGuardLine.spacing = 10

        let dacGuardDesc = makeIndentedSubcaptionContainer(
            makeMusicSubcaption(
                isEn
                    ? "Click-free micro-silence while the external DAC locks its PLL clock and relays on sample rate changes."
                    : "Бесщелчковая микро-пауза тишины на время перестройки PLL и реле ЦАП при смене частоты."
            )
        )
        let dacGuardStack = NSStackView(views: [dacGuardLine, dacGuardDesc])
        dacGuardStack.orientation = .vertical
        dacGuardStack.alignment = .leading
        dacGuardStack.spacing = 4
        dacGuardDesc.widthAnchor.constraint(equalTo: dacGuardStack.widthAnchor).isActive = true

        spectralAnalyzerSwitch = makeCheckbox(
            title: isEn ? "Real-time spectral integrity verifier (vDSP FFT)" : "Спектральный верификатор подлинности (vDSP FFT)",
            action: #selector(spectralAnalyzerToggled(_:))
        )
        discoverDLNASwitch = makeCheckbox(
            title: isEn ? "Discover external DLNA / BluOS network streamers" : "Искать сетевые стримеры DLNA / BluOS (Bluesound, WiiM)",
            action: #selector(discoverDLNAToggled(_:))
        )
        dlnaScanButton = NSButton(
            title: isEn ? "Scan" : "Найти",
            target: self,
            action: #selector(scanDLNADevicesClicked)
        )
        dlnaScanButton.bezelStyle = .rounded
        dlnaScanButton.controlSize = .regular

        let dlnaTopRow = NSStackView(views: [discoverDLNASwitch, dlnaScanButton])
        dlnaTopRow.orientation = .horizontal
        dlnaTopRow.alignment = .centerY
        dlnaTopRow.spacing = 10

        dlnaManualHostsField = NSTextField()
        dlnaManualHostsField.placeholderString = "192.168.1.20"
        dlnaManualHostsField.bezelStyle = .roundedBezel
        dlnaManualHostsField.controlSize = .regular
        dlnaManualHostsField.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        dlnaManualHostsField.widthAnchor.constraint(equalToConstant: 245).isActive = true
        dlnaManualHostsField.target = self
        dlnaManualHostsField.action = #selector(applyManualDLNAHostsClicked)

        dlnaApplyHostsButton = NSButton(
            title: isEn ? "Apply" : "Применить",
            target: self,
            action: #selector(applyManualDLNAHostsClicked)
        )
        dlnaApplyHostsButton.bezelStyle = .rounded
        dlnaApplyHostsButton.controlSize = .regular

        let dlnaManualStack = NSStackView(views: [dlnaManualHostsField, dlnaApplyHostsButton])
        dlnaManualStack.orientation = .horizontal
        dlnaManualStack.alignment = .centerY
        dlnaManualStack.spacing = 8

        dlnaStatusLabel = makeStatusCaption(isEn ? "DLNA Status: Disabled" : "Статус DLNA: Отключено")
        let dlnaStatusIndent = makeIndentedViewContainer(dlnaStatusLabel)
        let dlnaRightStack = NSStackView(views: [dlnaTopRow, dlnaStatusIndent])
        dlnaRightStack.orientation = .vertical
        dlnaRightStack.alignment = .leading
        dlnaRightStack.spacing = 5
        dlnaStatusIndent.widthAnchor.constraint(equalTo: dlnaRightStack.widthAnchor).isActive = true

        sdmLinkTransportSwitch = makeCheckbox(
            title: isEn
                ? "Use direct SDM-Link v1 transport (:49153) on compatible DMRs"
                : "Использовать прямой транспорт SDM-Link v1 (:49153) на найденных DMR",
            action: #selector(sdmLinkTransportToggled(_:))
        )
        let sdmTransportDesc = makeIndentedSubcaptionContainer(
            makeMusicSubcaption(
                isEn
                    ? "Disable to stream standard UPnP HTTP files (.dff / .dsf / .wav) via AVTransport on dual-stack DMRs."
                    : "Отключите, чтобы передавать на DMR стандартные потоковые файлы UPnP (.dff / .dsf / .wav) вместо SDM-Link."
            )
        )
        sdmLinkTransportStatusLabel = makeStatusCaption(
            isEn
                ? "No DMRs advertising SDM-Link discovered on the network yet"
                : "Устройств DMR с поддержкой SDM-Link в сети пока не обнаружено"
        )
        let sdmStatusIndent = makeIndentedViewContainer(sdmLinkTransportStatusLabel)
        let sdmLinkRightStack = NSStackView(views: [sdmLinkTransportSwitch, sdmTransportDesc, sdmStatusIndent])
        sdmLinkRightStack.orientation = .vertical
        sdmLinkRightStack.alignment = .leading
        sdmLinkRightStack.spacing = 4
        sdmTransportDesc.widthAnchor.constraint(equalTo: sdmLinkRightStack.widthAnchor).isActive = true
        sdmStatusIndent.widthAnchor.constraint(equalTo: sdmLinkRightStack.widthAnchor).isActive = true

        return makeMusicPreferencePage(sections: [
            [
                makeMusicControlRow(
                    category: isEn ? "Audio Output:" : "Аудиовыход:",
                    control: devicePopUp,
                    subtitle: isEn
                        ? "Select a local CoreAudio DAC or external DLNA / BluOS network renderer."
                        : "Выберите локальный ЦАП CoreAudio или внешний сетевой стример DLNA / BluOS."
                ),
                makeMusicTwoColumnRow(category: isEn ? "Sample Rate:" : "Частота ЦАП:", rightContent: rateRightStack, topLabelOffset: 3),
                makeMusicTwoColumnRow(category: isEn ? "Signal Path:" : "Тракт сигнала:", rightContent: signalPathRightStack, topLabelOffset: 2)
            ],
            [
                makeMusicCheckboxRow(
                    category: "Bit-Perfect:",
                    checkbox: bitPerfectSwitch,
                    subtitle: isEn
                        ? "Automatically match DAC sample rate & bit depth to ALAC and disable Music.app Smart Transition (AutoMix / Crossfade)."
                        : "Автоматически переключать частоту и разрядность ЦАП под поток ALAC и отключать умный переход (AutoMix / Crossfade) в Music.app."
                ),
                makeMusicCheckboxRow(
                    category: "",
                    checkbox: stereoMasterSwitch,
                    subtitle: isEn
                        ? "Keep Music.app set to Dolby Atmos = Off and Streaming = Hi-Res Lossless 24/192 to prevent hidden 48 kHz Spatial downmixes."
                        : "Держать в Music.app «Dolby Atmos: Выкл.» и стриминг «Hi-Res Lossless 24/192», исключая скрытый 48 кГц даунмикс на стерео-ЦАП."
                ),
                makeMusicCheckboxRow(
                    category: "",
                    checkbox: lockVolume100Switch,
                    subtitle: isEn
                        ? "Bypass digital mixer attenuation for bit-accurate output."
                        : "Побитовая передача сигнала без цифровой аттенюации программного микшера."
                ),
                makeMusicTwoColumnRow(category: "", rightContent: dacGuardStack, topLabelOffset: 2),
                makeMusicCheckboxRow(
                    category: "",
                    checkbox: spectralAnalyzerSwitch,
                    subtitle: isEn
                        ? "Analyze live audio bandwidth to detect upsampled lossy masters vs genuine Hi-Res."
                        : "Анализ спектра аудиопотока в реальном времени для проверки подлинности Hi-Res / Lossless."
                )
            ],
            [
                makeMusicTwoColumnRow(category: isEn ? "Network Audio:" : "Сетевой вывод:", rightContent: dlnaRightStack, topLabelOffset: 1),
                makeMusicTwoColumnRow(category: "SDM-Link:", rightContent: sdmLinkRightStack, topLabelOffset: 1),
                makeMusicControlRow(
                    category: isEn ? "Manual UPnP IP:" : "UPnP / DLNA IP:",
                    control: dlnaManualStack,
                    subtitle: isEn
                        ? "For renderers in another subnet / VLAN (comma-separated, e.g. 192.168.1.20). Sends direct unicast SSDP M-SEARCH to port 1900."
                        : "Для рендереров в другой подсети / VLAN (через запятую, напр. 192.168.1.20). Отправляет прямой unicast SSDP M-SEARCH на порт 1900."
                )
            ]
        ])
    }

    internal func populateSampleRates(for dev: AudioOutputDevice) {
        sampleRatePopUp.removeAllItems()
        let standardRates: [Double] = [44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000, 705600, 768000]
        var rates = Set(dev.availableSampleRates)
        for r in standardRates { rates.insert(r) }

        let unit = isEn ? "kHz" : "кГц"
        for rate in rates.sorted() {
            let khz = rate / 1000.0
            let title: String
            if khz == 352.8 {
                title = "352.8 \(unit) (DXD)"
            } else if khz.truncatingRemainder(dividingBy: 1) == 0 {
                title = String(format: "%.0f %@", khz, unit)
            } else {
                title = String(format: "%.1f %@", khz, unit)
            }
            sampleRatePopUp.addItem(withTitle: title)
            sampleRatePopUp.lastItem?.tag = Int(rate)
        }

        let curInt = Int(dev.currentSampleRate)
        if sampleRatePopUp.indexOfItem(withTag: curInt) != -1 {
            sampleRatePopUp.selectItem(withTag: curInt)
        }
    }

    internal func updateDLNAStatusLabel() {
        let isEn = SettingsTab.isEn
        let isEnabled = DLNADiscoveryManager.shared.isEnabled
        dlnaScanButton?.isEnabled = isEnabled
        dlnaManualHostsField?.isEnabled = isEnabled
        dlnaApplyHostsButton?.isEnabled = isEnabled

        if let field = dlnaManualHostsField {
            let isEditing = (window?.firstResponder as? NSTextView)?.delegate as? NSTextField === field
            if !isEditing {
                field.stringValue = DLNADiscoveryManager.shared.manualDLNAHosts.joined(separator: ", ")
            }
        }

        if isEnabled {
            let count = DLNADiscoveryManager.shared.getDiscoveredCount()
            dlnaStatusLabel.stringValue = isEn
                ? "🟢 DLNA / BluOS discovery active (devices found: \(count))"
                : "🟢 Поиск DLNA / BluOS активен (найдено устройств: \(count))"
            dlnaStatusLabel.textColor = .systemGreen
        } else {
            dlnaStatusLabel.stringValue = isEn
                ? "DLNA Status: External renderer discovery disabled"
                : "Статус DLNA: Поиск внешних рендереров отключен"
            dlnaStatusLabel.textColor = .secondaryLabelColor
        }

        let sdmEnabled = DLNADiscoveryManager.shared.isSDMLinkEnabled
        let sdmDMRs = isEnabled ? DLNADiscoveryManager.shared.discoveredSDMLinkDMRs : []
        sdmLinkTransportSwitch?.state = sdmEnabled ? .on : .off
        sdmLinkTransportSwitch?.isEnabled = isEnabled && (!sdmDMRs.isEmpty || !sdmEnabled)
        if let sdmLabel = sdmLinkTransportStatusLabel {
            if !isEnabled {
                sdmLabel.stringValue = isEn
                    ? "Enable DLNA discovery above to detect SDM-Link DMR endpoints"
                    : "Включите поиск DLNA выше для обнаружения DMR с поддержкой SDM-Link"
                sdmLabel.textColor = .secondaryLabelColor
            } else if !sdmDMRs.isEmpty {
                let names = sdmDMRs.map(\.friendlyName).joined(separator: ", ")
                if sdmEnabled {
                    sdmLabel.stringValue = isEn
                        ? "⚡️ SDM-Link detected on \(names) — direct :49153 transport active"
                        : "⚡️ Найден SDM-Link на \(names) — активен прямой протокол :49153"
                    sdmLabel.textColor = .systemGreen
                } else {
                    sdmLabel.stringValue = isEn
                        ? "📁 SDM-Link disabled on \(names) — streaming UPnP files (.dff / .dsf / .wav)"
                        : "📁 SDM-Link отключён для \(names) — используются потоковые файлы (.dff / .dsf / .wav)"
                    sdmLabel.textColor = .systemOrange
                }
            } else if !sdmEnabled {
                sdmLabel.stringValue = isEn
                    ? "📁 SDM-Link disabled — dual-stack DMRs will use UPnP file streams (.dff / .dsf / .wav)"
                    : "📁 SDM-Link отключён — для найденных DMR будут использоваться файлы (.dff / .dsf / .wav)"
                sdmLabel.textColor = .systemOrange
            } else {
                sdmLabel.stringValue = isEn
                    ? "No DMRs advertising SDM-Link discovered on the network yet"
                    : "Устройств DMR с поддержкой SDM-Link в сети пока не обнаружено"
                sdmLabel.textColor = .secondaryLabelColor
            }
        }
    }

    @objc internal func sdmLinkTransportToggled(_ sender: NSButton) {
        let enabled = (sender.state == .on)
        DLNADiscoveryManager.shared.setSDMLinkEnabled(enabled)
        refreshState()
        MenuManager.shared.updateMenuState()
    }

    @objc internal func scanDLNADevicesClicked() {
        let isEn = SettingsTab.isEn
        guard DLNADiscoveryManager.shared.isEnabled else { return }

        dlnaScanResetWorkItem?.cancel()
        dlnaStatusLabel.stringValue = isEn
            ? "🔍 Scanning multicast SSDP & manual UPnP hosts…"
            : "🔍 Поиск устройств (multicast SSDP + ручные IP)…"
        dlnaStatusLabel.textColor = .controlAccentColor

        DLNADiscoveryManager.shared.refreshDiscovery()

        let work = DispatchWorkItem { [weak self] in
            self?.performRefreshState()
        }
        dlnaScanResetWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    @objc internal func applyManualDLNAHostsClicked() {
        let isEn = SettingsTab.isEn
        guard let field = dlnaManualHostsField else { return }
        let raw = field.stringValue
        let parsed = DLNADiscoveryManager.parseManualHostList(raw)

        if !parsed.invalid.isEmpty {
            let badList = parsed.invalid.joined(separator: ", ")
            dlnaStatusLabel.stringValue = isEn
                ? "⚠️ Invalid LAN IP or URL: \(badList)"
                : "⚠️ Некорректный локальный IP или URL: \(badList)"
            dlnaStatusLabel.textColor = .systemOrange
            return
        }

        let saved = DLNADiscoveryManager.shared.setManualDLNAHosts(parsed.valid)
        field.stringValue = saved.joined(separator: ", ")

        if DLNADiscoveryManager.shared.isEnabled {
            dlnaScanResetWorkItem?.cancel()
            if saved.isEmpty {
                updateDLNAStatusLabel()
            } else {
                dlnaStatusLabel.stringValue = isEn
                    ? "🔍 Saved & probing \(saved.count) manual UPnP host(s)…"
                    : "🔍 Сохранено — опрос UPnP-хостов (\(saved.count))…"
                dlnaStatusLabel.textColor = .controlAccentColor
                let work = DispatchWorkItem { [weak self] in
                    self?.performRefreshState()
                }
                dlnaScanResetWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
            }
        }
    }

    internal func refreshSignalPathSummaryLabel() {
        guard signalPathSummaryLabel != nil else { return }
        let isEn = SettingsTab.isEn
        let activeTarget = SignalPathTopologyStore.resolveActiveOutputDevice()
        let ampCtrl = ExternalAmpTCPController.shared
        let hasAmp = PlaybackStateStore.shared.isVolumeLockedTo100 && ampCtrl.isEnabled
        let snap = SignalPathTopologyStore.shared.topology(forDeviceKey: activeTarget?.key)
        signalPathSummaryLabel.stringValue = SignalPathTopologyStore.shared.summaryText(
            forDeviceKey: activeTarget?.key,
            isEn: isEn,
            activeDacName: activeTarget?.name,
            hasExternalAmp: hasAmp,
            ampName: ampCtrl.profile.displayName
        )
        signalPathSummaryLabel.textColor = snap.hasActiveCustomization ? .labelColor : .secondaryLabelColor
    }

    @objc internal func deviceSelectionChanged(_ sender: NSPopUpButton) {
        guard let selectedItem = sender.selectedItem,
              let repObj = selectedItem.representedObject as? String else { return }

        if repObj.hasPrefix("dlna:") {
            if let renderer = DLNADiscoveryManager.shared.selectRenderer(uid: repObj) {
                NSLog("[SettingsWindow] Selected DLNA renderer: \(renderer.friendlyName)")
                Task.detached(priority: .userInitiated) {
                    await AudioEngineController.shared.suspendForDLNARouting()
                    let status = MusicBridge.shared.getPlayerStatus()
                    if status.isPlaying {
                        AudioProcessTapService.shared.startCapture()
                        if renderer.isSDMLink {
                            DLNADiscoveryManager.shared.play(forceStreamRefresh: true)
                        } else {
                            let (streamURL, imageURL, fullTitle, metadata) = DLNADiscoveryManager.shared.resolveStreamAndImageURLs()
                            DLNADiscoveryManager.shared.setAVTransportURI(uri: streamURL, metadata: metadata, imageURL: imageURL, title: fullTitle) { success, _ in
                                if success, !renderer.isBluOS {
                                    DLNADiscoveryManager.shared.sendTransportPlayOnly()
                                }
                            }
                        }
                    } else {
                        let isLossy = status.audioQuality.contains("AAC") || status.audioQuality.contains("MP3")
                        let targetRate = isLossy ? 44100 : (status.track?.sampleRate ?? 44100)
                        let targetDepth = isLossy ? 16 : (status.track?.bitDepth ?? (targetRate >= 48000 ? 24 : 16))
                        AudioProcessTapService.shared.setFormat(sampleRate: targetRate, bitDepth: targetDepth)
                    }

                    RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
                    WebSocketServer.shared.broadcastAudioDevices()
                    WebSocketServer.shared.broadcastStatus(includeQueue: false)
                    WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
                    WebSocketServer.shared.broadcastEvent(name: "room_acoustic_settings", data: RoomAcousticService.shared.statusDictionary())
                    await MainActor.run {
                        SettingsWindow.refreshIfVisible()
                        MenuManager.shared.updateMenuState()
                    }
                }
            }
        } else if repObj.hasPrefix("coreaudio:") {
            let idStr = repObj.replacingOccurrences(of: "coreaudio:", with: "")
            if let parsedId = UInt32(idStr) {
                let devID = AudioDeviceID(parsedId)
                let wasDSPConfigured = (AudioEngineController.shared.currentConfigurationSnapshot().mode != .bitPerfectPassthrough)
                let hadDLNA = DLNADiscoveryManager.shared.hasActiveRenderer
                if hadDLNA {
                    DLNADiscoveryManager.shared.stopPlayback()
                    DLNADiscoveryManager.shared.deselectRenderer()
                }
                let (wasMuted, restoreVol) = PlaybackStateStore.shared.withLock { () -> (Bool, Int) in
                    let m = PlaybackStateStore.shared.isDLNAMuted
                    let v = PlaybackStateStore.shared.preDLNAVolume > 0 ? PlaybackStateStore.shared.preDLNAVolume : 100
                    PlaybackStateStore.shared.isDLNAMuted = false
                    return (m, v)
                }
                _ = CoreAudioDeviceManager.shared.setDefaultOutputDevice(id: devID)
                Task.detached(priority: .userInitiated) {
                    if wasMuted || hadDLNA {
                        AudioProcessTapService.shared.setMutingGuardZeroFill(false)
                        if wasMuted {
                            Self.restoreMutedPlaybackVolume(restoreVol: restoreVol)
                        }
                    }
                    let postCfg = AudioEngineController.shared.currentConfigurationSnapshot()
                    if postCfg.mode != .bitPerfectPassthrough {
                        await AudioEngineController.shared.handleUserSelectedLocalDevice(id: devID)
                    } else if wasDSPConfigured {
                        await AudioEngineController.shared.stopPipeline(
                            restartTapAfterStop: false,
                            restorePreviousDeviceOutput: false,
                            committingPassthroughConfig: postCfg
                        )
                        _ = CoreAudioDeviceManager.shared.setDefaultOutputDevice(id: devID)
                    }
                    RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
                    if hadDLNA {
                        AudioProcessTapService.shared.reconcileCaptureAfterRouteChange()
                    }
                    WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
                    WebSocketServer.shared.broadcastAudioDevices()
                    WebSocketServer.shared.broadcastStatus(includeQueue: false)
                    WebSocketServer.shared.broadcastEvent(name: "room_acoustic_settings", data: RoomAcousticService.shared.statusDictionary())
                    await MainActor.run {
                        SettingsWindow.refreshIfVisible()
                        MenuManager.shared.updateMenuState()
                    }
                }
            }
        }

        refreshState()
        MenuManager.shared.updateMenuState()
    }

    @objc internal func sampleRateSelectionChanged(_ sender: NSPopUpButton) {
        guard !DLNADiscoveryManager.shared.hasActiveRenderer,
              AudioEngineController.shared.latestStagedOrCurrentConfigurationSnapshot().mode == .bitPerfectPassthrough,
              AudioEngineController.shared.activeHardwareOutputDeviceInfo == nil else {
            refreshState()
            return
        }
        let rate = Double(sender.selectedTag())
        let devID = AudioDeviceID(devicePopUp.selectedTag())
        _ = CoreAudioDeviceManager.shared.setSampleRate(rate, for: devID)
        MenuManager.shared.updateMenuState()
    }

    @objc internal func bitPerfectToggled(_ sender: NSButton) {
        let isEnabled = (sender.state == .on)
        BitPerfectLogMonitor.shared.isEnabled = isEnabled
        let isLocalDSPConfigured = (AudioEngineController.shared.latestStagedOrCurrentConfigurationSnapshot().mode != .bitPerfectPassthrough)
        sampleRatePopUp.isEnabled = !isEnabled
            && !isLocalDSPConfigured
            && (AudioEngineController.shared.activeHardwareOutputDeviceInfo == nil)
        MenuManager.shared.updateMenuState()
    }

    @objc internal func stereoMasterToggled(_ sender: NSButton) {
        let isEnabled = (sender.state == .on)
        BitPerfectLogMonitor.shared.isStereoMasterEnforcementEnabled = isEnabled
        DispatchQueue.global(qos: .userInitiated).async {
            PlaybackStateStore.shared.invalidateStatusCache()
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
        }
    }

    @objc internal func dacMutingGuardToggled(_ sender: NSButton) {
        let enabled = (sender.state == .on)
        CoreAudioDeviceManager.shared.isMutingGuardEnabled = enabled
        dacMutingGuardPopUp.isEnabled = enabled
        DispatchQueue.global(qos: .userInitiated).async {
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
        }
    }

    @objc internal func dacMutingGuardDurationChanged(_ sender: NSPopUpButton) {
        let ms = sender.selectedTag()
        if ms >= 30 && ms <= 500 {
            CoreAudioDeviceManager.shared.mutingGuardDurationMs = ms
            DispatchQueue.global(qos: .userInitiated).async {
                WebSocketServer.shared.broadcastStatus(includeQueue: false)
            }
        }
    }

    @objc internal func lockVolume100Toggled(_ sender: NSButton) {
        let enabled = (sender.state == .on)
        PlaybackStateStore.shared.isVolumeLockedTo100 = enabled
        refreshState()
        DispatchQueue.global(qos: .userInitiated).async {
            if enabled {
                PlaybackTransportController.shared.checkAndEnforceVolumeLock()
            }
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.lastPlayerStatusCache = nil
            }
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
        }
    }

    @objc internal func spectralAnalyzerToggled(_ sender: NSButton) {
        let enabled = (sender.state == .on)
        SpectralIntegrityAnalyzer.shared.isEnabled = enabled
        DispatchQueue.global(qos: .userInitiated).async {
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
        }
    }

    @objc internal func discoverDLNAToggled(_ sender: NSButton) {
        let isEnabled = (sender.state == .on)
        let wasDSPConfigured = (AudioEngineController.shared.currentConfigurationSnapshot().mode != .bitPerfectPassthrough)
        let hadActiveRenderer = !isEnabled && DLNADiscoveryManager.shared.hasActiveRenderer
        var wasMuted = false
        var restoreVol = 100
        if !isEnabled {
            if hadActiveRenderer {
                DLNADiscoveryManager.shared.stopPlayback()
                DLNADiscoveryManager.shared.deselectRenderer()
            }
            let muteState = PlaybackStateStore.shared.withLock { () -> (Bool, Int) in
                let m = PlaybackStateStore.shared.isDLNAMuted
                let v = PlaybackStateStore.shared.preDLNAVolume > 0 ? PlaybackStateStore.shared.preDLNAVolume : 100
                PlaybackStateStore.shared.isDLNAMuted = false
                return (m, v)
            }
            wasMuted = muteState.0
            restoreVol = muteState.1
            if wasMuted || hadActiveRenderer {
                AudioProcessTapService.shared.setMutingGuardZeroFill(false)
            }
        }
        DLNADiscoveryManager.shared.setEnabled(isEnabled)
        refreshState()

        let shouldRestoreVol = !isEnabled && wasMuted
        let targetRestoreVol = restoreVol
        let postCfg = AudioEngineController.shared.currentConfigurationSnapshot()
        let shouldResumeLocalDSP = !isEnabled && (postCfg.mode != .bitPerfectPassthrough)
        let shouldStopResetPipeline = !isEnabled && wasDSPConfigured && (postCfg.mode == .bitPerfectPassthrough)

        Task.detached(priority: .userInitiated) {
            if shouldRestoreVol {
                Self.restoreMutedPlaybackVolume(restoreVol: targetRestoreVol)
            }
            if shouldResumeLocalDSP {
                _ = await AudioEngineController.shared.startOrReconfigurePipeline()
            } else if shouldStopResetPipeline {
                await AudioEngineController.shared.stopPipeline(
                    restartTapAfterStop: false,
                    restorePreviousDeviceOutput: false,
                    committingPassthroughConfig: postCfg
                )
            }
            RoomAcousticService.shared.refreshLocalPassthroughEQPipeline()
            if hadActiveRenderer {
                AudioProcessTapService.shared.reconcileCaptureAfterRouteChange()
            }
            WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
            WebSocketServer.shared.broadcastAudioDevices()
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
            WebSocketServer.shared.broadcastEvent(name: "room_acoustic_settings", data: RoomAcousticService.shared.statusDictionary())
            await MainActor.run {
                SettingsWindow.refreshIfVisible()
                MenuManager.shared.updateMenuState()
            }
        }
    }

    nonisolated internal static func restoreMutedPlaybackVolume(restoreVol: Int) {
        if AudioDuckingController.shared.isDucked {
            let duckedVol = AudioDuckingController.shared.currentDuckedVolume
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.simulatedVolume = duckedVol
                PlaybackStateStore.shared.lastPlayerStatusCache = nil
            }
            if let app = MusicAppProvider.shared.getMusicApp() {
                app.soundVolume = duckedVol
            }
        } else if PlaybackStateStore.shared.isVolumeLockedTo100 {
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.lastPlayerStatusCache = nil
            }
            if let app = MusicAppProvider.shared.getMusicApp() {
                app.soundVolume = 100
            }
        } else {
            _ = MusicBridge.shared.setVolume(restoreVol)
        }
    }
}
