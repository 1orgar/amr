//
//  SettingsWindow+SignalPathSheet.swift
//  AMRMac
//
//  Modal sheet for configuring per-output-device intermediate visual hardware stages
//  in the Signal Path Inspector (e.g. USB -> DDC -> DAC -> Preamp -> Power Amp).
//

import AppKit
import CoreAudio

extension SettingsWindow {
    internal func buildAvailableSignalPathDeviceTargets(isEn: Bool) -> [(key: String, name: String, isActive: Bool, isOffline: Bool)] {
        let activeResolved = SignalPathTopologyStore.resolveActiveOutputDevice()
        var targets: [(key: String, name: String, isActive: Bool, isOffline: Bool)] = []
        var seenKeys = Set<String>()

        let coreDevices = CoreAudioDeviceManager.shared.getOutputDevices().filter {
            !$0.name.contains("AMR Tap Aggregate")
                && !$0.uid.contains("AMR-Tap-Aggregate")
                && $0.uid != AMRHiResBridgeManager.bridgeDeviceUID
        }
        for dev in coreDevices {
            let key = SignalPathTopologyStore.deviceKeyForCoreAudio(uid: dev.uid, fallbackName: dev.name)
            guard !seenKeys.contains(key) else { continue }
            seenKeys.insert(key)
            targets.append((key: key, name: dev.name, isActive: activeResolved?.key == key, isOffline: false))
        }

        let dlnaDevices = DLNADiscoveryManager.shared.getDiscoveredRenderers()
        for dlna in dlnaDevices {
            let key = "dlna:\(dlna.id)"
            guard !seenKeys.contains(key) else { continue }
            seenKeys.insert(key)
            targets.append((key: key, name: "🌐 \(dlna.friendlyName)", isActive: activeResolved?.key == key, isOffline: false))
        }

        for saved in SignalPathTopologyStore.shared.configuredProfiles() {
            guard !seenKeys.contains(saved.deviceKey) else { continue }
            seenKeys.insert(saved.deviceKey)
            let baseName = saved.deviceName.isEmpty ? saved.deviceKey : saved.deviceName
            targets.append((key: saved.deviceKey, name: baseName, isActive: activeResolved?.key == saved.deviceKey, isOffline: true))
        }

        if targets.isEmpty {
            targets.append((
                key: "",
                name: isEn ? "Default Audio Output" : "Основной аудиовыход",
                isActive: true,
                isOffline: false
            ))
        }
        return targets
    }

    internal func resolvePreferredInitialSignalPathDeviceKey(
        from targets: [(key: String, name: String, isActive: Bool, isOffline: Bool)]
    ) -> String {
        if let selectedRep = devicePopUp?.selectedItem?.representedObject as? String {
            if selectedRep.hasPrefix("dlna:"), targets.contains(where: { $0.key == selectedRep }) {
                return selectedRep
            }
            if selectedRep.hasPrefix("coreaudio:"),
               let idVal = UInt32(selectedRep.replacingOccurrences(of: "coreaudio:", with: "")) {
                let devID = AudioDeviceID(idVal)
                let liveDevices = devices.isEmpty ? CoreAudioDeviceManager.shared.getOutputDevices() : devices
                if let matched = liveDevices.first(where: { $0.id == devID }) {
                    let key = SignalPathTopologyStore.deviceKeyForCoreAudio(uid: matched.uid, fallbackName: matched.name)
                    if targets.contains(where: { $0.key == key }) {
                        return key
                    }
                }
            }
        }
        if let active = targets.first(where: { $0.isActive }) {
            return active.key
        }
        return targets.first?.key ?? ""
    }

    internal func reloadSignalPathTargetDevicePopUpTitles(preservingKey preferredKey: String? = nil) {
        guard let pop = signalPathTargetDevicePopUp else { return }
        let isEn = SettingsTab.isEn
        signalPathDeviceTargets = buildAvailableSignalPathDeviceTargets(isEn: isEn)

        let targetKeyToSelect: String = {
            if let pref = preferredKey, signalPathDeviceTargets.contains(where: { $0.key == pref }) {
                return pref
            }
            if let cur = activeSignalPathEditingDeviceKey, signalPathDeviceTargets.contains(where: { $0.key == cur }) {
                return cur
            }
            return resolvePreferredInitialSignalPathDeviceKey(from: signalPathDeviceTargets)
        }()

        pop.removeAllItems()
        var selectedIndex = 0
        for (idx, item) in signalPathDeviceTargets.enumerated() {
            let cleanKey: String? = item.key.isEmpty ? nil : item.key
            let hasCustom = SignalPathTopologyStore.shared.topology(forDeviceKey: cleanKey).hasActiveCustomization
            var suffixParts: [String] = []
            if item.isActive && !item.key.isEmpty {
                suffixParts.append(isEn ? "Active" : "Активен")
            } else if item.isOffline {
                suffixParts.append(isEn ? "Saved, Offline" : "сохранён, не подключён")
            }
            let statusStr = suffixParts.isEmpty ? "" : " (\(suffixParts.joined(separator: ", ")))"
            let configuredMark = hasCustom ? " • ✓" : ""
            pop.addItem(withTitle: "\(item.name)\(statusStr)\(configuredMark)")
            pop.lastItem?.representedObject = item.key
            if item.key == targetKeyToSelect {
                selectedIndex = idx
            }
        }

        if !signalPathDeviceTargets.isEmpty {
            pop.selectItem(at: selectedIndex)
            let chosen = signalPathDeviceTargets[selectedIndex]
            activeSignalPathEditingDeviceKey = chosen.key.isEmpty ? nil : chosen.key
            activeSignalPathEditingDeviceName = chosen.name.replacingOccurrences(of: "🌐 ", with: "")
        }
    }

    internal var isExternalAmpControlActiveForSignalPath: Bool {
        PlaybackStateStore.shared.isVolumeLockedTo100 && ExternalAmpTCPController.shared.isEnabled
    }

