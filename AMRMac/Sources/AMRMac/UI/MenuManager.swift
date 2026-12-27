//
//  MenuManager.swift
//  AMRMac
//
//  Menu Bar Status Item and quick menu for AMR — Audio & Music Remote
//

import AppKit
import Foundation
import CoreAudio

@MainActor
public final class MenuManager: NSObject {
    public static let shared = MenuManager()

    private var statusItem: NSStatusItem?
    private var animationFrame = 0
    private let iconAnimationFrames = ["waveform", "waveform.path.ecg", "dot.radiowaves.left.and.right"]

    private var clientCountItem: NSMenuItem?
    private var bitrateItem: NSMenuItem?
    private var dspMenuItem: NSMenuItem?
    private var roomMenuItem: NSMenuItem?
    private var musicAppItem: NSMenuItem?
    private var launchAtLoginItem: NSMenuItem?
    private var softwareUpdateItem: NSMenuItem?

    private override init() {
        super.init()
    }

    private var isEnglishUI: Bool {
        SettingsTab.isEn
    }

    public func setup() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "AMR — Audio & Music Remote")
            button.image?.isTemplate = true
        }

        buildMenu()
        updateMenuState()
    }

    private func buildMenu() {
        let menu = NSMenu()
        let isEn = isEnglishUI

        // 1. Header
        let headerItem = NSMenuItem(title: "AMR — Audio & Music Remote", action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        // 2. Client Counter
        let countItem = NSMenuItem(title: isEn ? "⚪ 0 clients connected" : "⚪ 0 клиентов подключено", action: nil, keyEquivalent: "")
        countItem.isEnabled = false
        self.clientCountItem = countItem
        menu.addItem(countItem)

        // 3. Bitrate & Quality Display
        let bitItem = NSMenuItem(title: isEn ? "🎵 Format: 44.1 kHz (Lossless)" : "🎵 Битрейт: 44.1 кГц (Lossless)", action: nil, keyEquivalent: "")
        bitItem.isEnabled = false
        self.bitrateItem = bitItem
        menu.addItem(bitItem)

        // 3b. Hybrid DSP Engine Presets Submenu
        let dspRoot = NSMenuItem(title: isEn ? "🎛️ DSP Preset: Bit-Perfect" : "🎛️ Пресет DSP: Bit-Perfect", action: nil, keyEquivalent: "")
        dspRoot.submenu = NSMenu()
        self.dspMenuItem = dspRoot
        menu.addItem(dspRoot)
        rebuildDSPPresetsSubmenu()

        // 3c. Room Acoustic Frequency Response (64-bit Auto-PEQ) Submenu
        let roomRoot = NSMenuItem(title: isEn ? "📐 Room EQ: Off" : "📐 АЧХ комнаты: Выкл", action: nil, keyEquivalent: "")
        roomRoot.submenu = NSMenu()
        self.roomMenuItem = roomRoot
        menu.addItem(roomRoot)
        rebuildRoomAcousticSubmenu()

        // 4. Music.app Status
        let mAppItem = NSMenuItem(title: isEn ? "Music.app: 🟢 Running" : "Music.app: 🟢 Запущен", action: #selector(toggleMusicAppClicked), keyEquivalent: "")
        mAppItem.target = self
        self.musicAppItem = mAppItem
        menu.addItem(mAppItem)

        menu.addItem(NSMenuItem.separator())

        // 5. Launch at Login
        LaunchAtLoginManager.shared.refreshStatus()
        let loginItem = NSMenuItem(title: isEn ? "Launch at Login" : "Запускать при входе в систему", action: #selector(toggleLaunchAtLoginClicked), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = LaunchAtLoginManager.shared.isEnabled ? .on : .off
        self.launchAtLoginItem = loginItem
        menu.addItem(loginItem)

        // 5b. Software Update Check / Notification
        let updateItem = NSMenuItem(
            title: isEn ? "🔄 Check for Updates..." : "🔄 Проверить обновления...",
            action: #selector(checkForUpdatesMenuClicked),
            keyEquivalent: ""
        )
        updateItem.target = self
        self.softwareUpdateItem = updateItem
        menu.addItem(updateItem)

        // 6. Dedicated Settings Window
        let settingsItem = NSMenuItem(title: isEn ? "⚙️ Settings..." : "⚙️ Настройки...", action: #selector(openSettingsClicked), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(NSMenuItem.separator())

        // 7. Quit
        let quitItem = NSMenuItem(title: isEn ? "Quit Audio & Music Remote" : "Завершить Audio & Music Remote", action: #selector(quitClicked), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem?.menu = menu
    }

    public func updateClientCount(_ count: Int) {
        let isEn = isEnglishUI
        let pending = ClientDeviceManager.shared.pendingCount
        if pending > 0 {
            clientCountItem?.isEnabled = true
            clientCountItem?.target = self
            clientCountItem?.action = #selector(openSettingsClicked)
            if isEn {
                clientCountItem?.title = "🟠 \(pending) \(pending == 1 ? "device awaiting" : "devices awaiting") authorization..."
            } else {
                clientCountItem?.title = "🟠 Ожидает авторизации: \(pending) устр. (Открыть...)"
            }
        } else if count > 0 {
            clientCountItem?.isEnabled = false
            clientCountItem?.action = nil
            if isEn {
                clientCountItem?.title = "🟢 \(count) Web/PWA \(count == 1 ? "client" : "clients") connected"
            } else {
                let mod10 = count % 10
                let mod100 = count % 100
                let word = (mod10 == 1 && mod100 != 11)
                    ? "клиент подключён"
                    : ((mod10 >= 2 && mod10 <= 4 && (mod100 < 10 || mod100 >= 20)) ? "клиента подключено" : "клиентов подключено")
                clientCountItem?.title = "🟢 \(count) Web/PWA \(word)"
            }
        } else {
            clientCountItem?.isEnabled = false
            clientCountItem?.action = nil
            clientCountItem?.title = isEn ? "⚪ No connected clients" : "⚪ Нет подключенных клиентов"
        }
    }

    public func updateMenuState(with status: PlayerStatus? = nil) {
        // Never block @MainActor with synchronous AppleScript / ScriptingBridge IPC
        let st = status ?? PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.lastPlayerStatusCache?.status }
        let isPlaying = (st?.playerState == "playing")
        let isEn = isEnglishUI
        let hasActiveDLNA = DLNADiscoveryManager.shared.hasActiveRenderer
        let dspCfg = AudioEngineController.shared.currentConfigurationSnapshot()
        let dspTel = AudioEngineController.shared.latestTelemetrySnapshot()
        let outAvail = AudioEngineController.shared.currentOutputDSPAvailability(targetDeviceUID: dspCfg.targetDeviceUID)

        // 1. Animated icon and Frequency & Bitrate in Menu Bar
        if let button = statusItem?.button {
            if isPlaying {
                animationFrame = (animationFrame + 1) % iconAnimationFrames.count
                let symbolName = iconAnimationFrames[animationFrame]
                button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "AMR — Audio & Music Remote")
            } else {
                button.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "AMR — Audio & Music Remote")
            }
            button.image?.isTemplate = true
            button.imagePosition = .imageLeading
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)

            // Frequency and Bit Depth directly next to icon (lock-free / IPC-free on Main Thread)
            let rate: Double
            let bitDepth: Int
            if let detected = BitPerfectLogMonitor.shared.currentDetectedSampleRate {
                rate = detected
                bitDepth = BitPerfectLogMonitor.shared.currentDetectedBitDepth ?? (rate >= 48000.0 ? 24 : 16)
            } else if let trackRate = st?.track?.sampleRate, trackRate > 0 {
                rate = Double(trackRate)
                bitDepth = st?.track?.bitDepth ?? (rate >= 48000.0 ? 24 : 16)
            } else if let devRate = st?.audioDeviceSampleRate, devRate > 0 {
                rate = devRate
                bitDepth = st?.audioDeviceBitDepth ?? (rate >= 48000.0 ? 24 : 16)
            } else if let curDev = CoreAudioDeviceManager.shared.getOutputDevices().first(where: { $0.isDefault }) {
                rate = curDev.currentSampleRate
                bitDepth = 24
            } else {
                rate = 44100.0
                bitDepth = 16
            }

            let isUPnPNativeDSD = (outAvail.activeTransportType == "upnp_native_dsd")
            let isBlockedDLNA = hasActiveDLNA && !isUPnPNativeDSD
            let isModeAllowed = !isBlockedDLNA && outAvail.isModeSupported(dspCfg.mode)
            let effectiveBadgeMode: DSPEngineMode = {
                guard isModeAllowed else { return .bitPerfectPassthrough }
                if dspTel.isRunning && dspTel.activeMode != .bitPerfectPassthrough {
                    return dspTel.activeMode
                }
                return dspCfg.mode
            }()
            if effectiveBadgeMode == .sdmDoP {
                let profShort = dspCfg.profile == .transient ? "7EC-T" : (dspCfg.profile == .balanced ? "7EC-B" : "7EC-S")
                let effDSDMult: Int = {
                    if dspTel.isRunning && dspTel.outputSampleRateHz >= 2_822_400 {
                        let gridBase = (dspTel.outputSampleRateHz % 48_000 == 0) ? 48_000 : 44_100
                        return max(64, dspTel.outputSampleRateHz / gridBase)
                    }
                    if outAvail.maxDSDRate >= 64 {
                        return min(dspCfg.dsdRate.rawValue, outAvail.maxDSDRate)
                    }
                    return min(256, dspCfg.dsdRate.rawValue)
                }()
                let updTag = SoftwareUpdateService.shared.isUpdateAvailable ? " • ⬆️" : ""
                button.title = " DSD\(effDSDMult) • \(profShort)\(updTag)"
            } else if effectiveBadgeMode == .hqNOSPCM {
                let nosShort: String = {
                    switch dspCfg.nosDitherMode {
                    case .lns15:      return "LNS15"
                    case .lns15R2R20: return "LNS15 20b"
                    case .ns9R2R20:   return "NS9 20b"
                    case .tpdf:       return "TPDF"
                    }
                }()
                let updTag = SoftwareUpdateService.shared.isUpdateAvailable ? " • ⬆️" : ""
                button.title = " NOS • \(nosShort)\(updTag)"
            } else {
                let khz = rate / 1000.0
                let khzStr = (khz.truncatingRemainder(dividingBy: 1) == 0) ? String(format: "%.0f", khz) : String(format: "%.1f", khz)
                let updTag = SoftwareUpdateService.shared.isUpdateAvailable ? " • ⬆️" : ""
                button.title = isEn ? " \(khzStr) kHz • \(bitDepth)-bit\(updTag)" : " \(khzStr) кГц • \(bitDepth) бит\(updTag)"
            }
        }

        // 2. Update Audio Format Display & DSP Submenu state
        let rawQualityDesc = BitPerfectLogMonitor.shared.currentQualityDescription
        let qualityDesc: String = {
            guard isEn else { return rawQualityDesc }
            return rawQualityDesc
                .replacingOccurrences(of: "кГц", with: "kHz")
                .replacingOccurrences(of: "-бит", with: "-bit")
                .replacingOccurrences(of: " бит", with: " bit")
                .replacingOccurrences(of: "Остановлен", with: "Stopped")
                .replacingOccurrences(of: "Буферизация", with: "Buffering")
                .replacingOccurrences(of: "Ожидание CDN", with: "Waiting for CDN")
                .replacingOccurrences(of: "Определение", with: "Detecting")
        }()
        bitrateItem?.title = isEn ? "🎵 Format: \(qualityDesc)" : "🎵 Формат: \(qualityDesc)"

        let isUPnPNativeDSD = (outAvail.activeTransportType == "upnp_native_dsd")
        let isBlockedDLNA = hasActiveDLNA && !isUPnPNativeDSD
        let isModeAllowed = !isBlockedDLNA && outAvail.isModeSupported(dspCfg.mode)
        var effectiveMenuDisplayCfg = dspCfg
        if effectiveMenuDisplayCfg.mode == .sdmDoP,
           outAvail.maxDSDRate >= 64,
           effectiveMenuDisplayCfg.dsdRate.rawValue > outAvail.maxDSDRate,
           let clampedMult = DSDRateMultiplier(rawValue: outAvail.maxDSDRate) {
            effectiveMenuDisplayCfg.dsdRate = clampedMult
        }
        let activePreset = DSPPresetManager.shared.matchingPreset(for: effectiveMenuDisplayCfg)
        let dspTitle: String = {
            if isBlockedDLNA {
                return isEn ? "🎛️ DSP Preset: Off (BluOS / DLNA)" : "🎛️ Пресет DSP: Выкл (BluOS / DLNA)"
            }
            if !isModeAllowed || dspCfg.mode == .bitPerfectPassthrough {
                return isEn ? "🎛️ DSP Preset: Bit-Perfect" : "🎛️ Пресет DSP: Bit-Perfect"
            }
            if let activePreset, outAvail.isModeSupported(activePreset.configuration.mode, dsdRate: activePreset.configuration.dsdRate) {
                return "🎛️ DSP: \(activePreset.name)"
            }
            switch dspCfg.mode {
            case .bitPerfectPassthrough:
                return isEn ? "🎛️ DSP Preset: Bit-Perfect" : "🎛️ Пресет DSP: Bit-Perfect"
            case .sdmDoP:
                let effRate = outAvail.maxDSDRate >= 64 ? min(dspCfg.dsdRate.rawValue, outAvail.maxDSDRate) : min(256, dspCfg.dsdRate.rawValue)
                let protoTag = isUPnPNativeDSD ? "Native (UPnP)" : "DoP"
                return isEn ? "🎛️ DSP: DSD\(effRate) \(protoTag) (Custom)" : "🎛️ DSP: DSD\(effRate) \(protoTag) (Польз.)"
            case .hqNOSPCM:
                return isEn ? "🎛️ DSP: HQ NOS PCM (Custom)" : "🎛️ DSP: HQ NOS PCM (Польз.)"
            }
        }()
        dspMenuItem?.title = dspTitle
        rebuildDSPPresetsSubmenu(precomputedCfg: dspCfg, precomputedOutAvail: outAvail)

        let roomSvc = RoomAcousticService.shared
        let roomProfiles = roomSvc.allProfiles()
        if roomSvc.isCorrectionEnabled, let prof = roomSvc.activeProfile {
            roomMenuItem?.title = isEn ? "📐 Room EQ: \(prof.name)" : "📐 АЧХ комнаты: \(prof.name)"
        } else if !roomProfiles.isEmpty {
            roomMenuItem?.title = isEn ? "📐 Room EQ: Off" : "📐 АЧХ комнаты: Выкл"
        } else {
            roomMenuItem?.title = isEn ? "📐 Room EQ: No Profile" : "📐 АЧХ комнаты: Нет замера"
        }
        rebuildRoomAcousticSubmenu()

        // 3. Client Count
        updateClientCount(WebSocketServer.shared.clientCount)

        // 4. Music.app & Launch at Login status
        let isMusicRunning = MusicAppProvider.shared.isMusicAppRunning
        if isMusicRunning {
            musicAppItem?.title = isEn ? "Music.app: 🟢 Running" : "Music.app: 🟢 Запущен"
        } else {
            musicAppItem?.title = isEn ? "Music.app: ⚪ Launch" : "Music.app: ⚪ Запустить"
        }

        launchAtLoginItem?.state = LaunchAtLoginManager.shared.isEnabled ? .on : .off

        // 5. Software Update Menu Item State
        let swSvc = SoftwareUpdateService.shared
        let swStatus = swSvc.statusDictionary()
        let swPhase = swSvc.phase
        if swSvc.isUpdateAvailable, let rel = swSvc.latestRelease {
            switch swPhase {
            case .downloading:
                let pct = Int((((swStatus["progress"] as? Double) ?? 0.0) * 100.0).rounded())
                softwareUpdateItem?.title = isEn
                    ? "⏬ Downloading AMR v\(rel.version) (\(pct)%)..."
                    : "⏬ Загрузка AMR v\(rel.version) (\(pct)%)..."
            case .verifying, .installing, .restarting:
                softwareUpdateItem?.title = isEn
                    ? "🔐 Installing AMR v\(rel.version)..."
                    : "🔐 Установка AMR v\(rel.version)..."
            default:
                softwareUpdateItem?.title = isEn
                    ? "⬆️ Update Available: AMR v\(rel.version)..."
                    : "⬆️ Доступно обновление: AMR v\(rel.version)..."
            }
        } else if swPhase == .checking {
            softwareUpdateItem?.title = isEn ? "🔄 Checking for Updates..." : "🔄 Проверка обновлений..."
        } else {
            softwareUpdateItem?.title = isEn ? "🔄 Check for Updates..." : "🔄 Проверить обновления..."
        }
    }

    // MARK: - Actions

    @objc private func toggleMusicAppClicked() {
        if !MusicAppProvider.shared.isMusicAppRunning {
            MusicAppProvider.shared.launchMusicApp { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self?.updateMenuState()
                }
            }
        }
    }

    @objc private func toggleLaunchAtLoginClicked() {
        let newState = !LaunchAtLoginManager.shared.isEnabled
        _ = LaunchAtLoginManager.shared.setEnabled(newState)
        LaunchAtLoginManager.shared.refreshStatus()
        updateMenuState()
    }

    @objc private func openSettingsClicked() {
        SettingsWindow.shared.show()
    }

    @objc private func checkForUpdatesMenuClicked() {
        SettingsWindow.shared.show(tab: .general)
        let swSvc = SoftwareUpdateService.shared
        let busyPhases: Set<SoftwareUpdatePhase> = [.checking, .downloading, .verifying, .installing, .restarting]
        if !swSvc.isUpdateAvailable && !busyPhases.contains(swSvc.phase) {
            Task.detached(priority: .userInitiated) {
                _ = await SoftwareUpdateService.shared.checkForUpdates(userInitiated: true)
            }
        }
    }

    @objc private func openDSPSettingsClicked() {
        SettingsWindow.shared.show(tab: .dsp)
    }

    private func rebuildDSPPresetsSubmenu(
        precomputedCfg: EngineConfiguration? = nil,
        precomputedOutAvail: AudioEngineController.USBDACAvailabilitySummary? = nil
    ) {
        guard let dspSub = dspMenuItem?.submenu else { return }
        dspSub.removeAllItems()

        let isEn = isEnglishUI
        let hasActiveDLNA = DLNADiscoveryManager.shared.hasActiveRenderer
        let cfg = precomputedCfg ?? AudioEngineController.shared.currentConfigurationSnapshot()
        let outAvail = precomputedOutAvail ?? AudioEngineController.shared.currentOutputDSPAvailability(targetDeviceUID: cfg.targetDeviceUID)
        let isUPnPNativeDSD = (outAvail.activeTransportType == "upnp_native_dsd")
        let isBlockedDLNA = hasActiveDLNA && !isUPnPNativeDSD
        var effectiveDisplayCfg = cfg
        if effectiveDisplayCfg.mode == .sdmDoP,
           outAvail.maxDSDRate >= 64,
           effectiveDisplayCfg.dsdRate.rawValue > outAvail.maxDSDRate,
           let clampedMult = DSDRateMultiplier(rawValue: outAvail.maxDSDRate) {
            effectiveDisplayCfg.dsdRate = clampedMult
        }
        let matched = DSPPresetManager.shared.matchingPreset(for: effectiveDisplayCfg)
        let builtIns = DSPPresetManager.builtInPresets
        let customs = DSPPresetManager.shared.customPresets()

        if isBlockedDLNA {
            let notice = NSMenuItem(
                title: isEn
                    ? "ℹ️ Unavailable on PCM-only BluOS / DLNA"
                    : "ℹ️ Недоступно при выводе на PCM-плеер BluOS / DLNA",
                action: nil,
                keyEquivalent: ""
            )
            notice.isEnabled = false
            dspSub.addItem(notice)
            dspSub.addItem(NSMenuItem.separator())
        } else if isUPnPNativeDSD {
            let activeDLNA = DLNADiscoveryManager.shared.getActiveRenderer()
            let dmrName = outAvail.eligibleDeviceName ?? "UPnP DMR"
            let maxDSD = outAvail.maxDSDRate
            let maxPCMKhz = (activeDLNA?.effectiveMaxPCMRateHz ?? 768_000) / 1_000
            let protoTag: String = {
                if activeDLNA?.isSDMLink == true {
                    return (activeDLNA?.sdmLink?.supportsUDPIso == true) ? "SDM-Link UDP-ISO" : "SDM-Link TCP"
                }
                return "UPnP Native DSD"
            }()
            let capSuffix: String = {
                if maxDSD >= 64 {
                    return isEn ? "up to DSD\(maxDSD)" : "до DSD\(maxDSD)"
                }
                return isEn ? "HQ NOS up to \(maxPCMKhz) kHz" : "HQ NOS до \(maxPCMKhz) кГц"
            }()
            let notice = NSMenuItem(
                title: isEn
                    ? "🟢 \(protoTag) Active: \(dmrName) (\(capSuffix))"
                    : "🟢 \(protoTag) активен: \(dmrName) (\(capSuffix))",
                action: nil,
                keyEquivalent: ""
            )
            notice.isEnabled = false
            dspSub.addItem(notice)
            dspSub.addItem(NSMenuItem.separator())
        } else if !outAvail.hasEligibleUSBDAC {
            let noticeTitle: String
            if let unselectedName = outAvail.unselectedConnectedDACName, !unselectedName.isEmpty {
                noticeTitle = isEn
                    ? "ℹ️ Select '\(unselectedName)' as Default Output for DSD / NOS"
                    : "ℹ️ Выберите «\(unselectedName)» выходом по умолчанию для DSD / NOS"
            } else {
                noticeTitle = isEn
                    ? "ℹ️ DSD / HQ NOS require an external USB DAC or Native-DSD UPnP DMR"
                    : "ℹ️ DSD / HQ NOS требуют внешний USB ЦАП или UPnP Native DSD рендерер"
            }
            let notice = NSMenuItem(
                title: noticeTitle,
                action: nil,
                keyEquivalent: ""
            )
            notice.isEnabled = false
            dspSub.addItem(notice)
            dspSub.addItem(NSMenuItem.separator())
        }

        let effectiveMatchedId: String? = (!isBlockedDLNA && outAvail.isModeSupported(cfg.mode))
            ? matched?.id
            : "builtin_passthrough"

        for preset in builtIns {
            let canUse = !isBlockedDLNA && outAvail.isModeSupported(preset.configuration.mode, dsdRate: preset.configuration.dsdRate)
            let item = NSMenuItem(
                title: preset.name,
                action: canUse ? #selector(selectDSPPresetMenuItem(_:)) : nil,
                keyEquivalent: ""
            )
            item.target = canUse ? self : nil
            item.isEnabled = canUse
            item.representedObject = preset.id
            item.toolTip = preset.subtitle
            item.state = (!isBlockedDLNA && effectiveMatchedId == preset.id) ? .on : .off
            dspSub.addItem(item)
        }

        if !customs.isEmpty {
            dspSub.addItem(NSMenuItem.separator())
            let header = NSMenuItem(title: isEn ? "Custom Presets" : "Пользовательские пресеты", action: nil, keyEquivalent: "")
            header.isEnabled = false
            dspSub.addItem(header)

            for preset in customs {
                let canUse = !isBlockedDLNA && outAvail.isModeSupported(preset.configuration.mode, dsdRate: preset.configuration.dsdRate)
                let item = NSMenuItem(
                    title: preset.name,
                    action: canUse ? #selector(selectDSPPresetMenuItem(_:)) : nil,
                    keyEquivalent: ""
                )
                item.target = canUse ? self : nil
                item.isEnabled = canUse
                item.representedObject = preset.id
                item.toolTip = preset.subtitle
                item.state = (!isBlockedDLNA && effectiveMatchedId == preset.id) ? .on : .off
                dspSub.addItem(item)
            }
        }

        if !isBlockedDLNA && outAvail.isModeSupported(cfg.mode) && matched == nil {
            dspSub.addItem(NSMenuItem.separator())
            let unsaved = NSMenuItem(
                title: "✏️ \(isEn ? "Custom (unsaved)" : "Пользовательский"): \(DSPPresetManager.summarizeConfiguration(effectiveDisplayCfg))",
                action: nil,
                keyEquivalent: ""
            )
            unsaved.state = .on
            unsaved.isEnabled = false
            dspSub.addItem(unsaved)
        }

        dspSub.addItem(NSMenuItem.separator())
        let itemOpenDSPSettings = NSMenuItem(
            title: isEn ? "⚙️ Manage DSP Presets..." : "⚙️ Управление пресетами DSP...",
            action: #selector(openDSPSettingsClicked),
            keyEquivalent: ""
        )
        itemOpenDSPSettings.target = self
        dspSub.addItem(itemOpenDSPSettings)
    }

    @objc private func selectDSPPresetMenuItem(_ sender: NSMenuItem) {
        let cfg = AudioEngineController.shared.currentConfigurationSnapshot()
        let outAvail = AudioEngineController.shared.currentOutputDSPAvailability(targetDeviceUID: cfg.targetDeviceUID)
        let isBlockedDLNA = DLNADiscoveryManager.shared.hasActiveRenderer && (outAvail.activeTransportType != "upnp_native_dsd")
        guard !isBlockedDLNA else {
            updateMenuState()
            return
        }
        guard let presetID = sender.representedObject as? String else { return }
        if let targetPreset = DSPPresetManager.shared.preset(withID: presetID),
           targetPreset.configuration.mode != .bitPerfectPassthrough,
           !outAvail.isModeSupported(targetPreset.configuration.mode, dsdRate: targetPreset.configuration.dsdRate) {
            updateMenuState()
            return
        }
        Task {
            guard await DSPPresetManager.shared.applyPreset(id: presetID) != nil else { return }
            let payload = WebSocketServer.buildDSPSettingsDictionary()
            WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: payload)
            WebSocketServer.shared.broadcastAudioDevices()
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
            await MainActor.run {
                self.updateMenuState()
                SettingsWindow.refreshIfVisible()
            }
        }
    }

    @objc private func quitClicked() {
        NSApp.terminate(nil)
    }

    private func rebuildRoomAcousticSubmenu() {
        guard let roomSub = roomMenuItem?.submenu else { return }
        roomSub.removeAllItems()

        let isEn = isEnglishUI
        let roomSvc = RoomAcousticService.shared
        let profiles = roomSvc.allProfiles()
        let activeProf = roomSvc.activeProfile
        let isEnabled = roomSvc.isCorrectionEnabled && activeProf != nil

        let toggleItem = NSMenuItem(
            title: isEn ? "Enable 64-bit Room Auto-PEQ" : "Включить коррекцию 64-bit Auto-PEQ",
            action: profiles.isEmpty ? nil : #selector(toggleRoomCorrectionMenuItem),
            keyEquivalent: ""
        )
        toggleItem.target = profiles.isEmpty ? nil : self
        toggleItem.isEnabled = !profiles.isEmpty
        toggleItem.state = isEnabled ? .on : .off
        roomSub.addItem(toggleItem)

        roomSub.addItem(NSMenuItem.separator())

        if profiles.isEmpty {
            let emptyItem = NSMenuItem(
                title: isEn
                    ? "ℹ️ Measure via iPhone / iPad Mic in PWA ('Signal Path')"
                    : "ℹ️ Замерьте микрофоном iPhone / iPad в PWA («Тракт сигнала»)",
                action: nil,
                keyEquivalent: ""
            )
            emptyItem.isEnabled = false
            roomSub.addItem(emptyItem)
        } else {
            let header = NSMenuItem(
                title: isEn ? "Measured Profiles (iCloud)" : "Профили замера АЧХ (iCloud)",
                action: nil,
                keyEquivalent: ""
            )
            header.isEnabled = false
            roomSub.addItem(header)

            for prof in profiles {
                let item = NSMenuItem(
                    title: String(
                        format: isEn ? "%@ (%d PEQ, %.1f dB)" : "%@ (%d PEQ, %.1f дБ)",
                        prof.name,
                        prof.eqBands.count,
                        prof.preampGainDB
                    ),
                    action: #selector(selectRoomProfileMenuItem(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = prof.id
                item.state = (activeProf?.id == prof.id) ? .on : .off
                roomSub.addItem(item)
            }
        }

        roomSub.addItem(NSMenuItem.separator())
        let openInspector = NSMenuItem(
            title: isEn ? "📈 Inspect Curve & DSP Settings..." : "📈 График АЧХ и настройки DSP...",
            action: #selector(openDSPSettingsClicked),
            keyEquivalent: ""
        )
        openInspector.target = self
        roomSub.addItem(openInspector)
    }

    @objc private func toggleRoomCorrectionMenuItem() {
        let next = !RoomAcousticService.shared.isCorrectionEnabled
        RoomAcousticService.shared.setCorrectionEnabled(next)
        WebSocketServer.shared.broadcastEvent(name: "room_acoustic_settings", data: RoomAcousticService.shared.statusDictionary())
        WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
        updateMenuState()
        SettingsWindow.refreshIfVisible()
    }

    @objc private func selectRoomProfileMenuItem(_ sender: NSMenuItem) {
        guard let profID = sender.representedObject as? String else { return }
        _ = RoomAcousticService.shared.selectProfile(id: profID)
        if !RoomAcousticService.shared.isCorrectionEnabled {
            RoomAcousticService.shared.setCorrectionEnabled(true)
        }
        WebSocketServer.shared.broadcastEvent(name: "room_acoustic_settings", data: RoomAcousticService.shared.statusDictionary())
        WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
        updateMenuState()
        SettingsWindow.refreshIfVisible()
    }
}
