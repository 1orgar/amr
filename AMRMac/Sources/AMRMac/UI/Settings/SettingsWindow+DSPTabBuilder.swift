//
//  SettingsWindow+DSPTabBuilder.swift
//  AMRMac
//
//  Hybrid DSP Engine + 64-bit Room Acoustic Auto-PEQ + Mastering Restoration
//  tab view construction.
//

import AppKit

extension SettingsWindow {
    internal func buildDSPTabView() -> NSView {
        let isEn = SettingsTab.isEn

        dspPresetPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        dspPresetPopUp.controlSize = .regular
        dspPresetPopUp.target = self
        dspPresetPopUp.action = #selector(dspPresetSelectionChanged(_:))
        dspPresetPopUp.widthAnchor.constraint(equalToConstant: 265).isActive = true

        dspSaveNewPresetButton = NSButton(title: isEn ? "+ Save…" : "+ Сохранить…", target: self, action: #selector(saveNewDSPPresetClicked))
        dspSaveNewPresetButton.bezelStyle = .rounded
        dspSaveNewPresetButton.controlSize = .small
        dspSaveNewPresetButton.toolTip = isEn
            ? "Save current DSP parameters as a new custom preset"
            : "Сохранить текущие параметры DSP как новый пользовательский пресет"

        dspUpdatePresetButton = NSButton(title: isEn ? "Update" : "Обновить", target: self, action: #selector(updateSelectedDSPPresetClicked))
        dspUpdatePresetButton.bezelStyle = .rounded
        dspUpdatePresetButton.controlSize = .small

        dspRenamePresetButton = NSButton(title: isEn ? "Rename…" : "Имя…", target: self, action: #selector(renameSelectedDSPPresetClicked))
        dspRenamePresetButton.bezelStyle = .rounded
        dspRenamePresetButton.controlSize = .small

        dspDeletePresetButton = NSButton(title: isEn ? "Delete" : "Удалить", target: self, action: #selector(deleteSelectedDSPPresetClicked))
        dspDeletePresetButton.bezelStyle = .rounded
        dspDeletePresetButton.controlSize = .small

        dspCloudSyncButton = NSButton(title: "☁️ iCloud…", target: self, action: #selector(openCloudSyncTabClicked))
        dspCloudSyncButton.bezelStyle = .rounded
        dspCloudSyncButton.controlSize = .small
        dspCloudSyncButton.toolTip = isEn
            ? "Cloud sync for DSP presets, room acoustic profiles, and track loudness data"
            : "Облачная синхронизация пресетов DSP, профилей АЧХ комнаты и нормализации треков"

        let presetActionsStack = NSStackView(views: [
            dspSaveNewPresetButton,
            dspUpdatePresetButton,
            dspRenamePresetButton,
            dspDeletePresetButton,
            dspCloudSyncButton
        ])
        presetActionsStack.orientation = .horizontal
        presetActionsStack.alignment = .centerY
        presetActionsStack.spacing = 6

        dspPresetSubtitleLabel = makeMusicSubcaption(
            isEn
                ? "Presets are available for quick selection in the Web PWA and macOS menu bar"
                : "Пресеты доступны для быстрого выбора в Web PWA и верхнем меню macOS"
        )

        let presetRightStack = NSStackView(views: [dspPresetPopUp, presetActionsStack, dspPresetSubtitleLabel])
        presetRightStack.orientation = .vertical
        presetRightStack.alignment = .leading
        presetRightStack.spacing = 6
        dspPresetSubtitleLabel.widthAnchor.constraint(equalTo: presetRightStack.widthAnchor).isActive = true

        dspRoomCorrectionSwitch = makeCheckbox(
            title: isEn ? "Enable 64-bit Room Acoustic Correction (Auto-PEQ)" : "Включить 64-битную коррекцию акустики комнаты (Auto-PEQ)",
            action: #selector(roomCorrectionSwitchToggled(_:))
        )

        dspRoomProfilePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        dspRoomProfilePopUp.controlSize = .small
        dspRoomProfilePopUp.target = self
        dspRoomProfilePopUp.action = #selector(roomProfileSelectionChanged(_:))
        dspRoomProfilePopUp.widthAnchor.constraint(equalToConstant: 195).isActive = true

        dspRoomInspectButton = NSButton(title: isEn ? "📈 Graph & PEQ…" : "📈 АЧХ и фильтры…", target: self, action: #selector(showRoomProfileInspectorClicked))
        dspRoomInspectButton.bezelStyle = .rounded
        dspRoomInspectButton.controlSize = .small

        dspRoomRenameButton = NSButton(title: isEn ? "Rename…" : "Имя…", target: self, action: #selector(renameSelectedRoomProfileClicked))
        dspRoomRenameButton.bezelStyle = .rounded
        dspRoomRenameButton.controlSize = .small

        dspRoomDeleteButton = NSButton(title: isEn ? "Delete" : "Удалить", target: self, action: #selector(deleteSelectedRoomProfileClicked))
        dspRoomDeleteButton.bezelStyle = .rounded
        dspRoomDeleteButton.controlSize = .small

        let roomControlsRow = NSStackView(views: [
            dspRoomProfilePopUp,
            dspRoomInspectButton,
            dspRoomRenameButton,
            dspRoomDeleteButton
        ])
        roomControlsRow.orientation = .horizontal
        roomControlsRow.alignment = .centerY
        roomControlsRow.spacing = 6

        dspRoomStatusLabel = makeStatusCaption(
            isEn
                ? "Measure room response using your iPhone / iPad microphone in the PWA ('Signal Path')"
                : "Замерьте АЧХ микрофоном iPhone / iPad в PWA (окно «Тракт сигнала»)"
        )
        dspRoomStatusLabel.lineBreakMode = .byWordWrapping

        let roomIndentedDetails = NSStackView(views: [roomControlsRow, dspRoomStatusLabel])
        roomIndentedDetails.orientation = .vertical
        roomIndentedDetails.alignment = .leading
        roomIndentedDetails.spacing = 5
        dspRoomStatusLabel.widthAnchor.constraint(equalTo: roomIndentedDetails.widthAnchor).isActive = true
        let roomIndentedWrap = makeIndentedViewContainer(roomIndentedDetails)

        let roomRightStack = NSStackView(views: [dspRoomCorrectionSwitch, roomIndentedWrap])
        roomRightStack.orientation = .vertical
        roomRightStack.alignment = .leading
        roomRightStack.spacing = 6
        roomIndentedWrap.widthAnchor.constraint(equalTo: roomRightStack.widthAnchor).isActive = true

        let configurePopUp: (NSPopUpButton, CGFloat) -> Void = { pop, width in
            pop.controlSize = .regular
            pop.target = self
            pop.action = #selector(self.dspSettingsControlChanged(_:))
            pop.widthAnchor.constraint(equalToConstant: width).isActive = true
        }

        dspModePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        configurePopUp(dspModePopUp, 325)
        let modeItems: [(String, DSPEngineMode)] = isEn
            ? [
                ("Bit-Perfect Passthrough (Off)", .bitPerfectPassthrough),
                ("DSD DoP / Native (7th-Order 7EC SDM)", .sdmDoP),
                ("HQ NOS PCM (705.6/768 kHz LNS15)", .hqNOSPCM)
            ]
            : [
                ("Bit-Perfect Passthrough (Выкл)", .bitPerfectPassthrough),
                ("DSD DoP / Native (7-порядковый 7EC SDM)", .sdmDoP),
                ("HQ NOS PCM (705.6/768 кГц LNS15)", .hqNOSPCM)
            ]
        for (title, m) in modeItems {
            dspModePopUp.addItem(withTitle: title)
            dspModePopUp.lastItem?.representedObject = m.rawValue
        }

        dspRatePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        configurePopUp(dspRatePopUp, 325)
        let rateItems: [(String, Int)] = isEn
            ? [
                ("DSD64 (2.82 MHz / DoP 176.4)", 64),
                ("DSD128 (5.64 MHz / DoP 352.8)", 128),
                ("DSD256 (11.29 MHz / DoP 705.6)", 256),
                ("DSD512 (22.58 MHz • UPnP Native DSD)", 512)
            ]
            : [
                ("DSD64 (2.82 МГц / DoP 176.4)", 64),
                ("DSD128 (5.64 МГц / DoP 352.8)", 128),
                ("DSD256 (11.29 МГц / DoP 705.6)", 256),
                ("DSD512 (22.58 МГц • UPnP Native DSD)", 512)
            ]
        for (title, tag) in rateItems {
            dspRatePopUp.addItem(withTitle: title)
            dspRatePopUp.lastItem?.tag = tag
        }

        dspProfilePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        configurePopUp(dspProfilePopUp, 325)
        let profItems: [(String, Int)] = isEn
            ? [
                ("7EC-Transient (OBG 1.38 — Punch)", SDM7Profile.transient.rawValue),
                ("7EC-Balanced (OBG 1.50 — Reference)", SDM7Profile.balanced.rawValue),
                ("7EC-Super (OBG 1.62 — Max Stage)", SDM7Profile.superWide.rawValue)
            ]
            : [
                ("7EC-Transient (OBG 1.38 — Панч)", SDM7Profile.transient.rawValue),
                ("7EC-Balanced (OBG 1.50 — Референс)", SDM7Profile.balanced.rawValue),
                ("7EC-Super (OBG 1.62 — Макс. глубина)", SDM7Profile.superWide.rawValue)
            ]
        for (title, tag) in profItems {
            dspProfilePopUp.addItem(withTitle: title)
            dspProfilePopUp.lastItem?.tag = tag
        }

        dspTrellisPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        configurePopUp(dspTrellisPopUp, 325)
        let trellisItems: [(String, Int)] = isEn
            ? [
                ("Greedy M=1 (4 Radix-4 Branches)", 1),
                ("Trellis M=4 (8 Branches • L=20)", 4),
                ("Trellis M=8 (16 Branches • L=20)", 8),
                ("Trellis M=16 (32 Branches • L=20 Ultra)", 16)
            ]
            : [
                ("Greedy M=1 (4 ветви Radix-4)", 1),
                ("Trellis M=4 (8 ветвей • L=20)", 4),
                ("Trellis M=8 (16 ветвей • L=20)", 8),
                ("Trellis M=16 (32 ветви • L=20 Ультра)", 16)
            ]
        for (title, tag) in trellisItems {
            dspTrellisPopUp.addItem(withTitle: title)
            dspTrellisPopUp.lastItem?.tag = tag
        }

        dspOversamplerPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        configurePopUp(dspOversamplerPopUp, 325)
        let osItems: [(String, String)] = [
            ("Accelerate AMX FP64 (64k • Min-Phase)", "amx:min"),
            ("Accelerate AMX FP64 (64k • Linear-Phase)", "amx:lin"),
            ("Sinc-M 262k Ultra (FP64 • Linear-Phase)", "metal:lin"),
            ("Sinc-M 262k Apodizing (FP64 • Min-Phase)", "metal:min")
        ]
        for (title, rep) in osItems {
            dspOversamplerPopUp.addItem(withTitle: title)
            dspOversamplerPopUp.lastItem?.representedObject = rep
        }

        dspClockPolicyPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        configurePopUp(dspClockPolicyPopUp, 325)
        let clockItems: [(String, ClockGridPolicy, String)] = [
            (
                isEn ? "Auto (DoP: SACD 44.1k • Native: Dual-Grid)" : "Авто (DoP: SACD 44.1k • Native: Dual-Grid)",
                .adaptiveDualGrid,
                isEn
                    ? "Recommended: strictly uses standard SACD 44.1k carriers (176.4/352.8/705.6 kHz) via 256-tap FP64 ASRC for local USB/S/PDIF DoP, and synchronous 44.1k/48k Dual-Grid for UPnP Native DSD."
                    : "Рекомендуется: строго использует стандартную сетку SACD 44.1k (176.4/352.8/705.6 кГц) с 256-tap FP64 ASRC для локального USB/S/PDIF DoP и синхронный Dual-Grid 44.1k/48k для сетевого UPnP Native DSD."
            ),
            (
                isEn ? "Strict SACD 44.1k (ASRC for 48k)" : "Строго SACD 44.1k (ASRC для 48k)",
                .strictSACD44k1,
                isEn
                    ? "Locks 1-bit DSD modulation strictly to the SACD 44.1 kHz family (2.82/5.64/11.29/22.58 MHz) on both USB DoP and UPnP Native DSD."
                    : "Фиксирует 1-битную модуляцию строго на сетке SACD 44.1 кГц (2.82/5.64/11.29/22.58 МГц) как по USB DoP, так и по UPnP Native DSD."
            ),
            (
                isEn ? "Dual-Grid 44.1k / 48k (incl. 384/768k DoP)" : "Dual-Grid 44.1k / 48k (вкл. DoP 384/768k)",
                .forceDualGridDoP,
                isEn
                    ? "Sends non-standard 192/384/768 kHz DoP carriers on 48/96/192 kHz tracks without ASRC. Only for USB DACs that explicitly decode 48k-grid DoP (XMOS I²S DDCs like Singxer require SACD 44.1k for DoP)."
                    : "Отправляет нестандартный DoP 192/384/768 кГц на треках 48/96/192 кГц без ASRC. Только для USB-ЦАП с явной поддержкой 48k DoP (интерфейсы XMOS I²S, включая Singxer, по DoP требуют SACD 44.1k)."
            )
        ]
        for (title, pol, tip) in clockItems {
            dspClockPolicyPopUp.addItem(withTitle: title)
            dspClockPolicyPopUp.lastItem?.representedObject = pol.rawValue
            dspClockPolicyPopUp.lastItem?.toolTip = tip
        }

        dspHeadroomPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        configurePopUp(dspHeadroomPopUp, 325)
        dspHeadroomPopUp.autoenablesItems = false
        let headroomItems: [(String, Double)] = isEn
            ? [
                ("0.0 dB (PCM Full Scale • NOS Only)", 0.0),
                ("-0.5 dB (HQ NOS Reference • ISP Safe)", -0.5),
                ("-1.0 dB (HQ NOS Peak Margin)", -1.0),
                ("-2.5 dB (DSD High Output)", -2.5),
                ("-3.0 dB (DSD Standard)", -3.0),
                ("-3.5 dB (SACD 7EC Reference)", -3.5),
                ("-4.5 dB (Max Peak Headroom)", -4.5),
                ("-6.0 dB (Studio Master)", -6.0)
            ]
            : [
                ("0.0 дБ (Полная шкала PCM • только NOS)", 0.0),
                ("-0.5 дБ (Референс HQ NOS • защита ISP)", -0.5),
                ("-1.0 дБ (HQ NOS • запас пиков)", -1.0),
                ("-2.5 дБ (Высокий уровень DSD)", -2.5),
                ("-3.0 дБ (Стандарт DSD)", -3.0),
                ("-3.5 дБ (Референс SACD 7EC)", -3.5),
                ("-4.5 дБ (Макс. запас пиков)", -4.5),
                ("-6.0 дБ (Студийный мастер)", -6.0)
            ]
        for (title, db) in headroomItems {
            dspHeadroomPopUp.addItem(withTitle: title)
            dspHeadroomPopUp.lastItem?.representedObject = db
        }

        dspNosMaxRatePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        configurePopUp(dspNosMaxRatePopUp, 325)
        let nosRateItems: [(String, Int)] = isEn
            ? [
                ("705.6 / 768 kHz (16× Max Hi-Rate NOS)", 768_000),
                ("352.8 / 384 kHz (8× DXD Grid)", 384_000),
                ("176.4 / 192 kHz (4× S/PDIF / Coax)", 192_000)
            ]
            : [
                ("705.6 / 768 кГц (16× Макс. USB / I²S)", 768_000),
                ("352.8 / 384 кГц (8× DXD сетка)", 384_000),
                ("176.4 / 192 кГц (4× Коаксиал / AES)", 192_000)
            ]
        for (title, rateTag) in nosRateItems {
            dspNosMaxRatePopUp.addItem(withTitle: title)
            dspNosMaxRatePopUp.lastItem?.tag = rateTag
        }

        dspNosDitherPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        configurePopUp(dspNosDitherPopUp, 325)
        let ditherItems: [(String, NOSPCMDitherMode)] = isEn
            ? [
                ("LNS15 (24-bit Reference • -48 dB)", .lns15),
                ("LNS15 (20-bit Discrete R2R • -48 dB)", .lns15R2R20),
                ("NS9 (20-bit Gentle Tube/R2R • -38 dB)", .ns9R2R20),
                ("TPDF (24-bit Linear Triangular Dither)", .tpdf)
            ]
            : [
                ("LNS15 (24-bit Reference • -48 дБ)", .lns15),
                ("LNS15 (20-bit R2R матрица • -48 дБ)", .lns15R2R20),
                ("NS9 (20-bit Мягкий R2R / Лампа • -38 дБ)", .ns9R2R20),
                ("TPDF (24-bit Линейный дизеринг)", .tpdf)
            ]
        for (title, dm) in ditherItems {
            dspNosDitherPopUp.addItem(withTitle: title)
            dspNosDitherPopUp.lastItem?.representedObject = dm.rawValue
        }

        dspDeClipPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        dspDeClipPopUp.controlSize = .regular
        dspDeClipPopUp.target = self
        dspDeClipPopUp.action = #selector(dspDeClipModeChanged(_:))
        dspDeClipPopUp.widthAnchor.constraint(equalToConstant: 325).isActive = true
        for m in MasteringDeClipMode.allCases {
            dspDeClipPopUp.addItem(withTitle: m.title(isEnglish: isEn))
            dspDeClipPopUp.lastItem?.representedObject = m.rawValue
            dspDeClipPopUp.lastItem?.toolTip = m.subtitle(isEnglish: isEn)
        }

        dspDeEsserPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        dspDeEsserPopUp.controlSize = .regular
        dspDeEsserPopUp.target = self
        dspDeEsserPopUp.action = #selector(dspDeEsserModeChanged(_:))
        dspDeEsserPopUp.widthAnchor.constraint(equalToConstant: 325).isActive = true
        for m in MasteringDeEsserMode.allCases {
            dspDeEsserPopUp.addItem(withTitle: m.title(isEnglish: isEn))
            dspDeEsserPopUp.lastItem?.representedObject = m.rawValue
            dspDeEsserPopUp.lastItem?.toolTip = m.subtitle(isEnglish: isEn)
        }

        dspLateNightPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        dspLateNightPopUp.controlSize = .regular
        dspLateNightPopUp.target = self
        dspLateNightPopUp.action = #selector(dspLateNightModeChanged(_:))
        dspLateNightPopUp.widthAnchor.constraint(equalToConstant: 325).isActive = true
        for m in LateNightDRCMode.allCases {
            dspLateNightPopUp.addItem(withTitle: m.title(isEnglish: isEn))
            dspLateNightPopUp.lastItem?.representedObject = m.rawValue
            dspLateNightPopUp.lastItem?.toolTip = m.subtitle(isEnglish: isEn)
        }

        dspIsiSwitch = makeCheckbox(
            title: isEn ? "Inter-Symbol Interference regularizer (ISI)" : "Подавитель межсимвольной интерференции (ISI)",
            action: #selector(dspSettingsControlChanged(_:))
        )
        dspZohSwitch = makeCheckbox(
            title: isEn ? "NOS DAC staircase compensation (ZOH sinc⁻¹)" : "Компенсация ступеньки NOS ЦАП (ZOH sinc⁻¹)",
            action: #selector(dspSettingsControlChanged(_:))
        )
        dspIspSwitch = makeCheckbox(
            title: isEn ? "True Peak inter-sample overload protection (ISP)" : "Защита от межсэмпловых пиков (True Peak ISP)",
            action: #selector(dspSettingsControlChanged(_:))
        )
        dspHogSwitch = makeCheckbox(
            title: isEn ? "Exclusive DAC access (Hog & Integer Mode)" : "Эксклюзивный захват ЦАП (Hog & Integer Mode)",
            action: #selector(dspSettingsControlChanged(_:))
        )

        dspHiResBridgeInstallButton = NSButton(
            title: isEn ? "Install 192 kHz Driver…" : "Установить драйвер 192 кГц…",
            target: self,
            action: #selector(installHiResBridgeDriverClicked)
        )
        dspHiResBridgeInstallButton.bezelStyle = .rounded
        dspHiResBridgeInstallButton.controlSize = .small
        dspHiResBridgeInstallButton.toolTip = isEn
            ? "Installs AMR Hi-Res Virtual Transport (44.1–384 kHz) into /Library/Audio/Plug-Ins/HAL for 1:1 176.4/192 kHz capture during Hog Mode"
            : "Устанавливает виртуальный транспорт AMR Hi-Res (44.1–384 кГц) в /Library/Audio/Plug-Ins/HAL для бит-точного захвата 176.4/192 кГц в Hog Mode"

        dspHiResBridgeRemoveButton = NSButton(
            title: isEn ? "Uninstall…" : "Удалить драйвер…",
            target: self,
            action: #selector(removeHiResBridgeDriverClicked)
        )
        dspHiResBridgeRemoveButton.bezelStyle = .rounded
        dspHiResBridgeRemoveButton.controlSize = .small
        dspHiResBridgeRemoveButton.isHidden = true

        dspHiResBridgeSpinner = NSProgressIndicator()
        dspHiResBridgeSpinner.style = .spinning
        dspHiResBridgeSpinner.controlSize = .small
        dspHiResBridgeSpinner.isDisplayedWhenStopped = false
        dspHiResBridgeSpinner.isHidden = true

        let hiResBridgeBtnRow = NSStackView(views: [dspHiResBridgeInstallButton, dspHiResBridgeRemoveButton, dspHiResBridgeSpinner])
        hiResBridgeBtnRow.orientation = .horizontal
        hiResBridgeBtnRow.alignment = .centerY
        hiResBridgeBtnRow.spacing = 6

        dspHiResBridgeStatusLabel = makeStatusCaption(
            isEn
                ? "1:1 Bit-Perfect capture bridge for 176.4 / 192 kHz tracks in Hog Mode"
                : "Виртуальный клок-мост для захвата 176.4 / 192 кГц 1:1 при активном Hog Mode"
        )
        dspHiResBridgeStatusLabel.lineBreakMode = .byWordWrapping
        dspHiResBridgeStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let hiResBridgeStack = NSStackView(views: [hiResBridgeBtnRow, dspHiResBridgeStatusLabel])
        hiResBridgeStack.orientation = .vertical
        hiResBridgeStack.alignment = .leading
        hiResBridgeStack.spacing = 4
        dspHiResBridgeStatusLabel.widthAnchor.constraint(equalTo: hiResBridgeStack.widthAnchor).isActive = true

        dspStatusLabel = makeStatusCaption(
            isEn
                ? "DSP: Bit-Perfect Passthrough (no conversion)"
                : "DSP: Bit-Perfect Passthrough (без конвертации)"
        )
        dspStatusLabel.lineBreakMode = .byWordWrapping
        dspStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let modeRow = makeMusicControlRow(category: isEn ? "Engine Mode:" : "Режим движка:", control: dspModePopUp, subtitle: nil)
        let oversamplerRow = makeMusicControlRow(category: isEn ? "Oversampler:" : "Оверсэмплер:", control: dspOversamplerPopUp, subtitle: nil)
        let headroomRow = makeMusicControlRow(category: "Headroom:", control: dspHeadroomPopUp, subtitle: nil)
        let ispRow = makeMusicCheckboxRow(category: "", checkbox: dspIspSwitch, subtitle: nil)
        let hogRow = makeMusicCheckboxRow(category: "", checkbox: dspHogSwitch, subtitle: nil)

        let dsdRateRow = makeMusicControlRow(category: isEn ? "DSD Rate:" : "Кратность DSD:", control: dspRatePopUp, subtitle: nil)
        let dsdProfileRow = makeMusicControlRow(category: isEn ? "7EC Profile:" : "Профиль 7EC:", control: dspProfilePopUp, subtitle: nil)
        let dsdTrellisRow = makeMusicControlRow(category: "Trellis Viterbi:", control: dspTrellisPopUp, subtitle: nil)
        let dsdClockRow = makeMusicControlRow(category: isEn ? "DSD Clock:" : "Сетка DSD:", control: dspClockPolicyPopUp, subtitle: nil)
        let dsdIsiRow = makeMusicCheckboxRow(
            category: "",
            checkbox: dspIsiSwitch,
            subtitle: isEn
                ? "Transition density regularization to lower DAC even-order distortion."
                : "Регуляризация плотности фронтов переключения 1-битного потока."
        )

        let nosRateRow = makeMusicControlRow(category: isEn ? "NOS Rate:" : "Частота NOS:", control: dspNosMaxRatePopUp, subtitle: nil)
        let nosDitherRow = makeMusicControlRow(category: isEn ? "NOS Shaper:" : "Шейпер NOS:", control: dspNosDitherPopUp, subtitle: nil)
        let nosZohRow = makeMusicCheckboxRow(category: "", checkbox: dspZohSwitch, subtitle: nil)

        self.dspEngineModeRow = modeRow
        self.dspSharedEngineRows = [oversamplerRow, headroomRow, ispRow]
        self.dspHogModeRow = hogRow
        self.dspDsdOptionRows = [dsdRateRow, dsdProfileRow, dsdTrellisRow, dsdClockRow, dsdIsiRow]
        self.dspNosOptionRows = [nosRateRow, nosDitherRow, nosZohRow]

        return makeMusicPreferencePage(sections: [
            [
                makeMusicTwoColumnRow(category: isEn ? "DSP Preset:" : "Пресет DSP:", rightContent: presetRightStack, topLabelOffset: 3)
            ],
            [
                makeMusicTwoColumnRow(category: isEn ? "Room EQ:" : "АЧХ комнаты:", rightContent: roomRightStack, topLabelOffset: 1)
            ],
            [
                modeRow,
                oversamplerRow,
                headroomRow,
                ispRow,
                hogRow
            ],
            [
                dsdRateRow,
                dsdProfileRow,
                dsdTrellisRow,
                dsdClockRow,
                dsdIsiRow
            ],
            [
                nosRateRow,
                nosDitherRow,
                nosZohRow
            ],
            [
                makeMusicControlRow(category: "De-Clipper:", control: dspDeClipPopUp, subtitle: nil),
                makeMusicControlRow(category: "De-Esser:", control: dspDeEsserPopUp, subtitle: nil),
                makeMusicControlRow(category: isEn ? "Night Mode:" : "Ночной режим:", control: dspLateNightPopUp, subtitle: nil)
            ],
            [
                makeMusicTwoColumnRow(category: isEn ? "192 kHz Bridge:" : "Мост 192 кГц:", rightContent: hiResBridgeStack, topLabelOffset: 2),
                makeMusicTwoColumnRow(category: isEn ? "Status:" : "Состояние:", rightContent: dspStatusLabel, topLabelOffset: 0)
            ]
        ], compactSpacing: true)
    }
}