    @objc internal func openSignalPathConfigClicked() {
        closeSignalPathSheet(commitDacFields: false)

        let isEn = SettingsTab.isEn
        let hasControlledAmp = isExternalAmpControlActiveForSignalPath
        let targets = buildAvailableSignalPathDeviceTargets(isEn: isEn)
        self.signalPathDeviceTargets = targets
        let initialKey = resolvePreferredInitialSignalPathDeviceKey(from: targets)
        let initialTarget = targets.first(where: { $0.key == initialKey }) ?? targets[0]
        self.activeSignalPathEditingDeviceKey = initialTarget.key.isEmpty ? nil : initialTarget.key
        self.activeSignalPathEditingDeviceName = initialTarget.name.replacingOccurrences(of: "🌐 ", with: "")

        let snap = SignalPathTopologyStore.shared.topology(forDeviceKey: activeSignalPathEditingDeviceKey)

        let sheetWidth: CGFloat = 560
        let sheetHeight: CGFloat = hasControlledAmp ? 680 : 585
        let sheetWin = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: sheetWidth, height: sheetHeight),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        sheetWin.isReleasedWhenClosed = false

        let rootView = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: sheetWidth, height: sheetHeight))
        rootView.autoresizingMask = [.width, .height]
        rootView.blendingMode = .withinWindow
        rootView.material = .windowBackground
        rootView.state = .active
        sheetWin.contentView = rootView

        let mainStack = NSStackView()
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 11
        mainStack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        mainStack.translatesAutoresizingMaskIntoConstraints = false

        // Header
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 10

        let badge = NSView()
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 8
        badge.layer?.backgroundColor = MusicSettingsPalette.accent.cgColor
        badge.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            badge.widthAnchor.constraint(equalToConstant: 32),
            badge.heightAnchor.constraint(equalToConstant: 32)
        ])
        if let symImg = NSImage(systemSymbolName: "point.3.connected.trianglepath.dotted", accessibilityDescription: "Signal Path") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
            let iv = NSImageView(image: symImg.withSymbolConfiguration(cfg) ?? symImg)
            iv.contentTintColor = .white
            iv.translatesAutoresizingMaskIntoConstraints = false
            badge.addSubview(iv)
            NSLayoutConstraint.activate([
                iv.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
                iv.centerYAnchor.constraint(equalTo: badge.centerYAnchor)
            ])
        }

        let titleLabel = NSTextField(labelWithString: isEn ? "Signal Path Hardware Topology" : "Устройства тракта сигнала")
        titleLabel.font = NSFont.systemFont(ofSize: 14, weight: .bold)
        titleLabel.textColor = .labelColor

        let subLabel = makeMusicSubcaption(
            isEn
                ? "Bound individually to each audio output device (e.g. USB → DDC → DAC → Preamp → Power Amp). Purely visual chain."
                : "Тракт привязывается и сохраняется отдельно для каждого устройства вывода (USB → DDC → ЦАП → Пред → Мощник)."
        )
        let headerTextStack = NSStackView(views: [titleLabel, subLabel])
        headerTextStack.orientation = .vertical
        headerTextStack.alignment = .leading
        headerTextStack.spacing = 2
        subLabel.widthAnchor.constraint(equalToConstant: sheetWidth - 92).isActive = true

        headerRow.addArrangedSubview(badge)
        headerRow.addArrangedSubview(headerTextStack)

        // Card 0: Target Output Device Selector (Per-DAC Topology Binding)
        let devCard = SettingsCardView()
        devCard.translatesAutoresizingMaskIntoConstraints = false

        let devCardRow = NSStackView()
        devCardRow.orientation = .horizontal
        devCardRow.alignment = .centerY
        devCardRow.spacing = 10
        devCardRow.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        devCardRow.translatesAutoresizingMaskIntoConstraints = false

        let devLabel = NSTextField(labelWithString: isEn ? "Output Device:" : "Устройство вывода:")
        devLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        devLabel.textColor = .labelColor
        devLabel.setContentHuggingPriority(.required, for: .horizontal)

        let devPop = NSPopUpButton(frame: .zero, pullsDown: false)
        devPop.controlSize = .regular
        devPop.target = self
        devPop.action = #selector(signalPathTargetDeviceChanged(_:))
        devPop.setContentHuggingPriority(.defaultLow, for: .horizontal)
        self.signalPathTargetDevicePopUp = devPop
        reloadSignalPathTargetDevicePopUpTitles(preservingKey: initialKey)

        devCardRow.addArrangedSubview(devLabel)
        devCardRow.addArrangedSubview(devPop)
        devCard.addSubview(devCardRow)
        NSLayoutConstraint.activate([
            devCardRow.topAnchor.constraint(equalTo: devCard.topAnchor),
            devCardRow.leadingAnchor.constraint(equalTo: devCard.leadingAnchor),
            devCardRow.trailingAnchor.constraint(equalTo: devCard.trailingAnchor),
            devCardRow.bottomAnchor.constraint(equalTo: devCard.bottomAnchor)
        ])

        // Card 1: DAC Name & Input Interface Override
        let dacCard = SettingsCardView()
        dacCard.translatesAutoresizingMaskIntoConstraints = false

        let dacCardStack = NSStackView()
        dacCardStack.orientation = .vertical
        dacCardStack.alignment = .leading
        dacCardStack.spacing = 8
        dacCardStack.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        dacCardStack.translatesAutoresizingMaskIntoConstraints = false

        let dacSectionTitle = NSTextField(labelWithString: isEn
            ? "DAC Node Display (optional — e.g. when Mac connects via USB DDC)"
            : "Отображение узла ЦАП (опционально — например, если Mac подключён через DDC)")
        dacSectionTitle.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        dacSectionTitle.textColor = .secondaryLabelColor

        let dacOverrideField = NSTextField(string: snap.dacNameOverride)
        dacOverrideField.placeholderString = isEn ? "DAC Name (e.g. LAiV Harmony DAC 2)" : "Название ЦАП (напр. LAiV Harmony DAC 2)"
        dacOverrideField.bezelStyle = .roundedBezel
        dacOverrideField.font = NSFont.systemFont(ofSize: 12)
        dacOverrideField.target = self
        dacOverrideField.action = #selector(signalPathDacOverrideEditingEnded)
        dacOverrideField.widthAnchor.constraint(equalToConstant: 245).isActive = true
        self.signalPathDacOverrideField = dacOverrideField

        let dacConnField = NSTextField(string: snap.dacConnectionLabel)
        dacConnField.placeholderString = isEn ? "DAC Input (e.g. I²S LVDS / AES)" : "Вход ЦАП (напр. I²S LVDS / AES)"
        dacConnField.bezelStyle = .roundedBezel
        dacConnField.font = NSFont.systemFont(ofSize: 12)
        dacConnField.target = self
        dacConnField.action = #selector(signalPathDacOverrideEditingEnded)
        dacConnField.widthAnchor.constraint(equalToConstant: 175).isActive = true
        self.signalPathDacConnField = dacConnField

        let applyDacBtn = NSButton(title: isEn ? "Apply" : "Применить", target: self, action: #selector(signalPathDacOverrideEditingEnded))
        applyDacBtn.bezelStyle = .rounded
        applyDacBtn.controlSize = .small

        let dacFieldsRow = NSStackView(views: [dacOverrideField, dacConnField, applyDacBtn])
        dacFieldsRow.orientation = .horizontal
        dacFieldsRow.alignment = .centerY
        dacFieldsRow.spacing = 8

        dacCardStack.addArrangedSubview(dacSectionTitle)
        dacCardStack.addArrangedSubview(dacFieldsRow)
        dacCard.addSubview(dacCardStack)
        NSLayoutConstraint.activate([
            dacCardStack.topAnchor.constraint(equalTo: dacCard.topAnchor),
            dacCardStack.leadingAnchor.constraint(equalTo: dacCard.leadingAnchor),
            dacCardStack.trailingAnchor.constraint(equalTo: dacCard.trailingAnchor),
            dacCardStack.bottomAnchor.constraint(equalTo: dacCard.bottomAnchor)
        ])

        // Card 1b: Controlled Amplifier / Preamp Stage Configuration (shown when TCP Amplifier Control is active)
        let ampCard = SettingsCardView()
        ampCard.translatesAutoresizingMaskIntoConstraints = false
        ampCard.isHidden = !hasControlledAmp
        self.signalPathAmpCard = ampCard

        let ampCardStack = NSStackView()
        ampCardStack.orientation = .vertical
        ampCardStack.alignment = .leading
        ampCardStack.spacing = 8
        ampCardStack.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        ampCardStack.translatesAutoresizingMaskIntoConstraints = false

        let ampDefaultBrand = ExternalAmpTCPController.shared.profile.displayName
        let ampSectionTitle = NSTextField(labelWithString: isEn
            ? "🔒 Controlled Amplifier / Preamp (TCP) — locked stage (can act as Preamp before Power Amp)"
            : "🔒 Управляемый усилитель / пред (TCP) — неудаляемый каскад (может быть предом перед мощником)")
        ampSectionTitle.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        ampSectionTitle.textColor = .secondaryLabelColor

        let ampRoleLabel = NSTextField(labelWithString: isEn ? "Role in chain:" : "Роль в тракте:")
        ampRoleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        ampRoleLabel.textColor = .secondaryLabelColor
        ampRoleLabel.setContentHuggingPriority(.required, for: .horizontal)

        let ampRolePop = NSPopUpButton(frame: .zero, pullsDown: false)
        ampRolePop.controlSize = .small
        ampRolePop.target = self
        ampRolePop.action = #selector(signalPathAmpRoleChanged(_:))
        ampRolePop.widthAnchor.constraint(equalToConstant: 245).isActive = true
        for ampRole in SignalPathControlledAmpRole.allCases {
            ampRolePop.addItem(withTitle: ampRole.localizedMenuTitle(isEn: isEn))
            ampRolePop.lastItem?.representedObject = ampRole.rawValue
        }
        if let matchItem = ampRolePop.itemArray.first(where: { ($0.representedObject as? String) == snap.ampRole.rawValue }) {
            ampRolePop.select(matchItem)
        }
        self.signalPathAmpRolePopUp = ampRolePop

        let ampRoleHint = NSTextField(labelWithString: isEn
            ? "Downstream Power Amp / Speakers go 'After Preamp / Amp'"
            : "Мощник / акустика добавляются «После преда / усилителя»")
        ampRoleHint.font = NSFont.systemFont(ofSize: 10.5, weight: .regular)
        ampRoleHint.textColor = .tertiaryLabelColor
        ampRoleHint.lineBreakMode = .byTruncatingTail

        let ampRoleRow = NSStackView(views: [ampRoleLabel, ampRolePop, ampRoleHint])
        ampRoleRow.orientation = .horizontal
        ampRoleRow.alignment = .centerY
        ampRoleRow.spacing = 8

        let ampOverrideField = NSTextField(string: snap.ampNameOverride)
        ampOverrideField.placeholderString = isEn
            ? "Model / Name (default: \(ampDefaultBrand))"
            : "Модель / Название (по умолч.: \(ampDefaultBrand))"
        ampOverrideField.bezelStyle = .roundedBezel
        ampOverrideField.font = NSFont.systemFont(ofSize: 12)
        ampOverrideField.target = self
        ampOverrideField.action = #selector(signalPathDacOverrideEditingEnded)
        ampOverrideField.widthAnchor.constraint(equalToConstant: 245).isActive = true
        self.signalPathAmpOverrideField = ampOverrideField

        let ampConnField = NSTextField(string: snap.ampConnectionLabel)
        ampConnField.placeholderString = isEn ? "Input (e.g. XLR Balanced, RCA)" : "Вход (напр. XLR Balanced, RCA)"
        ampConnField.bezelStyle = .roundedBezel
        ampConnField.font = NSFont.systemFont(ofSize: 12)
        ampConnField.target = self
        ampConnField.action = #selector(signalPathDacOverrideEditingEnded)
        ampConnField.widthAnchor.constraint(equalToConstant: 175).isActive = true
        self.signalPathAmpConnField = ampConnField

        let applyAmpBtn = NSButton(title: isEn ? "Apply" : "Применить", target: self, action: #selector(signalPathDacOverrideEditingEnded))
        applyAmpBtn.bezelStyle = .rounded
        applyAmpBtn.controlSize = .small

        let ampFieldsRow = NSStackView(views: [ampOverrideField, ampConnField, applyAmpBtn])
        ampFieldsRow.orientation = .horizontal
        ampFieldsRow.alignment = .centerY
        ampFieldsRow.spacing = 8

        ampCardStack.addArrangedSubview(ampSectionTitle)
        ampCardStack.addArrangedSubview(ampRoleRow)
        ampCardStack.addArrangedSubview(ampFieldsRow)
        ampCard.addSubview(ampCardStack)
        NSLayoutConstraint.activate([
            ampCardStack.topAnchor.constraint(equalTo: ampCard.topAnchor),
            ampCardStack.leadingAnchor.constraint(equalTo: ampCard.leadingAnchor),
            ampCardStack.trailingAnchor.constraint(equalTo: ampCard.trailingAnchor),
            ampCardStack.bottomAnchor.constraint(equalTo: ampCard.bottomAnchor)
        ])

        // Card 2: Add New Intermediate Stage
        let addCard = SettingsCardView()
        addCard.translatesAutoresizingMaskIntoConstraints = false

        let addStack = NSStackView()
        addStack.orientation = .vertical
        addStack.alignment = .leading
        addStack.spacing = 8
        addStack.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        addStack.translatesAutoresizingMaskIntoConstraints = false

        let addTitle = NSTextField(labelWithString: isEn ? "Add Intermediate Hardware Stage" : "Добавить промежуточное устройство в тракт")
        addTitle.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        addTitle.textColor = .secondaryLabelColor

        let rolePop = NSPopUpButton(frame: .zero, pullsDown: false)
        rolePop.controlSize = .small
        rolePop.target = self
        rolePop.action = #selector(signalPathNewRoleChanged(_:))
        rolePop.widthAnchor.constraint(equalToConstant: 245).isActive = true
        for role in SignalPathStageRole.allCases {
            rolePop.addItem(withTitle: role.localizedMenuTitle(isEn: isEn))
            rolePop.lastItem?.representedObject = role.rawValue
        }
        self.signalPathNewRolePopUp = rolePop

        let placePop = NSPopUpButton(frame: .zero, pullsDown: false)
        placePop.controlSize = .small
        placePop.widthAnchor.constraint(equalToConstant: 235).isActive = true
        for pl in SignalPathStagePlacement.allCases {
            placePop.addItem(withTitle: pl.localizedTitle(isEn: isEn))
            placePop.lastItem?.representedObject = pl.rawValue
        }
        self.signalPathNewPlacementPopUp = placePop

        let popRow = NSStackView(views: [rolePop, placePop])
        popRow.orientation = .horizontal
        popRow.alignment = .centerY
        popRow.spacing = 8

        let newNameField = NSTextField(string: "")
        newNameField.placeholderString = isEn ? "Model / Name (e.g. Singxer SU-6, Holo Serene)" : "Модель / Название (напр. Denafrips Iris, Пред, Мощник)"
        newNameField.bezelStyle = .roundedBezel
        newNameField.font = NSFont.systemFont(ofSize: 12)
        newNameField.widthAnchor.constraint(equalToConstant: 255).isActive = true
        self.signalPathNewNameField = newNameField

        let newConnField = NSTextField(string: SignalPathStageRole.ddc.defaultConnection)
        newConnField.placeholderString = isEn ? "Connection (e.g. USB → I²S, XLR)" : "Интерфейс (напр. USB → I²S, XLR)"
        newConnField.bezelStyle = .roundedBezel
        newConnField.font = NSFont.systemFont(ofSize: 12)
        newConnField.widthAnchor.constraint(equalToConstant: 145).isActive = true
        self.signalPathNewConnField = newConnField

        let addBtn = NSButton(title: isEn ? "+ Add" : "+ Добавить", target: self, action: #selector(addSignalPathNodeClicked))
        addBtn.bezelStyle = .rounded
        addBtn.controlSize = .small

        let inputRow = NSStackView(views: [newNameField, newConnField, addBtn])
        inputRow.orientation = .horizontal
        inputRow.alignment = .centerY
        inputRow.spacing = 8

        addStack.addArrangedSubview(addTitle)
        addStack.addArrangedSubview(popRow)
        addStack.addArrangedSubview(inputRow)
        addCard.addSubview(addStack)
        NSLayoutConstraint.activate([
            addStack.topAnchor.constraint(equalTo: addCard.topAnchor),
            addStack.leadingAnchor.constraint(equalTo: addCard.leadingAnchor),
            addStack.trailingAnchor.constraint(equalTo: addCard.trailingAnchor),
            addStack.bottomAnchor.constraint(equalTo: addCard.bottomAnchor)
        ])

        // Card 3: Configured Nodes List inside ScrollView
        let listCard = SettingsCardView()
        listCard.translatesAutoresizingMaskIntoConstraints = false

        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let docView = NSView()
        docView.translatesAutoresizingMaskIntoConstraints = false

        let nodesStack = NSStackView()
        nodesStack.orientation = .vertical
        nodesStack.alignment = .leading
        nodesStack.spacing = 0
        nodesStack.translatesAutoresizingMaskIntoConstraints = false
        self.signalPathNodesListStack = nodesStack

        docView.addSubview(nodesStack)
        scrollView.documentView = docView

        NSLayoutConstraint.activate([
            nodesStack.topAnchor.constraint(equalTo: docView.topAnchor),
            nodesStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            nodesStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
            nodesStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor),
            docView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor)
        ])

        listCard.addSubview(scrollView)
        NSLayoutConstraint.activate([
            listCard.heightAnchor.constraint(equalToConstant: 185),
            scrollView.topAnchor.constraint(equalTo: listCard.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: listCard.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: listCard.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: listCard.bottomAnchor)
        ])

        // Footer
        let footerRow = NSStackView()
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 10

        let resetBtn = NSButton(
            title: isEn ? "Reset Device Chain" : "Сбросить тракт устройства",
            target: self,
            action: #selector(resetSignalPathTopologyClicked)
        )
        resetBtn.bezelStyle = .rounded
        resetBtn.controlSize = .small

        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let doneBtn = MusicPillButton(
            title: isEn ? "Done" : "Готово",
            isPrimary: true,
            width: 92,
            target: self,
            action: #selector(saveAndCloseSignalPathSheet)
        )
        doneBtn.keyEquivalent = "\r"

        footerRow.addArrangedSubview(resetBtn)
        footerRow.addArrangedSubview(footerSpacer)
        footerRow.addArrangedSubview(doneBtn)

        mainStack.addArrangedSubview(headerRow)
        mainStack.addArrangedSubview(devCard)
        mainStack.addArrangedSubview(dacCard)
        mainStack.addArrangedSubview(ampCard)
        mainStack.addArrangedSubview(addCard)
        mainStack.addArrangedSubview(listCard)
        mainStack.addArrangedSubview(footerRow)

        let innerWidth = sheetWidth - 40
        devCard.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
        dacCard.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
        ampCard.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
        addCard.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
        listCard.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
        footerRow.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        rootView.addSubview(mainStack)
        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: rootView.topAnchor),
            mainStack.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            mainStack.trailingAnchor.constraint(equalTo: rootView.trailingAnchor)
        ])

        refreshSignalPathSheetNodesList()

        rootView.layoutSubtreeIfNeeded()
        let fittedHeight = max(555, ceil(mainStack.fittingSize.height) + 6)
        sheetWin.setContentSize(NSSize(width: sheetWidth, height: fittedHeight))
        mainStack.bottomAnchor.constraint(lessThanOrEqualTo: rootView.bottomAnchor).isActive = true

        self.activeSignalPathSheetWindow = sheetWin
        if let parentWin = self.window, parentWin.isVisible {
            parentWin.beginSheet(sheetWin, completionHandler: nil)
        }
    }

    @objc internal func signalPathTargetDeviceChanged(_ sender: NSPopUpButton) {
        let rawKey = (sender.selectedItem?.representedObject as? String) ?? ""
        let matched = signalPathDeviceTargets.first(where: { $0.key == rawKey })

        activeSignalPathSheetWindow?.makeFirstResponder(nil)
        commitSignalPathDacOverrideFields()

        activeSignalPathEditingDeviceKey = rawKey.isEmpty ? nil : rawKey
        activeSignalPathEditingDeviceName = (matched?.name ?? "").replacingOccurrences(of: "🌐 ", with: "")

        let snap = SignalPathTopologyStore.shared.topology(forDeviceKey: activeSignalPathEditingDeviceKey)
        signalPathDacOverrideField?.stringValue = snap.dacNameOverride
        signalPathDacConnField?.stringValue = snap.dacConnectionLabel
        if let ampPop = signalPathAmpRolePopUp,
           let item = ampPop.itemArray.first(where: { ($0.representedObject as? String) == snap.ampRole.rawValue }) {
            ampPop.select(item)
        }
        signalPathAmpOverrideField?.stringValue = snap.ampNameOverride
        signalPathAmpConnField?.stringValue = snap.ampConnectionLabel
        reloadSignalPathTargetDevicePopUpTitles(preservingKey: rawKey)
        refreshSignalPathSheetNodesList()
        broadcastAndRefreshSignalPathTopology()
    }

    internal func refreshSignalPathSheetControls() {
        reloadSignalPathTargetDevicePopUpTitles()
        let showAmp = isExternalAmpControlActiveForSignalPath
        let wasHidden = signalPathAmpCard?.isHidden
        signalPathAmpCard?.isHidden = !showAmp
        let snap = SignalPathTopologyStore.shared.topology(forDeviceKey: activeSignalPathEditingDeviceKey)
        if let f = signalPathDacOverrideField, f.currentEditor() == nil {
            f.stringValue = snap.dacNameOverride
        }
        if let f = signalPathDacConnField, f.currentEditor() == nil {
            f.stringValue = snap.dacConnectionLabel
        }
        if let ampPop = signalPathAmpRolePopUp,
           let item = ampPop.itemArray.first(where: { ($0.representedObject as? String) == snap.ampRole.rawValue }) {
            ampPop.select(item)
        }
        if let f = signalPathAmpOverrideField, f.currentEditor() == nil {
            f.stringValue = snap.ampNameOverride
        }
        if let f = signalPathAmpConnField, f.currentEditor() == nil {
            f.stringValue = snap.ampConnectionLabel
        }
        refreshSignalPathSheetNodesList()
        if wasHidden != (!showAmp),
           let sheetWin = activeSignalPathSheetWindow,
           let rootView = sheetWin.contentView {
            rootView.layoutSubtreeIfNeeded()
            if let mainStack = rootView.subviews.first(where: { $0 is NSStackView }) {
                let fittedHeight = max(555, ceil(mainStack.fittingSize.height) + 6)
                sheetWin.setContentSize(NSSize(width: sheetWin.frame.width, height: fittedHeight))
            }
        }
    }

    internal func refreshSignalPathSheetNodesList() {
        guard let stack = signalPathNodesListStack else { return }
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        let isEn = SettingsTab.isEn
        let snap = SignalPathTopologyStore.shared.topology(forDeviceKey: activeSignalPathEditingDeviceKey)
        let nodes = snap.nodes
        let hasControlledAmp = isExternalAmpControlActiveForSignalPath

        if nodes.isEmpty && !hasControlledAmp {
            let wrap = NSView()
            wrap.translatesAutoresizingMaskIntoConstraints = false
            let emptyLabel = makeMusicSubcaption(
                isEn
                    ? "No intermediate devices configured for this output device yet. Add e.g. DDC (Before DAC), Preamp (After DAC), Power Amp."
                    : "Для этого устройства вывода промежуточные каскады не добавлены. Добавьте, например: DDC (До ЦАП), Пред (После ЦАП), Мощник."
            )
            emptyLabel.translatesAutoresizingMaskIntoConstraints = false
            wrap.addSubview(emptyLabel)
            NSLayoutConstraint.activate([
                emptyLabel.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 16),
                emptyLabel.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 16),
                emptyLabel.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -16),
                emptyLabel.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -16)
            ])
            stack.addArrangedSubview(wrap)
            wrap.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            return
        }

        var rowViews: [NSView] = []
        if hasControlledAmp {
            let preAmpEntries = nodes.enumerated().filter { $0.element.placement != .afterAmp }
            let postAmpEntries = nodes.enumerated().filter { $0.element.placement == .afterAmp }
            for (idx, node) in preAmpEntries {
                rowViews.append(makeSignalPathNodeRow(node: node, index: idx, totalCount: nodes.count, isEn: isEn))
            }
            rowViews.append(makeLockedControlledAmpNodeRow(snap: snap, isEn: isEn))
            for (idx, node) in postAmpEntries {
                rowViews.append(makeSignalPathNodeRow(node: node, index: idx, totalCount: nodes.count, isEn: isEn))
            }
        } else {
            for (idx, node) in nodes.enumerated() {
                rowViews.append(makeSignalPathNodeRow(node: node, index: idx, totalCount: nodes.count, isEn: isEn))
            }
        }

        for (rIdx, row) in rowViews.enumerated() {
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

            if rIdx < rowViews.count - 1 {
                let sep = MusicSurfaceView { MusicSettingsPalette.hairline }
                sep.translatesAutoresizingMaskIntoConstraints = false
                sep.heightAnchor.constraint(equalToConstant: 1).isActive = true
                stack.addArrangedSubview(sep)
                sep.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
            }
        }

        if nodes.isEmpty && hasControlledAmp {
            let hintWrap = NSView()
            hintWrap.translatesAutoresizingMaskIntoConstraints = false
            let hintLabel = makeMusicSubcaption(
                isEn
                    ? "You can add digital stages 'Before DAC' (DDC), intermediate stages 'After DAC (Before Preamp / Amp)', or Power Amp / Speakers 'After Preamp / Amp'."
                    : "Можно добавить каскады «До ЦАП» (DDC), «После ЦАП (до преда / усилителя)» или мощник и акустику «После преда / усилителя»."
            )
            hintLabel.translatesAutoresizingMaskIntoConstraints = false
            hintWrap.addSubview(hintLabel)
            NSLayoutConstraint.activate([
                hintLabel.topAnchor.constraint(equalTo: hintWrap.topAnchor, constant: 8),
                hintLabel.leadingAnchor.constraint(equalTo: hintWrap.leadingAnchor, constant: 14),
                hintLabel.trailingAnchor.constraint(equalTo: hintWrap.trailingAnchor, constant: -14),
                hintLabel.bottomAnchor.constraint(equalTo: hintWrap.bottomAnchor, constant: -10)
            ])
            stack.addArrangedSubview(hintWrap)
            hintWrap.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    private func makeLockedControlledAmpNodeRow(snap: SignalPathTopologyConfig, isEn: Bool) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        row.wantsLayer = true
        row.layer?.backgroundColor = MusicSettingsPalette.accent.withAlphaComponent(0.06).cgColor
        row.translatesAutoresizingMaskIntoConstraints = false

        let lockBadge = NSTextField(labelWithString: "🔒")
        lockBadge.font = NSFont.systemFont(ofSize: 12)
        lockBadge.toolTip = isEn
            ? "Non-deletable stage while External Amplifier TCP Control is enabled"
            : "Неудаляемый каскад, пока включено управление усилителем по TCP"
        lockBadge.setContentHuggingPriority(.required, for: .horizontal)

        let rolePill = NSTextField(labelWithString: " \(snap.ampRole.localizedShortLabel(isEn: isEn)) • TCP ")
        rolePill.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        rolePill.textColor = .systemGreen
        rolePill.wantsLayer = true
        rolePill.layer?.cornerRadius = 4
        rolePill.layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.14).cgColor
        rolePill.setContentHuggingPriority(.required, for: .horizontal)

        let ampCtrl = ExternalAmpTCPController.shared
        let resolvedName = snap.ampNameOverride.isEmpty ? ampCtrl.profile.displayName : snap.ampNameOverride
        let hostTrimmed = ampCtrl.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpointDesc = hostTrimmed.isEmpty ? "TCP :\(ampCtrl.port)" : "TCP \(hostTrimmed):\(ampCtrl.port)"
        let connPart = snap.ampConnectionLabel.isEmpty ? endpointDesc : "\(snap.ampConnectionLabel) • \(endpointDesc)"

        let titleField = NSTextField(labelWithString: "\(resolvedName)  •  \(connPart)")
        titleField.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        titleField.textColor = .labelColor
        titleField.lineBreakMode = .byTruncatingTail
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let subField = NSTextField(labelWithString: isEn
            ? "\(snap.ampRole.localizedMenuTitle(isEn: true)) — locked stage (configured above; add Power Amp / Speakers 'After Preamp / Amp')"
            : "\(snap.ampRole.localizedMenuTitle(isEn: false)) — неудаляемый узел РГ (настраивается выше; мощник / АС ставьте «После преда / усилителя»)")
        subField.font = NSFont.systemFont(ofSize: 10.5, weight: .regular)
        subField.textColor = .secondaryLabelColor
        subField.lineBreakMode = .byTruncatingTail

        let textStack = NSStackView(views: [titleField, subField])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let lockedTag = NSTextField(labelWithString: isEn ? "LOCKED" : "АКТИВЕН")
        lockedTag.font = NSFont.systemFont(ofSize: 10, weight: .bold)
        lockedTag.textColor = .secondaryLabelColor
        lockedTag.setContentHuggingPriority(.required, for: .horizontal)

        row.addArrangedSubview(lockBadge)
        row.addArrangedSubview(rolePill)
        row.addArrangedSubview(textStack)
        row.addArrangedSubview(spacer)
        row.addArrangedSubview(lockedTag)
        return row
    }

    private func makeSignalPathNodeRow(node: SignalPathCustomNode, index: Int, totalCount: Int, isEn: Bool) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 7, left: 12, bottom: 7, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false

        let itemId = NSUserInterfaceItemIdentifier(node.id)
        let toggle = MusicCheckboxButton(title: "", target: self, action: #selector(toggleSignalPathNodeClicked(_:)))
        toggle.state = node.isEnabled ? .on : .off
        toggle.identifier = itemId

        let rolePill = NSTextField(labelWithString: " \(node.role.localizedShortLabel(isEn: isEn)) ")
        rolePill.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        rolePill.textColor = node.isEnabled ? MusicSettingsPalette.accent : .secondaryLabelColor
        rolePill.wantsLayer = true
        rolePill.layer?.cornerRadius = 4
        rolePill.layer?.backgroundColor = MusicSettingsPalette.accent.withAlphaComponent(0.12).cgColor
        rolePill.setContentHuggingPriority(.required, for: .horizontal)

        let titleField = NSTextField(labelWithString: "\(node.name)  •  \(node.connection)")
        titleField.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        titleField.textColor = node.isEnabled ? .labelColor : .secondaryLabelColor
        titleField.lineBreakMode = .byTruncatingTail
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let placePop = NSPopUpButton(frame: .zero, pullsDown: false)
        placePop.controlSize = .mini
        placePop.font = NSFont.systemFont(ofSize: 10.5)
        placePop.identifier = itemId
        placePop.target = self
        placePop.action = #selector(signalPathNodePlacementChanged(_:))
        for pl in SignalPathStagePlacement.allCases {
            placePop.addItem(withTitle: pl.localizedTitle(isEn: isEn))
            placePop.lastItem?.representedObject = pl.rawValue
        }
        if let matchItem = placePop.itemArray.first(where: { ($0.representedObject as? String) == node.placement.rawValue }) {
            placePop.select(matchItem)
        }

        let textStack = NSStackView(views: [titleField, placePop])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let upBtn = NSButton(title: "↑", target: self, action: #selector(moveSignalPathNodeUpClicked(_:)))
        upBtn.bezelStyle = .rounded
        upBtn.controlSize = .small
        upBtn.identifier = itemId
        upBtn.isEnabled = index > 0

        let downBtn = NSButton(title: "↓", target: self, action: #selector(moveSignalPathNodeDownClicked(_:)))
        downBtn.bezelStyle = .rounded
        downBtn.controlSize = .small
        downBtn.identifier = itemId
        downBtn.isEnabled = index < totalCount - 1

        let delBtn = NSButton(title: "✕", target: self, action: #selector(removeSignalPathNodeClicked(_:)))
        delBtn.bezelStyle = .rounded
        delBtn.controlSize = .small
        delBtn.identifier = itemId

        row.addArrangedSubview(toggle)
        row.addArrangedSubview(rolePill)
        row.addArrangedSubview(textStack)
        row.addArrangedSubview(spacer)
        row.addArrangedSubview(upBtn)
        row.addArrangedSubview(downBtn)
        row.addArrangedSubview(delBtn)
        return row
    }

    @objc internal func signalPathNodePlacementChanged(_ sender: NSPopUpButton) {
        guard let nodeId = sender.identifier?.rawValue,
              let rawPlace = sender.selectedItem?.representedObject as? String,
              let newPlacement = SignalPathStagePlacement(rawValue: rawPlace) else { return }
        SignalPathTopologyStore.shared.update(
            forDeviceKey: activeSignalPathEditingDeviceKey,
            deviceName: activeSignalPathEditingDeviceName
        ) { cfg in
            if let idx = cfg.nodes.firstIndex(where: { $0.id == nodeId }) {
                cfg.nodes[idx].placement = newPlacement
            }
        }
        reloadSignalPathTargetDevicePopUpTitles(preservingKey: activeSignalPathEditingDeviceKey ?? "")
        refreshSignalPathSheetNodesList()
        broadcastAndRefreshSignalPathTopology()
    }

    @objc internal func signalPathAmpRoleChanged(_ sender: NSPopUpButton) {
        commitSignalPathDacOverrideFields()
        reloadSignalPathTargetDevicePopUpTitles(preservingKey: activeSignalPathEditingDeviceKey ?? "")
        refreshSignalPathSheetNodesList()
        broadcastAndRefreshSignalPathTopology()
    }

    @objc internal func signalPathNewRoleChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let role = SignalPathStageRole(rawValue: raw) else { return }
        if let placePop = signalPathNewPlacementPopUp,
           let item = placePop.itemArray.first(where: { ($0.representedObject as? String) == role.defaultPlacement.rawValue }) {
            placePop.select(item)
        }
        if let connField = signalPathNewConnField {
            connField.stringValue = role.defaultConnection
        }
    }

    @objc internal func signalPathDacOverrideEditingEnded() {
        commitSignalPathDacOverrideFields()
        reloadSignalPathTargetDevicePopUpTitles(preservingKey: activeSignalPathEditingDeviceKey ?? "")
        refreshSignalPathSheetNodesList()
        broadcastAndRefreshSignalPathTopology()
    }

    internal func commitSignalPathDacOverrideFields() {
        let hasDacFields = (signalPathDacOverrideField != nil || signalPathDacConnField != nil)
        let hasAmpFields = (signalPathAmpRolePopUp != nil || signalPathAmpOverrideField != nil || signalPathAmpConnField != nil)
        guard hasDacFields || hasAmpFields else { return }
        let existing = SignalPathTopologyStore.shared.topology(forDeviceKey: activeSignalPathEditingDeviceKey)
        let nameOverride = signalPathDacOverrideField?.stringValue ?? existing.dacNameOverride
        let connOverride = signalPathDacConnField?.stringValue ?? existing.dacConnectionLabel
        let ampRoleRaw = (signalPathAmpRolePopUp?.selectedItem?.representedObject as? String) ?? existing.ampRole.rawValue
        let ampRole = SignalPathControlledAmpRole(rawValue: ampRoleRaw) ?? existing.ampRole
        let ampNameOverride = signalPathAmpOverrideField?.stringValue ?? existing.ampNameOverride
        let ampConnOverride = signalPathAmpConnField?.stringValue ?? existing.ampConnectionLabel
        SignalPathTopologyStore.shared.update(
            forDeviceKey: activeSignalPathEditingDeviceKey,
            deviceName: activeSignalPathEditingDeviceName
        ) { cfg in
            cfg.dacNameOverride = SignalPathTopologyStore.sanitizeText(nameOverride, maxLength: 72)
            cfg.dacConnectionLabel = SignalPathTopologyStore.sanitizeText(connOverride, maxLength: 48)
            cfg.ampRole = ampRole
            cfg.ampNameOverride = SignalPathTopologyStore.sanitizeText(ampNameOverride, maxLength: 72)
            cfg.ampConnectionLabel = SignalPathTopologyStore.sanitizeText(ampConnOverride, maxLength: 48)
        }
    }

    @objc internal func addSignalPathNodeClicked() {
        let isEn = SettingsTab.isEn
        let roleRaw = (signalPathNewRolePopUp?.selectedItem?.representedObject as? String) ?? SignalPathStageRole.ddc.rawValue
        let role = SignalPathStageRole(rawValue: roleRaw) ?? .ddc
        let placeRaw = (signalPathNewPlacementPopUp?.selectedItem?.representedObject as? String) ?? role.defaultPlacement.rawValue
        let placement = SignalPathStagePlacement(rawValue: placeRaw) ?? role.defaultPlacement
        let enteredName = signalPathNewNameField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedName = enteredName.isEmpty ? role.localizedShortLabel(isEn: isEn) : enteredName
        let enteredConn = signalPathNewConnField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        commitSignalPathDacOverrideFields()
        SignalPathTopologyStore.shared.update(
            forDeviceKey: activeSignalPathEditingDeviceKey,
            deviceName: activeSignalPathEditingDeviceName
        ) { cfg in
            guard cfg.nodes.count < SignalPathTopologyConfig.maxCustomNodes else { return }
            cfg.nodes.append(
                SignalPathCustomNode(
                    role: role,
                    name: resolvedName,
                    connection: enteredConn.isEmpty ? role.defaultConnection : enteredConn,
                    placement: placement,
                    isEnabled: true
                )
            )
        }
        signalPathNewNameField?.stringValue = ""
        reloadSignalPathTargetDevicePopUpTitles(preservingKey: activeSignalPathEditingDeviceKey ?? "")
        refreshSignalPathSheetNodesList()
        broadcastAndRefreshSignalPathTopology()
    }

    @objc internal func toggleSignalPathNodeClicked(_ sender: NSButton) {
        guard let nodeId = sender.identifier?.rawValue else { return }
        let enabled = (sender.state == .on)
        SignalPathTopologyStore.shared.update(
            forDeviceKey: activeSignalPathEditingDeviceKey,
            deviceName: activeSignalPathEditingDeviceName
        ) { cfg in
            if let idx = cfg.nodes.firstIndex(where: { $0.id == nodeId }) {
                cfg.nodes[idx].isEnabled = enabled
            }
        }
        reloadSignalPathTargetDevicePopUpTitles(preservingKey: activeSignalPathEditingDeviceKey ?? "")
        refreshSignalPathSheetNodesList()
        broadcastAndRefreshSignalPathTopology()
    }

    @objc internal func moveSignalPathNodeUpClicked(_ sender: NSButton) {
        guard let nodeId = sender.identifier?.rawValue else { return }
        SignalPathTopologyStore.shared.update(
            forDeviceKey: activeSignalPathEditingDeviceKey,
            deviceName: activeSignalPathEditingDeviceName
        ) { cfg in
            if let idx = cfg.nodes.firstIndex(where: { $0.id == nodeId }), idx > 0 {
                cfg.nodes.swapAt(idx, idx - 1)
            }
        }
        refreshSignalPathSheetNodesList()
        broadcastAndRefreshSignalPathTopology()
    }

    @objc internal func moveSignalPathNodeDownClicked(_ sender: NSButton) {
        guard let nodeId = sender.identifier?.rawValue else { return }
        SignalPathTopologyStore.shared.update(
            forDeviceKey: activeSignalPathEditingDeviceKey,
            deviceName: activeSignalPathEditingDeviceName
        ) { cfg in
            if let idx = cfg.nodes.firstIndex(where: { $0.id == nodeId }), idx < cfg.nodes.count - 1 {
                cfg.nodes.swapAt(idx, idx + 1)
            }
        }
        refreshSignalPathSheetNodesList()
        broadcastAndRefreshSignalPathTopology()
    }

    @objc internal func removeSignalPathNodeClicked(_ sender: NSButton) {
        guard let nodeId = sender.identifier?.rawValue else { return }
        SignalPathTopologyStore.shared.update(
            forDeviceKey: activeSignalPathEditingDeviceKey,
            deviceName: activeSignalPathEditingDeviceName
        ) { cfg in
            cfg.nodes.removeAll(where: { $0.id == nodeId })
        }
        reloadSignalPathTargetDevicePopUpTitles(preservingKey: activeSignalPathEditingDeviceKey ?? "")
        refreshSignalPathSheetNodesList()
        broadcastAndRefreshSignalPathTopology()
    }

    @objc internal func resetSignalPathTopologyClicked() {
        let keyBeingReset = activeSignalPathEditingDeviceKey
        let nameBeingReset = activeSignalPathEditingDeviceName
        SignalPathTopologyStore.shared.replace(
            SignalPathTopologyConfig(),
            forDeviceKey: keyBeingReset,
            deviceName: nameBeingReset
        )
        signalPathDacOverrideField?.stringValue = ""
        signalPathDacConnField?.stringValue = ""
        if let ampPop = signalPathAmpRolePopUp,
           let item = ampPop.itemArray.first(where: { ($0.representedObject as? String) == SignalPathControlledAmpRole.integratedAmp.rawValue }) {
            ampPop.select(item)
        }
        signalPathAmpOverrideField?.stringValue = ""
        signalPathAmpConnField?.stringValue = ""
        reloadSignalPathTargetDevicePopUpTitles(preservingKey: keyBeingReset ?? "")
        refreshSignalPathSheetNodesList()
        broadcastAndRefreshSignalPathTopology()
    }

    @objc internal func saveAndCloseSignalPathSheet() {
        closeSignalPathSheet(commitDacFields: true)
        broadcastAndRefreshSignalPathTopology()
    }

    internal func closeSignalPathSheet(commitDacFields: Bool) {
        if commitDacFields {
            activeSignalPathSheetWindow?.makeFirstResponder(nil)
            commitSignalPathDacOverrideFields()
        }
        if let sheet = activeSignalPathSheetWindow {
            if let parent = self.window, parent.attachedSheet === sheet {
                parent.endSheet(sheet)
            }
            sheet.orderOut(nil)
        }
        activeSignalPathSheetWindow = nil
        signalPathTargetDevicePopUp = nil
        activeSignalPathEditingDeviceKey = nil
        activeSignalPathEditingDeviceName = ""
        signalPathDeviceTargets = []
        signalPathNodesListStack = nil
        signalPathDacOverrideField = nil
        signalPathDacConnField = nil
        signalPathAmpCard = nil
        signalPathAmpRolePopUp = nil
        signalPathAmpOverrideField = nil
        signalPathAmpConnField = nil
        signalPathNewRolePopUp = nil
        signalPathNewPlacementPopUp = nil
        signalPathNewNameField = nil
        signalPathNewConnField = nil
    }

    private func broadcastAndRefreshSignalPathTopology() {
        refreshSignalPathSummaryLabel()
        if currentTab == .playback {
            relayoutCurrentTabHeightIfVisible()
        }
        WebSocketServer.shared.broadcastEvent(
            name: "signal_path_topology",
            data: SignalPathTopologyStore.shared.toDictionary()
        )
    }
}
