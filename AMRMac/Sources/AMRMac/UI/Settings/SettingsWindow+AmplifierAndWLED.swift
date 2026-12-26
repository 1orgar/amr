//
//  SettingsWindow+AmplifierAndWLED.swift
//  AMRMac
//
//  External Amplifier TCP Volume Control + Apple SoundCheck Normalization tab
//  and WLED DDP Ambilight lighting tab builders & actions.
//

import AppKit

extension SettingsWindow {
    // MARK: - Amplifier Tab

    internal func buildAmplifierTabView() -> NSView {
        let isEn = SettingsTab.isEn

        enableExtAmpSwitch = makeCheckbox(
            title: isEn ? "Control external amplifier volume over TCP" : "Управлять громкостью внешнего усилителя по TCP",
            action: #selector(extAmpEnabledToggled(_:))
        )
        extAmpSoundCheckSwitch = makeCheckbox(
            title: isEn ? "Track loudness normalization (Apple SoundCheck)" : "Нормализация громкости треков (Apple SoundCheck)",
            action: #selector(extAmpSoundCheckToggled(_:))
        )
        extAmpLowVolSmartNormSwitch = makeCheckbox(
            title: isEn ? "Smart normalization at low listening volume (< 40%)" : "Умная нормализация на низкой громкости (< 40%)",
            action: #selector(extAmpLowVolSmartNormToggled(_:))
        )
        extAmpCompressionCompSwitch = makeCheckbox(
            title: isEn ? "Dynamic compression compensation (Crest / Loudness War)" : "Компенсация динамического сжатия (Crest / Loudness War)",
            action: #selector(extAmpCompressionCompToggled(_:))
        )

        extAmpProfilePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        extAmpProfilePopUp.controlSize = .regular
        extAmpProfilePopUp.target = self
        extAmpProfilePopUp.action = #selector(extAmpProfileChanged(_:))
        extAmpProfilePopUp.widthAnchor.constraint(equalToConstant: 330).isActive = true
        for prof in ExternalAmpProfile.allCases {
            extAmpProfilePopUp.addItem(withTitle: prof.menuTitle)
            extAmpProfilePopUp.lastItem?.representedObject = prof.rawValue
        }

        extAmpIPField = NSTextField()
        extAmpIPField.placeholderString = "192.168.1.50"
        extAmpIPField.bezelStyle = .roundedBezel
        extAmpIPField.controlSize = .regular
        extAmpIPField.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        extAmpIPField.widthAnchor.constraint(equalToConstant: 128).isActive = true
        extAmpIPField.target = self
        extAmpIPField.action = #selector(saveExtAmpSettingsClicked)

        let portCaption = NSTextField(labelWithString: isEn ? "Port:" : "Порт:")
        portCaption.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        portCaption.textColor = .secondaryLabelColor

        extAmpPortField = NSTextField()
        extAmpPortField.placeholderString = "9590"
        extAmpPortField.bezelStyle = .roundedBezel
        extAmpPortField.controlSize = .regular
        extAmpPortField.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        extAmpPortField.alignment = .center
        extAmpPortField.widthAnchor.constraint(equalToConstant: 60).isActive = true
        extAmpPortField.target = self
        extAmpPortField.action = #selector(saveExtAmpSettingsClicked)

        extAmpMaxCapField = NSTextField()
        extAmpMaxCapField.placeholderString = "80"
        extAmpMaxCapField.bezelStyle = .roundedBezel
        extAmpMaxCapField.controlSize = .regular
        extAmpMaxCapField.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        extAmpMaxCapField.alignment = .center
        extAmpMaxCapField.widthAnchor.constraint(equalToConstant: 54).isActive = true
        extAmpMaxCapField.target = self
        extAmpMaxCapField.action = #selector(saveExtAmpSettingsClicked)

        extAmpMaxCapStepper = NSStepper()
        extAmpMaxCapStepper.minValue = 1
        extAmpMaxCapStepper.maxValue = 100
        extAmpMaxCapStepper.increment = 5
        extAmpMaxCapStepper.valueWraps = false
        extAmpMaxCapStepper.controlSize = .regular
        extAmpMaxCapStepper.target = self
        extAmpMaxCapStepper.action = #selector(extAmpMaxCapStepperChanged(_:))

        let percentSuffixLabel = NSTextField(labelWithString: isEn ? "% (slider range 0% — Max)" : "% (диапазон слайдера 0% — Макс)")
        percentSuffixLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        percentSuffixLabel.textColor = .secondaryLabelColor

        let extAmpMaxCapStack = NSStackView(views: [extAmpMaxCapField, extAmpMaxCapStepper, percentSuffixLabel])
        extAmpMaxCapStack.orientation = .horizontal
        extAmpMaxCapStack.alignment = .centerY
        extAmpMaxCapStack.spacing = 6

        saveExtAmpButton = NSButton(title: isEn ? "Apply" : "Применить", target: self, action: #selector(saveExtAmpSettingsClicked))
        saveExtAmpButton.bezelStyle = .rounded
        saveExtAmpButton.controlSize = .regular

        testExtAmpConnectionButton = NSButton(title: isEn ? "Test Connection" : "Проверить…", target: self, action: #selector(testExtAmpConnectionClicked))
        testExtAmpConnectionButton.bezelStyle = .rounded
        testExtAmpConnectionButton.controlSize = .regular

        let extAmpNetStack = NSStackView(views: [
            extAmpIPField,
            portCaption,
            extAmpPortField,
            saveExtAmpButton,
            testExtAmpConnectionButton
        ])
        extAmpNetStack.orientation = .horizontal
        extAmpNetStack.alignment = .centerY
        extAmpNetStack.spacing = 6

        extAmpAutoWakeSwitch = makeCheckbox(
            title: isEn ? "Power on amplifier when playback starts" : "Включать усилитель при начале воспроизведения",
            action: #selector(extAmpAutoWakeToggled(_:))
        )

        extAmpWarmupDelayPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        extAmpWarmupDelayPopUp.controlSize = .regular
        extAmpWarmupDelayPopUp.target = self
        extAmpWarmupDelayPopUp.action = #selector(extAmpWarmupDelayChanged(_:))
        extAmpWarmupDelayPopUp.widthAnchor.constraint(equalToConstant: 220).isActive = true
        let warmupOpts: [(title: String, seconds: Int)] = isEn
            ? [
                ("No delay (0 sec)", 0),
                ("2 seconds", 2),
                ("3 seconds", 3),
                ("5 seconds (Default)", 5),
                ("8 seconds", 8),
                ("10 seconds", 10),
                ("15 seconds (Tube / Class A)", 15),
                ("20 seconds", 20),
                ("30 seconds", 30)
            ]
            : [
                ("Без ожидания (0 сек)", 0),
                ("2 секунды", 2),
                ("3 секунды", 3),
                ("5 секунд (по умолчанию)", 5),
                ("8 секунд", 8),
                ("10 секунд", 10),
                ("15 секунд (лампы / Class A)", 15),
                ("20 секунд", 20),
                ("30 секунд", 30)
            ]
        for opt in warmupOpts {
            extAmpWarmupDelayPopUp.addItem(withTitle: opt.title)
            extAmpWarmupDelayPopUp.lastItem?.tag = opt.seconds
        }

        extAmpIdleStandbyPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        extAmpIdleStandbyPopUp.controlSize = .regular
        extAmpIdleStandbyPopUp.target = self
        extAmpIdleStandbyPopUp.action = #selector(extAmpIdleStandbyChanged(_:))
        extAmpIdleStandbyPopUp.widthAnchor.constraint(equalToConstant: 260).isActive = true
        let ampIdleOpts: [(title: String, seconds: Int)] = isEn
            ? [
                ("Never", 0),
                ("After 1 minute", 60),
                ("After 3 minutes", 180),
                ("After 5 minutes", 300),
                ("After 10 minutes", 600),
                ("After 15 minutes (Default)", 900),
                ("After 20 minutes", 1200),
                ("After 30 minutes", 1800),
                ("After 60 minutes", 3600)
            ]
            : [
                ("Никогда", 0),
                ("Через 1 минуту", 60),
                ("Через 3 минуты", 180),
                ("Через 5 минут", 300),
                ("Через 10 минут", 600),
                ("Через 15 минут (по умолчанию)", 900),
                ("Через 20 минут", 1200),
                ("Через 30 минут", 1800),
                ("Через 60 минут", 3600)
            ]
        for opt in ampIdleOpts {
            extAmpIdleStandbyPopUp.addItem(withTitle: opt.title)
            extAmpIdleStandbyPopUp.lastItem?.tag = opt.seconds
        }

        extAmpPowerOnButton = NSButton(
            title: isEn ? "Wake (Power On)" : "Включить",
            target: self,
            action: #selector(extAmpPowerOnClicked)
        )
        extAmpPowerOnButton.bezelStyle = .rounded
        extAmpPowerOnButton.controlSize = .regular

        extAmpStandbyButton = NSButton(
            title: "Standby",
            target: self,
            action: #selector(extAmpStandbyClicked)
        )
        extAmpStandbyButton.bezelStyle = .rounded
        extAmpStandbyButton.controlSize = .regular

        extAmpReconnectButton = NSButton(
            title: isEn ? "↻ Reconnect" : "↻ Переподключить",
            target: self,
            action: #selector(extAmpReconnectClicked)
        )
        extAmpReconnectButton.bezelStyle = .rounded
        extAmpReconnectButton.controlSize = .regular

        let powerButtonsStack = NSStackView(views: [extAmpPowerOnButton, extAmpStandbyButton, extAmpReconnectButton])
        powerButtonsStack.orientation = .horizontal
        powerButtonsStack.alignment = .centerY
        powerButtonsStack.spacing = 8

        extAmpStatusLabel = makeStatusCaption(
            isEn
                ? "Status: External amplifier volume control disabled"
                : "Статус: Управление громкостью внешнего усилителя отключено"
        )
        extAmpStatusLabel.lineBreakMode = .byWordWrapping

        return makeMusicPreferencePage(sections: [
            [
                makeMusicCheckboxRow(
                    category: isEn ? "Amplifier:" : "Усилитель:",
                    checkbox: enableExtAmpSwitch,
                    subtitle: isEn
                        ? "Available when Volume Lock 100% is active. Persistent TCP socket with hardware knob & remote feedback."
                        : "Доступно при фиксации громкости 100%. Постоянный TCP-сокет с обратной связью от пульта и энкодера."
                ),
                makeMusicControlRow(category: isEn ? "Model:" : "Протокол:", control: extAmpProfilePopUp, subtitle: nil),
                makeMusicControlRow(category: isEn ? "Max Volume:" : "Макс. уровень:", control: extAmpMaxCapStack, subtitle: nil),
                makeMusicControlRow(category: isEn ? "TCP Address:" : "Сетевой адрес:", control: extAmpNetStack, subtitle: nil),
                makeMusicControlRow(category: isEn ? "Power:" : "Питание:", control: powerButtonsStack, subtitle: nil),
                makeMusicTwoColumnRow(category: "", rightContent: extAmpStatusLabel, topLabelOffset: 0)
            ],
            [
                makeMusicCheckboxRow(
                    category: isEn ? "Power Automation:" : "Автопитание:",
                    checkbox: extAmpAutoWakeSwitch,
                    subtitle: isEn
                        ? "When in Standby, sends Power ON and shows a warm-up spinner before starting audio so opening notes are never clipped."
                        : "Если усилитель в Standby, включает его и ждёт прогрева со спиннером перед стартом трека, чтобы не съедалось начало."
                ),
                makeMusicControlRow(
                    category: isEn ? "Warm-Up Delay:" : "Ожидание прогрева:",
                    control: extAmpWarmupDelayPopUp,
                    subtitle: nil
                ),
                makeMusicControlRow(
                    category: isEn ? "Idle Standby:" : "Автоотключение:",
                    control: extAmpIdleStandbyPopUp,
                    subtitle: isEn
                        ? "Automatically place amplifier into Standby when nothing is playing."
                        : "Автоматически переводить усилитель в Standby, когда ничего не воспроизводится."
                )
            ],
            [
                makeMusicCheckboxRow(
                    category: isEn ? "Normalization:" : "Нормализация:",
                    checkbox: extAmpSoundCheckSwitch,
                    subtitle: isEn
                        ? "Adjust amplifier volume per track using Apple iTunNORM metadata without altering Bit-Perfect PCM."
                        : "Аналоговое выравнивание громкости через усилитель по метаданным iTunNORM без потерь Bit-Perfect."
                ),
                makeMusicCheckboxRow(
                    category: "",
                    checkbox: extAmpLowVolSmartNormSwitch,
                    subtitle: isEn
                        ? "Adapt dB steps to non-linear attenuator curves and equal-loudness perception below 40%."
                        : "Адаптация шага дБ под нелинейную кривую аттенюатора (Rotel и др.) и восприятие слуха."
                ),
                makeMusicCheckboxRow(
                    category: "",
                    checkbox: extAmpCompressionCompSwitch,
                    subtitle: isEn
                        ? "Soften attenuation on heavily brickwalled masters (DR4–DR7) and prevent double SoundCheck."
                        : "Смягчает занижение пережатых треков (DR4–DR7) по пик-фактору и блокирует двойную коррекцию."
                )
            ]
        ])
    }

    // MARK: - WLED Tab

    internal func buildWLEDTabView() -> NSView {
        let isEn = SettingsTab.isEn

        enableWLEDSwitch = makeCheckbox(
            title: isEn ? "Enable WLED DDP Ambilight lighting" : "Включить подсветку WLED DDP Ambilight",
            action: #selector(wledEnabledToggled(_:))
        )

        wledIPField = NSTextField()
        wledIPField.placeholderString = "192.168.1.100"
        wledIPField.bezelStyle = .roundedBezel
        wledIPField.controlSize = .regular
        wledIPField.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        wledIPField.widthAnchor.constraint(equalToConstant: 138).isActive = true
        wledIPField.target = self
        wledIPField.action = #selector(saveWLEDIPClicked)

        let ledCountCaption = NSTextField(labelWithString: "LED:")
        ledCountCaption.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        ledCountCaption.textColor = .secondaryLabelColor

        wledLedCountField = NSTextField()
        wledLedCountField.placeholderString = "120"
        wledLedCountField.bezelStyle = .roundedBezel
        wledLedCountField.controlSize = .regular
        wledLedCountField.alignment = .center
        wledLedCountField.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        wledLedCountField.widthAnchor.constraint(equalToConstant: 56).isActive = true
        wledLedCountField.target = self
        wledLedCountField.action = #selector(saveWLEDIPClicked)

        saveWLEDIPButton = NSButton(title: isEn ? "Apply" : "Применить", target: self, action: #selector(saveWLEDIPClicked))
        saveWLEDIPButton.bezelStyle = .rounded
        saveWLEDIPButton.controlSize = .regular

        let wledAddressControls = NSStackView(views: [wledIPField, ledCountCaption, wledLedCountField, saveWLEDIPButton])
        wledAddressControls.orientation = .horizontal
        wledAddressControls.alignment = .centerY
        wledAddressControls.spacing = 8

        wledModePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        wledModePopUp.controlSize = .regular
        wledModePopUp.target = self
        wledModePopUp.action = #selector(wledModeSelectionChanged(_:))
        wledModePopUp.widthAnchor.constraint(equalToConstant: 376).isActive = true
        let modes: [(title: String, value: String)] = isEn
            ? [
                ("Off", "off"),
                ("Symmetric Pulse (Center-Out VU)", "vu_center"),
                ("Shockwave (Beat Rings from Center)", "shockwave"),
                ("Harmonic Resonance (Center Color Waves)", "harmonic"),
                ("Supernova (Core Flash & Corona)", "supernova"),
                ("Center Prism (Flowing Cover Hues)", "prism_center"),
                ("Counter-Pulse (Center Bass · Edge Highs)", "duet_wings"),
                ("Spectral Equalizer (Bass · Mids · Highs)", "spectrum"),
                ("Rhythm Sine Wave (Center Contrast)", "breathing"),
                ("Live Ambilight (16 Zones + Audio Pulse)", "ambilight"),
                ("Static Artwork Palette", "static")
            ]
            : [
                ("Без подсветки", "off"),
                ("Симметричный пульс (раскрытие от центра)", "vu_center"),
                ("Ударная волна (кольца бита от центра)", "shockwave"),
                ("Гармонический резонанс (волны цвета от центра)", "harmonic"),
                ("Сверхновая (ядро бита и корона от центра)", "supernova"),
                ("Призма от центра (перелив оттенков обложки)", "prism_center"),
                ("Встречный импульс (бас в центре · верх с краёв)", "duet_wings"),
                ("Спектральный эквалайзер (Бас · Вокал · Верх)", "spectrum"),
                ("Синусоида ритма (контрастная волна от центра)", "breathing"),
                ("Живой Ambilight (16 зон + пульс музыки)", "ambilight"),
                ("Статичная палитра обложки", "static")
            ]
        for m in modes {
            wledModePopUp.addItem(withTitle: m.title)
            wledModePopUp.lastItem?.representedObject = m.value
        }

        wledIdleTimeoutPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        wledIdleTimeoutPopUp.controlSize = .regular
        wledIdleTimeoutPopUp.target = self
        wledIdleTimeoutPopUp.action = #selector(wledIdleTimeoutChanged(_:))
        wledIdleTimeoutPopUp.widthAnchor.constraint(equalToConstant: 376).isActive = true
        let idleOptions: [(title: String, seconds: Int)] = isEn
            ? [
                ("Never (Keep Dimmed Glow)", 0),
                ("After 15 seconds", 15),
                ("After 30 seconds", 30),
                ("After 1 minute", 60),
                ("After 2 minutes", 120),
                ("After 5 minutes", 300),
                ("After 10 minutes", 600),
                ("After 15 minutes", 900),
                ("After 30 minutes", 1800)
            ]
            : [
                ("Никогда (оставлять приглушённый фон)", 0),
                ("Через 15 секунд", 15),
                ("Через 30 секунд", 30),
                ("Через 1 минуту", 60),
                ("Через 2 минуты", 120),
                ("Через 5 минут", 300),
                ("Через 10 минут", 600),
                ("Через 15 минут", 900),
                ("Через 30 минут", 1800)
            ]
        for opt in idleOptions {
            wledIdleTimeoutPopUp.addItem(withTitle: opt.title)
            wledIdleTimeoutPopUp.lastItem?.tag = opt.seconds
        }

        wledStatusLabel = makeStatusCaption(isEn ? "WLED Status: Disabled" : "Статус WLED: Отключено")
        wledStatusLabel.lineBreakMode = .byWordWrapping

        return makeMusicPreferencePage(sections: [
            [
                makeMusicCheckboxRow(
                    category: isEn ? "Lighting:" : "Подсветка:",
                    checkbox: enableWLEDSwitch,
                    subtitle: isEn
                        ? "Stream real-time album artwork colors and audio spectrum over WLED Native UDP DRGB (port 21324)."
                        : "Передача палитры обложки и аудиоспектра без задержек по нативному протоколу WLED UDP DRGB (порт 21324)."
                )
            ],
            [
                makeMusicControlRow(
                    category: isEn ? "Controller:" : "Контроллер:",
                    control: wledAddressControls,
                    subtitle: isEn
                        ? "WLED IP address and LED strip length (auto-detected via /json/info)."
                        : "IP-адрес контроллера WLED и число светодиодов (определяется автоматически по /json/info)."
                ),
                makeMusicControlRow(category: isEn ? "Effect Mode:" : "Режим свечения:", control: wledModePopUp, subtitle: nil),
                makeMusicControlRow(
                    category: isEn ? "Auto-Off on Pause:" : "Автоотключение:",
                    control: wledIdleTimeoutPopUp,
                    subtitle: isEn
                        ? "Turn off WLED strip and stop DDP stream when playback is paused or stopped; wakes automatically on Play."
                        : "Полностью гасит ленту WLED и останавливает поток DDP на паузе или стопе; автоматически включается при старте музыки."
                ),
                makeMusicTwoColumnRow(category: "", rightContent: wledStatusLabel, topLabelOffset: 0)
            ]
        ])
    }

    // MARK: - Amplifier Actions & Status

    @objc internal func extAmpEnabledToggled(_ sender: NSButton) {
        guard PlaybackStateStore.shared.isVolumeLockedTo100 else {
            sender.state = .off
            refreshState()
            return
        }
        let enabled = (sender.state == .on)
        let selectedProf = (extAmpProfilePopUp.selectedItem?.representedObject as? String).flatMap(ExternalAmpProfile.init(rawValue:)) ?? ExternalAmpTCPController.shared.profile
        let host = extAmpIPField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedPort = UInt16(extAmpPortField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? selectedProf.defaultPort
        let parsedCap = Int(extAmpMaxCapField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? ExternalAmpTCPController.shared.maxVolumeCap
        ExternalAmpTCPController.shared.updateConfiguration(
            profile: selectedProf,
            host: host,
            port: parsedPort,
            maxVolumeCap: parsedCap,
            isEnabled: enabled
        )
        refreshState()
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
    }

    @objc internal func extAmpProfileChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let prof = ExternalAmpProfile(rawValue: raw) else { return }
        extAmpPortField.stringValue = "\(prof.defaultPort)"
        let host = extAmpIPField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedCap = Int(extAmpMaxCapField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? ExternalAmpTCPController.shared.maxVolumeCap
        ExternalAmpTCPController.shared.updateConfiguration(
            profile: prof,
            host: host,
            port: prof.defaultPort,
            maxVolumeCap: parsedCap
        )
        refreshState()
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
    }

    @objc internal func extAmpMaxCapStepperChanged(_ sender: NSStepper) {
        let clamped = max(1, min(100, sender.integerValue))
        extAmpMaxCapField.stringValue = "\(clamped)"
        ExternalAmpTCPController.shared.maxVolumeCap = clamped
        refreshState()
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
    }

    @objc internal func saveExtAmpSettingsClicked() {
        let selectedProf = (extAmpProfilePopUp.selectedItem?.representedObject as? String).flatMap(ExternalAmpProfile.init(rawValue:)) ?? ExternalAmpTCPController.shared.profile
        let host = extAmpIPField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedPort = UInt16(extAmpPortField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? selectedProf.defaultPort
        let parsedCap = Int(extAmpMaxCapField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? ExternalAmpTCPController.shared.maxVolumeCap
        ExternalAmpTCPController.shared.updateConfiguration(
            profile: selectedProf,
            host: host,
            port: parsedPort,
            maxVolumeCap: parsedCap
        )
        refreshState()
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
    }

    @objc internal func testExtAmpConnectionClicked() {
        let selectedProf = (extAmpProfilePopUp.selectedItem?.representedObject as? String).flatMap(ExternalAmpProfile.init(rawValue:)) ?? ExternalAmpTCPController.shared.profile
        let host = extAmpIPField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedPort = UInt16(extAmpPortField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? selectedProf.defaultPort
        let parsedCap = Int(extAmpMaxCapField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? ExternalAmpTCPController.shared.maxVolumeCap
        ExternalAmpTCPController.shared.updateConfiguration(
            profile: selectedProf,
            host: host,
            port: parsedPort,
            maxVolumeCap: parsedCap
        )
        guard !host.isEmpty else {
            extAmpStatusLabel.stringValue = isEn
                ? "🟠 Enter the amplifier IP address to test connection"
                : "🟠 Укажите IP-адрес усилителя для проверки соединения"
            extAmpStatusLabel.textColor = .systemOrange
            return
        }
        testExtAmpConnectionButton.isEnabled = false
        testExtAmpConnectionButton.title = isEn ? "Testing..." : "Проверка..."
        extAmpStatusLabel.stringValue = isEn
            ? "⏳ Testing TCP connection to \(selectedProf.displayName) (\(host):\(parsedPort))..."
            : "⏳ Проверка TCP-соединения с \(selectedProf.displayName) (\(host):\(parsedPort))..."
        extAmpStatusLabel.textColor = .secondaryLabelColor

        ExternalAmpTCPController.shared.testConnection(
            profile: selectedProf,
            host: host,
            port: parsedPort
        ) { [weak self] success, message in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.testExtAmpConnectionButton.title = self.isEn ? "Test Connection" : "Проверить…"
                self.testExtAmpConnectionButton.isEnabled = PlaybackStateStore.shared.isVolumeLockedTo100 && ExternalAmpTCPController.shared.isEnabled
                self.extAmpStatusLabel.stringValue = message
                self.extAmpStatusLabel.textColor = success ? .systemGreen : .systemRed
                self.relayoutCurrentTabHeightIfVisible()
                WebSocketServer.shared.broadcastStatus(includeQueue: false)
            }
        }
    }

    @objc internal func extAmpSoundCheckToggled(_ sender: NSButton) {
        guard PlaybackStateStore.shared.isVolumeLockedTo100 && ExternalAmpTCPController.shared.isEnabled else {
            sender.state = .off
            ExternalAmpTCPController.shared.isSoundCheckEnabled = false
            refreshState()
            return
        }
        ExternalAmpTCPController.shared.isSoundCheckEnabled = (sender.state == .on)
        refreshState()
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
    }

    @objc internal func extAmpLowVolSmartNormToggled(_ sender: NSButton) {
        guard PlaybackStateStore.shared.isVolumeLockedTo100 && ExternalAmpTCPController.shared.isEnabled && ExternalAmpTCPController.shared.isSoundCheckEnabled else {
            sender.state = .off
            refreshState()
            return
        }
        ExternalAmpTCPController.shared.isLowVolumeSmartNormEnabled = (sender.state == .on)
        refreshState()
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
    }

    @objc internal func extAmpCompressionCompToggled(_ sender: NSButton) {
        guard PlaybackStateStore.shared.isVolumeLockedTo100 && ExternalAmpTCPController.shared.isEnabled && ExternalAmpTCPController.shared.isSoundCheckEnabled else {
            sender.state = .off
            refreshState()
            return
        }
        ExternalAmpTCPController.shared.isCompressionCompensationEnabled = (sender.state == .on)
        refreshState()
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
    }

    @objc internal func extAmpAutoWakeToggled(_ sender: NSButton) {
        guard PlaybackStateStore.shared.isVolumeLockedTo100 && ExternalAmpTCPController.shared.isEnabled else {
            sender.state = .off
            refreshState()
            return
        }
        ExternalAmpTCPController.shared.isAutoWakeOnPlayEnabled = (sender.state == .on)
        refreshState()
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
    }

    @objc internal func extAmpWarmupDelayChanged(_ sender: NSPopUpButton) {
        let secs = sender.selectedItem?.tag ?? 5
        ExternalAmpTCPController.shared.powerOnDelaySeconds = secs
        refreshState()
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
    }

    @objc internal func extAmpIdleStandbyChanged(_ sender: NSPopUpButton) {
        let secs = sender.selectedItem?.tag ?? 900
        ExternalAmpTCPController.shared.idleStandbySeconds = secs
        refreshState()
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
    }

    @objc internal func extAmpPowerOnClicked() {
        _ = ExternalAmpTCPController.shared.setPower(true, reason: "macos-settings")
        refreshState()
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
    }

    @objc internal func extAmpStandbyClicked() {
        _ = ExternalAmpTCPController.shared.setPower(false, reason: "macos-settings")
        refreshState()
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
    }

    @objc internal func extAmpReconnectClicked() {
        commitPendingTextFields()
        ExternalAmpTCPController.shared.reconnectNow(reason: "macos-settings")
        refreshState()
        WebSocketServer.shared.broadcastStatus(includeQueue: false)
    }

    public func refreshAmpStatusLabel() {
        guard extAmpStatusLabel != nil else { return }
        let prevText = extAmpStatusLabel.stringValue
        defer {
            if extAmpStatusLabel.stringValue != prevText && currentTab == .amplifier {
                relayoutCurrentTabHeightIfVisible()
            }
        }
        let isVolLocked = PlaybackStateStore.shared.isVolumeLockedTo100
        let ampCtrl = ExternalAmpTCPController.shared
        if !isVolLocked {
            extAmpStatusLabel.stringValue = isEn
                ? "⚪ Unavailable: enable 'Lock Volume to 100%' to control amplifier volume"
                : "⚪ Недоступно: включите «Фиксация громкости 100%» для управления громкостью усилителя"
            extAmpStatusLabel.textColor = .secondaryLabelColor
            return
        }
        if !ampCtrl.isEnabled {
            extAmpStatusLabel.stringValue = isEn
                ? "Status: External amplifier volume control disabled"
                : "Статус: Управление громкостью внешнего усилителя отключено"
            extAmpStatusLabel.textColor = .secondaryLabelColor
            return
        }
        if ampCtrl.host.isEmpty {
            extAmpStatusLabel.stringValue = isEn
                ? "🟠 Enter amplifier IP address (\(ampCtrl.profile.displayName)) and click 'Apply'"
                : "🟠 Укажите IP-адрес усилителя (\(ampCtrl.profile.displayName)) и нажмите «Применить»"
            extAmpStatusLabel.textColor = .systemOrange
            return
        }
        var soundCheckLine = ""
        if ampCtrl.isSoundCheckEnabled {
            if let gainDb = ampCtrl.currentTrackGainDb {
                let offset = ampCtrl.currentTrackVolumeOffset
                let offsetStr = offset >= 0 ? "+\(offset)%" : "\(offset)%"
                var tags: [String] = []
                if ampCtrl.isDigitalSoundCheckDetected {
                    tags.append("Music.app SC Guard")
                } else {
                    if ampCtrl.isLowVolumeSmartNormEnabled && ampCtrl.baseListeningVolume > 0 && ampCtrl.baseListeningVolume < 40 {
                        tags.append("Smart Low-Vol")
                    }
                    if ampCtrl.isCompressionCompensationEnabled, gainDb < -3.5 {
                        if let crest = ampCtrl.currentTrackCrestDb {
                            tags.append(String(format: "Crest %.1f dB", crest))
                        } else {
                            tags.append("Crest Comp")
                        }
                    }
                }
                let tagStr = tags.isEmpty ? "" : " [\(tags.joined(separator: ", "))]"
                soundCheckLine = isEn
                    ? String(format: "\nSoundCheck%@: %+.1f dB (%@, base %d%%)", tagStr, gainDb, offsetStr, ampCtrl.baseListeningVolume)
                    : String(format: "\nSoundCheck%@: %+.1f дБ (%@, база %d%%)", tagStr, gainDb, offsetStr, ampCtrl.baseListeningVolume)
            } else {
                soundCheckLine = isEn ? "\nSoundCheck: awaiting track" : "\nSoundCheck: ожидание трека"
            }
        }
        if ampCtrl.isConnected {
            let muteBadge = ampCtrl.isMuted ? " • MUTE" : ""
            let pwrBadge: String
            if ampCtrl.isWarmingUp {
                let rem = ampCtrl.warmupRemainingSeconds
                pwrBadge = isEn ? " • WARMING UP (\(rem)s)" : " • ПРОГРЕВ (\(rem) с)"
            } else if ampCtrl.isPoweredOn == false {
                pwrBadge = " • STANDBY"
            } else if ampCtrl.isPoweredOn == true {
                pwrBadge = isEn ? " • POWER ON" : " • ВКЛ"
            } else {
                pwrBadge = ""
            }
            extAmpStatusLabel.stringValue = isEn
                ? "🟢 Connected: \(ampCtrl.profile.displayName) (\(ampCtrl.host):\(ampCtrl.port))\(pwrBadge)\nVolume: \(ampCtrl.currentVolume)% / max \(ampCtrl.maxVolumeCap)%\(muteBadge)\(soundCheckLine)"
                : "🟢 Подключен: \(ampCtrl.profile.displayName) (\(ampCtrl.host):\(ampCtrl.port))\(pwrBadge)\nГромкость: \(ampCtrl.currentVolume)% / макс. \(ampCtrl.maxVolumeCap)%\(muteBadge)\(soundCheckLine)"
            extAmpStatusLabel.textColor = .systemGreen
        } else if let err = ampCtrl.lastError, !err.isEmpty {
            let attempt = ampCtrl.reconnectAttemptCount
            let retryTag: String
            if ampCtrl.isReconnecting && attempt > 0 {
                if let rem = ampCtrl.nextReconnectRemainingSeconds {
                    retryTag = isEn ? " • retry #\(attempt) in \(rem)s" : " • попытка #\(attempt) через \(rem) с"
                } else {
                    retryTag = isEn ? " • retry #\(attempt)" : " • попытка #\(attempt)"
                }
            } else {
                retryTag = ""
            }
            let cleanErr = ExternalAmpTCPController.conciseUserErrorSummary(err, isEnglish: isEn) ?? err
            extAmpStatusLabel.stringValue = isEn
                ? "🟠 No connection to \(ampCtrl.profile.displayName) (\(ampCtrl.host):\(ampCtrl.port))\(retryTag)\n\(cleanErr)\(soundCheckLine)"
                : "🟠 Нет связи с \(ampCtrl.profile.displayName) (\(ampCtrl.host):\(ampCtrl.port))\(retryTag)\n\(cleanErr)\(soundCheckLine)"
            extAmpStatusLabel.textColor = .systemOrange
        } else {
            let attempt = ampCtrl.reconnectAttemptCount
            let retryTag = (ampCtrl.isReconnecting && attempt > 0)
                ? (isEn ? " • retry #\(attempt)" : " • попытка #\(attempt)")
                : ""
            extAmpStatusLabel.stringValue = isEn
                ? "🟠 Connecting to \(ampCtrl.profile.displayName) (\(ampCtrl.host):\(ampCtrl.port))\(retryTag)…\(soundCheckLine)"
                : "🟠 Подключение к \(ampCtrl.profile.displayName) (\(ampCtrl.host):\(ampCtrl.port))\(retryTag)…\(soundCheckLine)"
            extAmpStatusLabel.textColor = .systemOrange
        }
    }

    // MARK: - WLED Actions

    @objc internal func wledEnabledToggled(_ sender: NSButton) {
        let enabled = (sender.state == .on)
        let ip = wledIPField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedLeds = Int(wledLedCountField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        let updated = WLEDDDPController.shared.updateSettings(enabled: enabled, ip: ip, ledCount: parsedLeds)
        refreshState()
        WebSocketServer.shared.broadcastEvent(name: "wled_settings", data: updated)
    }

    @objc internal func saveWLEDIPClicked() {
        let ip = wledIPField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedLeds = Int(wledLedCountField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        let updated = WLEDDDPController.shared.updateSettings(ip: ip, ledCount: parsedLeds)
        refreshState()
        WebSocketServer.shared.broadcastEvent(name: "wled_settings", data: updated)
    }

    @objc internal func wledModeSelectionChanged(_ sender: NSPopUpButton) {
        guard let mode = sender.selectedItem?.representedObject as? String else { return }
        let updated = WLEDDDPController.shared.updateSettings(mode: mode)
        refreshState()
        WebSocketServer.shared.broadcastEvent(name: "wled_settings", data: updated)
    }

    @objc internal func wledIdleTimeoutChanged(_ sender: NSPopUpButton) {
        let seconds = sender.selectedTag()
        let updated = WLEDDDPController.shared.updateSettings(idleAutoOffSeconds: seconds)
        refreshState()
        WebSocketServer.shared.broadcastEvent(name: "wled_settings", data: updated)
    }
}
