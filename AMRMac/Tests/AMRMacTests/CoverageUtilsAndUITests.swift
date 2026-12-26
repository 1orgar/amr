//
//  CoverageUtilsAndUITests.swift
//  AMRMacTests
//
//  Comprehensive, deterministic XCTest suite covering:
//  - Utils: DiagnosticLogger, AppStorageProvider, AppSecretStore, AMRLocalization, SystemPermissionsManager
//  - UI/Settings: SettingsWindow, SettingsControls, and all SettingsWindow+* extensions
//  - UI & System: MenuManager, QRCodeWindow, LaunchAtLoginManager
//  - Models: BookletModels, CatalogModels, Models, ResponseModels
//  - Web UI Request #40 invariants & Node.js VM syntax/function verification
//

import XCTest
import AppKit
import CoreAudio
@testable import AMRMac

final class CoverageUtilsAndUITests: XCTestCase {

    // MARK: - Offscreen Drawing Helper

    @MainActor
    private func renderViewOffscreen(_ view: NSView, appearanceName: NSAppearance.Name) {
        let width = max(Int(ceil(view.bounds.width)), 64)
        let height = max(Int(ceil(view.bounds.height)), 32)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
            XCTFail("Failed to allocate offscreen NSGraphicsContext")
            return
        }

        let prevAppearance = view.appearance
        view.appearance = NSAppearance(named: appearanceName)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        view.layoutSubtreeIfNeeded()
        view.draw(view.bounds)
        if let btn = view as? NSButton {
            btn.cell?.draw(withFrame: btn.bounds, in: btn)
        }
        for sub in view.subviews {
            sub.draw(sub.bounds)
            if let btn = sub as? NSButton {
                btn.cell?.draw(withFrame: btn.bounds, in: btn)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        view.appearance = prevAppearance
    }

    // MARK: - 1. DiagnosticLogger Multi-Generation Rotation, Migration & Symlink Guards

    @MainActor
    func testDiagnosticLoggerPresetsRotationMigrationAndSymlinkGuards() throws {
        let prevLang = AMRLocalization.overrideIsEnglishForTesting
        defer { AMRLocalization.overrideIsEnglishForTesting = prevLang }

        // 1. LogRotationPreset localized titles across 1, 3, 5, and 10 archives (EN & RU)
        let singlePreset = LogRotationPreset(tag: 101, maxFileSizeMB: 1, maxBackupCount: 1)
        XCTAssertTrue(singlePreset.localizedTitle(isEn: true).contains("1 MB × 1 archives (up to 2 MB)"))
        XCTAssertTrue(singlePreset.localizedTitle(isEn: false).contains("1 МБ × 1 архив (до 2 МБ)"))

        XCTAssertEqual(LogRotationPreset.presets.map(\.tag), [203, 505, 1005, 2510])
        for preset in LogRotationPreset.presets {
            let enTitle = preset.localizedTitle(isEn: true)
            let ruTitle = preset.localizedTitle(isEn: false)
            XCTAssertTrue(enTitle.contains("archives"))
            if preset.maxBackupCount == 3 {
                XCTAssertTrue(ruTitle.contains("архива"), "Expected 'архива' for 3 backups, got: \(ruTitle)")
            } else {
                XCTAssertTrue(ruTitle.contains("архивов"), "Expected 'архивов' for \(preset.maxBackupCount) backups, got: \(ruTitle)")
            }
        }

        // 2. formatByteCount across 0, <1024, <1MB, >=1MB
        XCTAssertEqual(DiagnosticLogger.formatByteCount(0, isEn: true), "0 KB")
        XCTAssertEqual(DiagnosticLogger.formatByteCount(0, isEn: false), "0 КБ")
        XCTAssertEqual(DiagnosticLogger.formatByteCount(512, isEn: true), "512 B")
        XCTAssertEqual(DiagnosticLogger.formatByteCount(512, isEn: false), "512 Б")
        XCTAssertEqual(DiagnosticLogger.formatByteCount(2048, isEn: true), "2.0 KB")
        XCTAssertEqual(DiagnosticLogger.formatByteCount(2048, isEn: false), "2.0 КБ")
        XCTAssertEqual(DiagnosticLogger.formatByteCount(3 * 1024 * 1024, isEn: true), "3.00 MB")
        XCTAssertEqual(DiagnosticLogger.formatByteCount(3 * 1024 * 1024, isEn: false), "3.00 МБ")

        // 3. Default init storage lookup (unset vs stored keys)
        let fm = FileManager.default
        let tempBase = fm.temporaryDirectory.appendingPathComponent("AMRDiagLoggerTests_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempBase, withIntermediateDirectories: true)

        let defaultsPrefix = "TestDef_\(UUID().uuidString)"
        defer {
            AppStorageProvider.shared.removeObject(forKey: "\(defaultsPrefix)FileLoggingEnabled")
            AppStorageProvider.shared.removeObject(forKey: "\(defaultsPrefix)LogMaxFileSizeMB")
            AppStorageProvider.shared.removeObject(forKey: "\(defaultsPrefix)LogMaxBackupCount")
            try? fm.removeItem(at: tempBase)
        }

        let unsetLogger = DiagnosticLogger(
            customDirectoryURL: tempBase.appendingPathComponent("unset", isDirectory: true),
            storageKeyPrefix: defaultsPrefix,
            installStdioTeeAllowed: false
        )
        XCTAssertFalse(unsetLogger.isEnabled)
        XCTAssertEqual(unsetLogger.maxFileSizeMB, 5)
        XCTAssertEqual(unsetLogger.maxBackupCount, 5)
        unsetLogger.setupAtLaunch() // no-op when disabled

        AppStorageProvider.shared.set(true, forKey: "\(defaultsPrefix)FileLoggingEnabled")
        AppStorageProvider.shared.set(10, forKey: "\(defaultsPrefix)LogMaxFileSizeMB")
        AppStorageProvider.shared.set(5, forKey: "\(defaultsPrefix)LogMaxBackupCount")
        let storedLogger = DiagnosticLogger(
            customDirectoryURL: tempBase.appendingPathComponent("stored", isDirectory: true),
            storageKeyPrefix: defaultsPrefix,
            installStdioTeeAllowed: false
        )
        XCTAssertTrue(storedLogger.isEnabled)
        XCTAssertEqual(storedLogger.maxFileSizeMB, 10)
        XCTAssertEqual(storedLogger.maxBackupCount, 5)
        XCTAssertEqual(storedLogger.activePresetTag(), 1005)

        // 4. Isolated logger with 1024-byte threshold, 3 backups, legacy amr.old.log migration & launch rotation
        let rotDir = tempBase.appendingPathComponent("rot", isDirectory: true)
        try fm.createDirectory(at: rotDir, withIntermediateDirectories: true)
        let rotPrefix = "TestRot_\(UUID().uuidString)"
        defer {
            AppStorageProvider.shared.removeObject(forKey: "\(rotPrefix)FileLoggingEnabled")
            AppStorageProvider.shared.removeObject(forKey: "\(rotPrefix)LogMaxFileSizeMB")
            AppStorageProvider.shared.removeObject(forKey: "\(rotPrefix)LogMaxBackupCount")
        }

        let legacyOldURL = rotDir.appendingPathComponent("amr.old.log")
        let activeLogURL = rotDir.appendingPathComponent("amr.log")
        try Data("LEGACY_OLD_ARCHIVE\n".utf8).write(to: legacyOldURL)
        try Data((String(repeating: "X", count: 1300) + "\n").utf8).write(to: activeLogURL)

        let logger = DiagnosticLogger(
            customDirectoryURL: rotDir,
            maxLogFileBytesOverride: 1024,
            maxBackupCountOverride: 3,
            storageKeyPrefix: rotPrefix,
            installStdioTeeAllowed: false
        )
        XCTAssertEqual(logger.maxLogFileBytes, 1024)
        XCTAssertEqual(logger.maxBackupCount, 3)

        // Enabling migrates amr.old.log -> amr.1.log, then rotates oversized amr.log -> amr.1.log (shifting legacy to amr.2.log)
        logger.isEnabled = true
        logger.isEnabled = true // unchanged setter guard
        XCTAssertFalse(fm.fileExists(atPath: legacyOldURL.path), "Legacy amr.old.log must be migrated on enableLogging()")
        XCTAssertTrue(fm.fileExists(atPath: logger.archiveFileURL(index: 1).path))
        XCTAssertTrue(fm.fileExists(atPath: logger.archiveFileURL(index: 2).path))
        let migratedContent = try String(contentsOf: logger.archiveFileURL(index: 2), encoding: .utf8)
        XCTAssertTrue(migratedContent.contains("LEGACY_OLD_ARCHIVE"))

        // Multi-generation shifting across 3 more >1024-byte payloads (prunes generation 4)
        for gen in 1...3 {
            let line = "GEN_\(gen)_" + String(repeating: "Z", count: 1150)
            logger.appendDiagnosticLineForTesting(line)
        }
        XCTAssertTrue(fm.fileExists(atPath: logger.archiveFileURL(index: 1).path))
        XCTAssertTrue(fm.fileExists(atPath: logger.archiveFileURL(index: 2).path))
        XCTAssertTrue(fm.fileExists(atPath: logger.archiveFileURL(index: 3).path))
        XCTAssertFalse(fm.fileExists(atPath: logger.archiveFileURL(index: 4).path), "Archives beyond maxBackupCount=3 must be pruned")
        XCTAssertEqual(logger.rotatedArchiveURLs().count, 3)

        // Extensionless baseURL branch in archiveFileURL
        let noExtArchive = logger.archiveFileURL(index: 2, forBaseURL: rotDir.appendingPathComponent("daemonlog"))
        XCTAssertEqual(noExtArchive.lastPathComponent, "daemonlog.2")

        // logFileSizeDescription() with rotated archives in EN and RU
        AMRLocalization.overrideIsEnglishForTesting = true
        let enSizeDesc = logger.logFileSizeDescription()
        XCTAssertTrue(enSizeDesc.contains("rotated") && enSizeDesc.contains("total"), "Unexpected EN size desc: \(enSizeDesc)")

        AMRLocalization.overrideIsEnglishForTesting = false
        let ruSizeDesc = logger.logFileSizeDescription()
        XCTAssertTrue(ruSizeDesc.contains("архивов:") && ruSizeDesc.contains("всего"), "Unexpected RU size desc: \(ruSizeDesc)")

        // Explicit rotateNow(), openLogFile(), revealInFinder()
        logger.appendDiagnosticLineForTesting("Manual rotation checkpoint")
        XCTAssertTrue(logger.rotateNow())
        logger.openLogFile()
        logger.revealInFinder()

        // updateRotationPolicy + excess archive pruning + activePresetTag
        try Data("STALE_5".utf8).write(to: logger.archiveFileURL(index: 5))
        logger.updateRotationPolicy(maxFileSizeMB: 2, maxBackupCount: 3)
        XCTAssertEqual(logger.maxFileSizeMB, 2)
        XCTAssertEqual(logger.maxBackupCount, 3)
        XCTAssertEqual(logger.activePresetTag(), 203)
        XCTAssertFalse(fm.fileExists(atPath: logger.archiveFileURL(index: 5).path))

        logger.updateRotationPolicy(maxFileSizeMB: 7, maxBackupCount: 4)
        XCTAssertEqual(logger.activePresetTag(), 505, "Custom non-preset policy must return default 505 tag")

        // sanitizeLogToken & rate-limited logClientEvent
        let dirty = "  iPhone\r\n\t\u{07}\u{7F}ProMax_ExtraLongIdentifier  "
        let cleanToken = DiagnosticLogger.sanitizeLogToken(dirty, maxChars: 16)
        XCTAssertFalse(cleanToken.contains("\n"))
        XCTAssertFalse(cleanToken.contains("\r"))
        XCTAssertLessThanOrEqual(cleanToken.count, 16)

        logger.logClientEvent(device: "TestDevice", level: "info", message: "   ") // empty after trim
        for idx in 0..<35 {
            logger.logClientEvent(device: "TestDevice", level: "warn", message: "Event #\(idx)")
        }

        // clearLog() while enabled recreates fresh log with header and 0 archives
        logger.clearLog()
        XCTAssertTrue(logger.rotatedArchiveURLs().isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: logger.logFileURL.path))
        AMRLocalization.overrideIsEnglishForTesting = true
        XCTAssertFalse(logger.logFileSizeDescription().contains("rotated"))

        // Disable logging -> clearLog() removes active log -> rotateNow() on 0-byte file returns false
        logger.isEnabled = false
        logger.clearLog()
        XCTAssertFalse(fm.fileExists(atPath: logger.logFileURL.path))
        XCTAssertFalse(logger.rotateNow(), "rotateNow() on empty 0-byte log must return false")

        // 5. Legacy amr.old.log removal branch when amr.1.log already exists at setupAtLaunch()
        let migDir = tempBase.appendingPathComponent("mig_both", isDirectory: true)
        try fm.createDirectory(at: migDir, withIntermediateDirectories: true)
        let migPrefix = "TestMig_\(UUID().uuidString)"
        AppStorageProvider.shared.set(true, forKey: "\(migPrefix)FileLoggingEnabled")
        defer {
            AppStorageProvider.shared.removeObject(forKey: "\(migPrefix)FileLoggingEnabled")
        }
        try Data("EXISTING_GEN_1".utf8).write(to: migDir.appendingPathComponent("amr.1.log"))
        try Data("STALE_OLD".utf8).write(to: migDir.appendingPathComponent("amr.old.log"))
        let migLogger = DiagnosticLogger(
            customDirectoryURL: migDir,
            maxLogFileBytesOverride: 4096,
            maxBackupCountOverride: 3,
            storageKeyPrefix: migPrefix,
            installStdioTeeAllowed: false
        )
        // Before setupAtLaunch, rotatedArchiveURLs includes both amr.1.log and amr.old.log
        XCTAssertEqual(migLogger.rotatedArchiveURLs().count, 2)
        migLogger.setupAtLaunch()
        XCTAssertFalse(fm.fileExists(atPath: migDir.appendingPathComponent("amr.old.log").path))
        let preservedGen1 = try String(contentsOf: migDir.appendingPathComponent("amr.1.log"), encoding: .utf8)
        XCTAssertEqual(preservedGen1, "EXISTING_GEN_1")

        // 6. Symlink rejection guard (O_NOFOLLOW & lstat S_IFLNK)
        let symDir = tempBase.appendingPathComponent("sym", isDirectory: true)
        try fm.createDirectory(at: symDir, withIntermediateDirectories: true)
        let victimFile = tempBase.appendingPathComponent("victim.txt")
        try Data("PROTECTED_CONTENT".utf8).write(to: victimFile)
        try fm.createSymbolicLink(at: symDir.appendingPathComponent("amr.log"), withDestinationURL: victimFile)

        let symPrefix = "TestSym_\(UUID().uuidString)"
        defer { AppStorageProvider.shared.removeObject(forKey: "\(symPrefix)FileLoggingEnabled") }
        let symLogger = DiagnosticLogger(
            customDirectoryURL: symDir,
            maxLogFileBytesOverride: 1024,
            maxBackupCountOverride: 3,
            storageKeyPrefix: symPrefix,
            installStdioTeeAllowed: false
        )
        symLogger.appendDiagnosticLineForTesting("MUST_NOT_OVERWRITE_VICTIM")
        XCTAssertFalse(symLogger.rotateNow())
        symLogger.openLogFile()
        symLogger.revealInFinder()
        symLogger.clearLog()
        XCTAssertEqual(try String(contentsOf: victimFile, encoding: .utf8), "PROTECTED_CONTENT")
    }

    // MARK: - 2. AppStorageProvider, AppSecretStore, AMRLocalization & SystemPermissionsManager

    func testAppStorageProviderSecretStoreLocalizationAndPermissionsManager() {
        // 1. AppStorageProvider & AMRDataDirectory
        XCTAssertTrue(AppStorageProvider.isRunningUnderXCTest)
        XCTAssertNotNil(AppStorageProvider.activeSuiteName)
        XCTAssertNotNil(AppStorageProvider.testCachesRootDirectory)
        XCTAssertEqual(AMRDataDirectory.applicationSupport.lastPathComponent, "AMR")
        XCTAssertEqual(AMRDataDirectory.logs.lastPathComponent, "AMR")
        XCTAssertEqual(AMRDataDirectory.caches.lastPathComponent, "org.ksholokhov.amr.mac")

        let defaults = AppStorageProvider.shared
        let keyBase = "amr.unit.storage.\(UUID().uuidString)"
        let allKeys = ["bool", "int", "double", "string", "data", "array", "dict"].map { "\(keyBase).\($0)" }
        defer {
            for k in allKeys {
                defaults.removeObject(forKey: k)
            }
        }

        defaults.set(true, forKey: "\(keyBase).bool")
        defaults.set(42, forKey: "\(keyBase).int")
        defaults.set(3.14159, forKey: "\(keyBase).double")
        defaults.set("Hi-Res Lossless", forKey: "\(keyBase).string")
        defaults.set(Data([0xDE, 0xAD, 0xBE, 0xEF]), forKey: "\(keyBase).data")
        defaults.set(["DSD256", "LNS15"], forKey: "\(keyBase).array")
        defaults.set(["rate": 192000, "mode": "nos"], forKey: "\(keyBase).dict")

        XCTAssertTrue(defaults.bool(forKey: "\(keyBase).bool"))
        XCTAssertEqual(defaults.integer(forKey: "\(keyBase).int"), 42)
        XCTAssertEqual(defaults.double(forKey: "\(keyBase).double"), 3.14159, accuracy: 0.00001)
        XCTAssertEqual(defaults.string(forKey: "\(keyBase).string"), "Hi-Res Lossless")
        XCTAssertEqual(defaults.data(forKey: "\(keyBase).data"), Data([0xDE, 0xAD, 0xBE, 0xEF]))
        XCTAssertEqual(defaults.stringArray(forKey: "\(keyBase).array"), ["DSD256", "LNS15"])
        XCTAssertEqual(defaults.dictionary(forKey: "\(keyBase).dict")?["mode"] as? String, "nos")

        for k in allKeys {
            defaults.removeObject(forKey: k)
            XCTAssertNil(defaults.object(forKey: k))
        }

        // 2. AppSecretStore in-memory test keychain isolation & validation
        let secretStore = AppSecretStore.shared
        let account = "unit-secret-\(UUID().uuidString)"
        defer { secretStore.deleteSecret(account: account) }

        XCTAssertEqual(AppSecretStore.serviceName, "org.ksholokhov.amr.client-secrets")
        XCTAssertFalse(secretStore.writeSecret("   ", account: account))
        XCTAssertFalse(secretStore.writeSecret("valid-secret", account: "   "))
        XCTAssertNil(secretStore.readSecret(account: "   "))
        secretStore.deleteSecret(account: "   ")

        XCTAssertTrue(secretStore.writeSecret("  secret_value_123  ", account: "  \(account)  "))
        XCTAssertEqual(secretStore.readSecret(account: account), "secret_value_123")
        secretStore.deleteSecret(account: account)
        XCTAssertNil(secretStore.readSecret(account: account))

        // 3. AMRLocalization
        let prevOverride = AMRLocalization.overrideIsEnglishForTesting
        defer { AMRLocalization.overrideIsEnglishForTesting = prevOverride }

        AMRLocalization.overrideIsEnglishForTesting = true
        XCTAssertTrue(AMRLocalization.isEnglish)
        XCTAssertEqual(AMRLocalization.tr("English", "Русский"), "English")

        AMRLocalization.overrideIsEnglishForTesting = false
        XCTAssertFalse(AMRLocalization.isEnglish)
        XCTAssertEqual(AMRLocalization.tr("English", "Русский"), "Русский")

        AMRLocalization.overrideIsEnglishForTesting = nil
        _ = AMRLocalization.isEnglish

        // 4. SystemPermissionsManager & AMRSystemPermissionsSnapshot
        XCTAssertEqual(AMRPermissionState.granted.rawValue, "granted")
        XCTAssertEqual(AMRPermissionState.denied.rawValue, "denied")
        XCTAssertEqual(AMRPermissionState.notDetermined.rawValue, "notDetermined")

        let snapAllGranted = AMRSystemPermissionsSnapshot(
            automationMusicApp: .granted,
            mediaLibrary: .granted,
            audioProcessTap: .granted
        )
        XCTAssertTrue(snapAllGranted.allGranted)
        XCTAssertFalse(snapAllGranted.hasDenied)

        let snapPending = AMRSystemPermissionsSnapshot(
            automationMusicApp: .granted,
            mediaLibrary: .notDetermined,
            audioProcessTap: .granted
        )
        XCTAssertFalse(snapPending.allGranted)
        XCTAssertFalse(snapPending.hasDenied)

        let snapDeniedTap = AMRSystemPermissionsSnapshot(
            automationMusicApp: .granted,
            mediaLibrary: .granted,
            audioProcessTap: .denied
        )
        XCTAssertFalse(snapDeniedTap.allGranted)
        XCTAssertTrue(snapDeniedTap.hasDenied)

        let snapDeniedAuto = AMRSystemPermissionsSnapshot(
            automationMusicApp: .denied,
            mediaLibrary: .notDetermined,
            audioProcessTap: .notDetermined
        )
        XCTAssertTrue(snapDeniedAuto.hasDenied)

        let permMgr = SystemPermissionsManager.shared
        let liveSnap = permMgr.currentSnapshotWithoutPrompting()
        XCTAssertTrue(liveSnap.allGranted)

        let enLine = permMgr.formattedStatusLine(isEn: true)
        let ruLine = permMgr.formattedStatusLine(isEn: false)
        XCTAssertTrue(enLine.contains("Media Library") && enLine.contains("System Audio"))
        XCTAssertTrue(ruLine.contains("Медиатека") && ruLine.contains("Системное аудио"))

        let callbackLock = NSLock()
        nonisolated(unsafe) var callbackSnapshot: AMRSystemPermissionsSnapshot?
        permMgr.runLaunchPreflightAsync(forceAudioTapProbe: true) { snap in
            callbackLock.withLock { callbackSnapshot = snap }
        }
        XCTAssertEqual(callbackLock.withLock { callbackSnapshot?.allGranted }, true)
        permMgr.recheckOrOpenPrivacySettings()

        // Safe non-prompting queries
        _ = permMgr.queryMusicAppAutomationPermission(askUserIfNeeded: false)
        _ = permMgr.queryMediaLibraryAuthorizationStatus()
    }

    // MARK: - 3. SettingsControls Custom AppKit Drawing, Tracking & Appearance

    @MainActor
    func testSettingsControlsCustomDrawingAndMouseEvents() {
        _ = NSApplication.shared
        let prevLang = AMRLocalization.overrideIsEnglishForTesting
        defer { AMRLocalization.overrideIsEnglishForTesting = prevLang }

        for isEn in [true, false] {
            AMRLocalization.overrideIsEnglishForTesting = isEn
            for tab in SettingsTab.allCases {
                XCTAssertFalse(tab.tabTitle.isEmpty)
                XCTAssertFalse(tab.windowTitle.isEmpty)
                XCTAssertFalse(tab.symbolName.isEmpty)
            }
        }

        if let dark = NSAppearance(named: .darkAqua), let light = NSAppearance(named: .aqua) {
            XCTAssertTrue(MusicSettingsPalette.isDark(dark))
            XCTAssertFalse(MusicSettingsPalette.isDark(light))
        }

        let surface = MusicSurfaceView { MusicSettingsPalette.windowBackground }
        surface.frame = NSRect(x: 0, y: 0, width: 120, height: 40)
        surface.viewDidChangeEffectiveAppearance()
        renderViewOffscreen(surface, appearanceName: .aqua)
        renderViewOffscreen(surface, appearanceName: .darkAqua)

        let card = SettingsCardView(frame: NSRect(x: 0, y: 0, width: 160, height: 60))
        card.viewDidChangeEffectiveAppearance()
        renderViewOffscreen(card, appearanceName: .aqua)
        renderViewOffscreen(card, appearanceName: .darkAqua)

        let flippedDoc = FlippedTabDocumentView(frame: NSRect(x: 0, y: 0, width: 220, height: 60))
        XCTAssertTrue(flippedDoc.isFlipped)
        let flippedClip = FlippedClipView(frame: NSRect(x: 0, y: 0, width: 220, height: 60))
        XCTAssertTrue(flippedClip.isFlipped)

        // MusicCheckboxButton & MusicCheckboxCell (checked/unchecked, enabled/disabled, highlighted, flipped & non-flipped, empty title)
        let checkbox = MusicCheckboxButton(title: "Bit-Perfect Mode", target: nil, action: nil)
        checkbox.frame = NSRect(x: 0, y: 0, width: 200, height: 24)
        let emptyCheckbox = MusicCheckboxButton(title: "", target: nil, action: nil)
        emptyCheckbox.frame = NSRect(x: 0, y: 0, width: 24, height: 24)
        _ = checkbox.cell?.cellSize
        _ = emptyCheckbox.cell?.cellSize
        _ = (checkbox.cell as? MusicCheckboxCell)?.imageRect(forBounds: checkbox.bounds)
        _ = (checkbox.cell as? MusicCheckboxCell)?.titleRect(forBounds: checkbox.bounds)

        flippedDoc.addSubview(checkbox)
        for state in [NSControl.StateValue.on, .off] {
            checkbox.state = state
            for enabled in [true, false] {
                checkbox.isEnabled = enabled
                for highlighted in [false, true] {
                    checkbox.isHighlighted = highlighted
                    renderViewOffscreen(flippedDoc, appearanceName: .aqua)
                    renderViewOffscreen(flippedDoc, appearanceName: .darkAqua)
                }
            }
        }
        checkbox.removeFromSuperview()
        checkbox.state = .on
        checkbox.isEnabled = true
        checkbox.isHighlighted = false
        renderViewOffscreen(checkbox, appearanceName: .darkAqua) // non-flipped checkmark branch
        renderViewOffscreen(emptyCheckbox, appearanceName: .aqua)

        // MusicPillButton (primary & secondary, hover/pressed/disabled states)
        let enterEvent = NSEvent.enterExitEvent(
            with: .mouseEntered,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            trackingNumber: 1,
            userData: nil
        )
        let exitEvent = NSEvent.enterExitEvent(
            with: .mouseExited,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 2,
            trackingNumber: 1,
            userData: nil
        )
        let downEvent = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 1.0
        )

        for isPrimary in [true, false] {
            let pill = MusicPillButton(title: "Apply", isPrimary: isPrimary, width: 92, target: nil, action: nil)
            pill.updateTrackingAreas()
            pill.updateTrackingAreas() // exercises trackingArea replacement
            renderViewOffscreen(pill, appearanceName: .aqua)
            renderViewOffscreen(pill, appearanceName: .darkAqua)
            if let enterEvent {
                pill.mouseEntered(with: enterEvent)
                renderViewOffscreen(pill, appearanceName: .darkAqua)
            }
            pill.isHighlighted = true
            renderViewOffscreen(pill, appearanceName: .aqua)
            pill.isHighlighted = false
            pill.isEnabled = false
            renderViewOffscreen(pill, appearanceName: .darkAqua)
            renderViewOffscreen(pill, appearanceName: .aqua)
            if let exitEvent {
                pill.mouseExited(with: exitEvent)
            }
        }

        // MusicTabButtonView
        var selectedTabFromClick: SettingsTab?
        let tabBtn = MusicTabButtonView(tab: .dsp)
        tabBtn.onSelect = { selectedTabFromClick = $0 }
        tabBtn.updateTrackingAreas()
        tabBtn.updateTrackingAreas()
        tabBtn.setSelected(false)
        if let enterEvent { tabBtn.mouseEntered(with: enterEvent) }
        renderViewOffscreen(tabBtn, appearanceName: .aqua)
        renderViewOffscreen(tabBtn, appearanceName: .darkAqua)
        if let exitEvent { tabBtn.mouseExited(with: exitEvent) }
        tabBtn.setSelected(true)
        tabBtn.viewDidChangeEffectiveAppearance()
        renderViewOffscreen(tabBtn, appearanceName: .aqua)
        renderViewOffscreen(tabBtn, appearanceName: .darkAqua)
        if let downEvent { tabBtn.mouseDown(with: downEvent) }
        XCTAssertEqual(selectedTabFromClick, .dsp)
    }

    // MARK: - 4. SettingsWindow Playback Tab & Signal Path Topology Sheet

    @MainActor
    func testSettingsWindowSignalPathSheetAndPlaybackAudioControls() {
        _ = NSApplication.shared
        let settings = SettingsWindow.shared
        let prevLang = AMRLocalization.overrideIsEnglishForTesting
        let baseline = settings.capturePreferencesSnapshot()
        defer {
            settings.closeSignalPathSheet(commitDacFields: false)
            settings.restorePreferencesSnapshot(baseline)
            settings.window?.orderOut(nil)
            AMRLocalization.overrideIsEnglishForTesting = prevLang
        }

        AMRLocalization.overrideIsEnglishForTesting = true
        settings.show(tab: .playback)

        // 1. populateSampleRates across integer, fractional, and 352.8 kHz DXD rates
        let mockDAC = AudioOutputDevice(
            id: 77,
            uid: "mock-usb-dac",
            name: "Holo Audio May",
            iconName: "hifispeaker.fill",
            currentSampleRate: 352_800,
            availableSampleRates: [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 768_000],
            isDefault: true,
            transportType: "usb",
            isUSB: true,
            maxBitDepth: 32,
            supportsNOS: true,
            supportsDSDDoP: true,
            maxDSDRate: 256
        )
        settings.populateSampleRates(for: mockDAC)
        XCTAssertEqual(settings.sampleRatePopUp.selectedTag(), 352_800)
        XCTAssertTrue(settings.sampleRatePopUp.itemTitles.contains(where: { $0.contains("352.8 kHz (DXD)") }))

        // 2. Playback & Bit-Perfect toggles
        settings.bitPerfectSwitch.state = .off
        settings.bitPerfectToggled(settings.bitPerfectSwitch)
        XCTAssertFalse(BitPerfectLogMonitor.shared.isEnabled)

        settings.bitPerfectSwitch.state = .on
        settings.bitPerfectToggled(settings.bitPerfectSwitch)
        XCTAssertTrue(BitPerfectLogMonitor.shared.isEnabled)

        settings.stereoMasterSwitch.state = .off
        settings.stereoMasterToggled(settings.stereoMasterSwitch)
        XCTAssertFalse(BitPerfectLogMonitor.shared.isStereoMasterEnforcementEnabled)

        settings.dacMutingGuardSwitch.state = .on
        settings.dacMutingGuardToggled(settings.dacMutingGuardSwitch)
        XCTAssertTrue(CoreAudioDeviceManager.shared.isMutingGuardEnabled)
        settings.dacMutingGuardPopUp.selectItem(withTag: 150)
        settings.dacMutingGuardDurationChanged(settings.dacMutingGuardPopUp)
        XCTAssertEqual(CoreAudioDeviceManager.shared.mutingGuardDurationMs, 150)

        settings.lockVolume100Switch.state = .off
        settings.lockVolume100Toggled(settings.lockVolume100Switch)
        XCTAssertFalse(PlaybackStateStore.shared.isVolumeLockedTo100)

        settings.spectralAnalyzerSwitch.state = .off
        settings.spectralAnalyzerToggled(settings.spectralAnalyzerSwitch)
        XCTAssertFalse(SpectralIntegrityAnalyzer.shared.isEnabled)

        settings.updateDLNAStatusLabel()
        settings.refreshSignalPathSummaryLabel()

        // 3. Signal Path Hardware Topology Sheet CRUD
        SignalPathTopologyStore.shared.replace(SignalPathTopologyConfig())
        settings.openSignalPathConfigClicked()
        XCTAssertNotNil(settings.activeSignalPathSheetWindow)

        // Role & Placement localization + role selection auto-defaults
        if let rolePop = settings.signalPathNewRolePopUp {
            for (idx, role) in SignalPathStageRole.allCases.enumerated() {
                XCTAssertFalse(role.localizedMenuTitle(isEn: true).isEmpty)
                XCTAssertFalse(role.localizedMenuTitle(isEn: false).isEmpty)
                XCTAssertFalse(role.localizedBadgeTitle(isEn: true).isEmpty)
                XCTAssertFalse(role.localizedBadgeTitle(isEn: false).isEmpty)
                XCTAssertFalse(role.localizedShortLabel(isEn: true).isEmpty)
                XCTAssertFalse(role.localizedShortLabel(isEn: false).isEmpty)
                rolePop.selectItem(at: idx)
                settings.signalPathNewRoleChanged(rolePop)
                XCTAssertEqual(settings.signalPathNewConnField?.stringValue, role.defaultConnection)
            }
        }
        for pl in SignalPathStagePlacement.allCases {
            XCTAssertFalse(pl.localizedTitle(isEn: true).isEmpty)
            XCTAssertFalse(pl.localizedTitle(isEn: false).isEmpty)
        }

        // DAC Override editing
        settings.signalPathDacOverrideField?.stringValue = "LAiV Harmony DAC 2"
        settings.signalPathDacConnField?.stringValue = "I²S LVDS"
        settings.signalPathDacOverrideEditingEnded()
        XCTAssertEqual(SignalPathTopologyStore.shared.current.dacNameOverride, "LAiV Harmony DAC 2")
        XCTAssertEqual(SignalPathTopologyStore.shared.current.dacConnectionLabel, "I²S LVDS")

        // Add 3 nodes (DDC before DAC, Preamp with empty-name fallback, Power Amp after amp)
        settings.signalPathNewRolePopUp?.selectItem(at: 0) // .ddc
        settings.signalPathNewRoleChanged(settings.signalPathNewRolePopUp!)
        settings.signalPathNewNameField?.stringValue = "Singxer SU-6"
        settings.addSignalPathNodeClicked()

        settings.signalPathNewRolePopUp?.selectItem(at: 4) // .preamp
        settings.signalPathNewRoleChanged(settings.signalPathNewRolePopUp!)
        settings.signalPathNewNameField?.stringValue = "   " // fallback to localizedShortLabel
        settings.addSignalPathNodeClicked()

        settings.signalPathNewRolePopUp?.selectItem(at: 5) // .powerAmp
        settings.signalPathNewRoleChanged(settings.signalPathNewRolePopUp!)
        settings.signalPathNewNameField?.stringValue = "Benchmark AHB2"
        settings.addSignalPathNodeClicked()

        var nodes = SignalPathTopologyStore.shared.current.nodes
        XCTAssertEqual(nodes.count, 3)
        XCTAssertEqual(nodes[0].name, "Singxer SU-6")
        XCTAssertEqual(nodes[1].name, "Preamp")
        XCTAssertEqual(nodes[2].name, "Benchmark AHB2")

        settings.refreshSignalPathSheetControls()

        // Toggle node 1 off and back on
        let toggleBtn = NSButton()
        toggleBtn.identifier = NSUserInterfaceItemIdentifier(nodes[1].id)
        toggleBtn.state = .off
        settings.toggleSignalPathNodeClicked(toggleBtn)
        XCTAssertFalse(SignalPathTopologyStore.shared.current.nodes[1].isEnabled)
        toggleBtn.state = .on
        settings.toggleSignalPathNodeClicked(toggleBtn)
        XCTAssertTrue(SignalPathTopologyStore.shared.current.nodes[1].isEnabled)

        // Move node 2 up, then move it back down
        let moveBtn = NSButton()
        moveBtn.identifier = NSUserInterfaceItemIdentifier(nodes[2].id)
        settings.moveSignalPathNodeUpClicked(moveBtn)
        XCTAssertEqual(SignalPathTopologyStore.shared.current.nodes[1].name, "Benchmark AHB2")
        settings.moveSignalPathNodeDownClicked(moveBtn)
        XCTAssertEqual(SignalPathTopologyStore.shared.current.nodes[2].name, "Benchmark AHB2")

        // Summary text with customization & external amp
        let summary = SignalPathTopologyStore.shared.summaryText(
            isEn: true,
            activeDacName: "CoreAudio DAC",
            hasExternalAmp: true,
            ampName: "Rotel Michi"
        )
        XCTAssertTrue(summary.contains("Singxer SU-6"))
        XCTAssertTrue(summary.contains("LAiV Harmony DAC 2"))
        XCTAssertTrue(summary.contains("Rotel Michi"))
        XCTAssertTrue(summary.contains("Benchmark AHB2"))

        // Remove node 1
        let removeBtn = NSButton()
        removeBtn.identifier = NSUserInterfaceItemIdentifier(nodes[1].id)
        settings.removeSignalPathNodeClicked(removeBtn)
        nodes = SignalPathTopologyStore.shared.current.nodes
        XCTAssertEqual(nodes.count, 2)

        // Dictionary round-trip
        let dict = SignalPathTopologyStore.shared.toDictionary()
        _ = SignalPathTopologyStore.shared.applyDictionary(dict)
        XCTAssertEqual(SignalPathTopologyStore.shared.current.nodes.count, 2)

        // Reset chain, re-add 1 node, save & close sheet
        settings.resetSignalPathTopologyClicked()
        XCTAssertTrue(SignalPathTopologyStore.shared.current.nodes.isEmpty)
        XCTAssertEqual(SignalPathTopologyStore.shared.current.dacNameOverride, "")

        settings.signalPathDacOverrideField?.stringValue = "Denafrips Terminator"
        settings.addSignalPathNodeClicked()
        settings.saveAndCloseSignalPathSheet()
        XCTAssertNil(settings.activeSignalPathSheetWindow)
        XCTAssertEqual(SignalPathTopologyStore.shared.current.dacNameOverride, "Denafrips Terminator")
        XCTAssertEqual(SignalPathTopologyStore.shared.current.nodes.count, 1)

        // Multi-DAC per-device binding, switching in Settings sheet, and disk persistence
        let dacAKey = "AppleUSBAudioEngine:Singxer:G2:1001"
        let dacBKey = "AppleUSBAudioEngine:Chord:Mojo2:2002"
        SignalPathTopologyStore.shared.replace(
            SignalPathTopologyConfig(
                nodes: [
                    SignalPathCustomNode(role: .ddc, name: "Singxer G2", connection: "USB → I²S", placement: .beforeDac),
                    SignalPathCustomNode(role: .preamp, name: "Holo Serene", connection: "XLR", placement: .afterDac)
                ],
                dacNameOverride: "LAiV Harmony DAC 2",
                dacConnectionLabel: "I²S LVDS"
            ),
            forDeviceKey: dacAKey,
            deviceName: "Singxer G2 USB Audio"
        )
        SignalPathTopologyStore.shared.replace(
            SignalPathTopologyConfig(
                nodes: [
                    SignalPathCustomNode(role: .speakers, name: "Focal Utopia", connection: "4.4mm Pentaconn", placement: .afterAmp)
                ],
                dacNameOverride: "Chord Mojo 2",
                dacConnectionLabel: "USB 2.0"
            ),
            forDeviceKey: dacBKey,
            deviceName: "Chord Mojo 2"
        )

        XCTAssertEqual(SignalPathTopologyStore.shared.topology(forDeviceKey: dacAKey).dacNameOverride, "LAiV Harmony DAC 2")
        XCTAssertEqual(SignalPathTopologyStore.shared.topology(forDeviceKey: dacAKey).nodes.count, 2)
        XCTAssertEqual(SignalPathTopologyStore.shared.topology(forDeviceKey: dacBKey).dacNameOverride, "Chord Mojo 2")
        XCTAssertEqual(SignalPathTopologyStore.shared.topology(forDeviceKey: dacBKey).nodes.count, 1)

        // Open sheet -> both saved offline DACs appear in Output Device selector and can be switched independently
        settings.openSignalPathConfigClicked()
        if let devPop = settings.signalPathTargetDevicePopUp,
           let idxB = devPop.itemArray.firstIndex(where: { ($0.representedObject as? String) == dacBKey }),
           let idxA = devPop.itemArray.firstIndex(where: { ($0.representedObject as? String) == dacAKey }) {
            devPop.selectItem(at: idxB)
            settings.signalPathTargetDeviceChanged(devPop)
            XCTAssertEqual(settings.signalPathDacOverrideField?.stringValue, "Chord Mojo 2")

            devPop.selectItem(at: idxA)
            settings.signalPathTargetDeviceChanged(devPop)
            XCTAssertEqual(settings.signalPathDacOverrideField?.stringValue, "LAiV Harmony DAC 2")
        } else {
            XCTFail("Expected both saved DAC profiles to appear in Settings Signal Path Output Device selector")
        }
        settings.saveAndCloseSignalPathSheet()

        // Locked non-deletable Controlled Preamp / Amplifier stage when External Amplifier TCP Control is enabled
        let prevVolLock = PlaybackStateStore.shared.isVolumeLockedTo100
        let prevAmpEnabled = ExternalAmpTCPController.shared.isEnabled
        PlaybackStateStore.shared.isVolumeLockedTo100 = true
        ExternalAmpTCPController.shared.updateConfiguration(
            profile: ExternalAmpTCPController.shared.profile,
            host: ExternalAmpTCPController.shared.host,
            port: ExternalAmpTCPController.shared.port,
            maxVolumeCap: ExternalAmpTCPController.shared.maxVolumeCap,
            isEnabled: true
        )
        defer {
            PlaybackStateStore.shared.isVolumeLockedTo100 = prevVolLock
            ExternalAmpTCPController.shared.updateConfiguration(
                profile: ExternalAmpTCPController.shared.profile,
                host: ExternalAmpTCPController.shared.host,
                port: ExternalAmpTCPController.shared.port,
                maxVolumeCap: ExternalAmpTCPController.shared.maxVolumeCap,
                isEnabled: prevAmpEnabled
            )
        }

        let preampRigKey = "AppleUSBAudioEngine:Singxer:PreampRig:3003"
        SignalPathTopologyStore.shared.replace(
            SignalPathTopologyConfig(
                nodes: [
                    SignalPathCustomNode(id: "node-ddc", role: .ddc, name: "Singxer SU-6", connection: "USB → I²S", placement: .beforeDac),
                    SignalPathCustomNode(id: "node-pwr", role: .powerAmp, name: "Benchmark AHB2", connection: "XLR", placement: .afterDac)
                ],
                dacNameOverride: "LAiV Harmony DAC 2",
                dacConnectionLabel: "I²S LVDS"
            ),
            forDeviceKey: preampRigKey,
            deviceName: "Singxer Preamp Rig"
        )

        settings.openSignalPathConfigClicked()
        XCTAssertEqual(settings.signalPathAmpCard?.isHidden, false, "Controlled Preamp/Amp configuration card must be visible when TCP Amp control is active")
        if let devPop = settings.signalPathTargetDevicePopUp,
           let idxRig = devPop.itemArray.firstIndex(where: { ($0.representedObject as? String) == preampRigKey }) {
            devPop.selectItem(at: idxRig)
            settings.signalPathTargetDeviceChanged(devPop)
        }

        // Configure controlled amplifier as a Preamplifier ("Пред") with custom model & XLR input
        if let ampRolePop = settings.signalPathAmpRolePopUp,
           let preampIdx = ampRolePop.itemArray.firstIndex(where: { ($0.representedObject as? String) == SignalPathControlledAmpRole.preamp.rawValue }) {
            ampRolePop.selectItem(at: preampIdx)
            settings.signalPathAmpOverrideField?.stringValue = "Rotel RC-1590 MKII"
            settings.signalPathAmpConnField?.stringValue = "XLR Balanced"
            settings.signalPathAmpRoleChanged(ampRolePop)
        } else {
            XCTFail("Expected Controlled Amp role popup with .preamp option")
        }

        // Switch Benchmark AHB2 placement inline from .afterDac -> .afterAmp (downstream of the controlled Preamp!)
        let inlinePlacePop = NSPopUpButton()
        inlinePlacePop.identifier = NSUserInterfaceItemIdentifier("node-pwr")
        inlinePlacePop.addItem(withTitle: "After Preamp / Amp")
        inlinePlacePop.lastItem?.representedObject = SignalPathStagePlacement.afterAmp.rawValue
        inlinePlacePop.selectItem(at: 0)
        settings.signalPathNodePlacementChanged(inlinePlacePop)

        let configuredRig = SignalPathTopologyStore.shared.topology(forDeviceKey: preampRigKey)
        XCTAssertEqual(configuredRig.ampRole, .preamp)
        XCTAssertEqual(configuredRig.ampNameOverride, "Rotel RC-1590 MKII")
        XCTAssertEqual(configuredRig.ampConnectionLabel, "XLR Balanced")
        XCTAssertEqual(configuredRig.nodes.first(where: { $0.id == "node-pwr" })?.placement, .afterAmp)

        // Verify locked non-deletable Controlled Preamp row is rendered alongside the 2 custom rows (3 rows + 2 separators = 5 arrangedSubviews)
        XCTAssertEqual(settings.signalPathNodesListStack?.arrangedSubviews.count, 5)

        let rigSummary = SignalPathTopologyStore.shared.summaryText(
            forDeviceKey: preampRigKey,
            isEn: true,
            activeDacName: "Singxer USB",
            hasExternalAmp: true,
            ampName: "Rotel"
        )
        XCTAssertEqual(rigSummary, "Mac → Singxer SU-6 → LAiV Harmony DAC 2 → Rotel RC-1590 MKII → Benchmark AHB2")

        let exportedDict = configuredRig.toDictionary()
        XCTAssertEqual(exportedDict["amp_role"] as? String, "preamp")
        XCTAssertEqual(exportedDict["amp_name_override"] as? String, "Rotel RC-1590 MKII")
        XCTAssertEqual(exportedDict["amp_connection_label"] as? String, "XLR Balanced")

        settings.saveAndCloseSignalPathSheet()

        // Isolated store persistence & legacy V1 -> V2 migration check
        let isoKey = "AMRUnitTestSignalPathIso.\(UUID().uuidString)"
        defer {
            AppStorageProvider.shared.removeObject(forKey: isoKey)
            AppStorageProvider.shared.removeObject(forKey: "\(isoKey).PerDeviceV2")
        }
        let legacyV1 = SignalPathTopologyConfig(
            nodes: [SignalPathCustomNode(role: .ddc, name: "Legacy DDC")],
            dacNameOverride: "Legacy R2R"
        )
        if let legacyData = try? JSONEncoder().encode(legacyV1) {
            AppStorageProvider.shared.set(legacyData, forKey: isoKey)
        }
        let migratedStore = SignalPathTopologyStore(storageKey: isoKey)
        XCTAssertEqual(migratedStore.current.dacNameOverride, "Legacy R2R")
        migratedStore.replace(
            SignalPathTopologyConfig(dacNameOverride: "Persisted DAC Two"),
            forDeviceKey: dacBKey,
            deviceName: "DAC Two"
        )
        let reloadedStore = SignalPathTopologyStore(storageKey: isoKey)
        XCTAssertEqual(reloadedStore.topology(forDeviceKey: dacBKey).dacNameOverride, "Persisted DAC Two")
    }

    // MARK: - 5. SettingsWindow Transactional Snapshot Capture, Cancel Rollback & OK Commit

    @MainActor
    func testSettingsWindowStateSnapshotLifecycleAndModalButtons() {
        _ = NSApplication.shared
        let settings = SettingsWindow.shared
        let baseline = settings.capturePreferencesSnapshot()
        defer {
            settings.closeSignalPathSheet(commitDacFields: false)
            settings.restorePreferencesSnapshot(baseline)
            settings.window?.orderOut(nil)
        }

        // Visibility-gated refreshes when hidden
        settings.window?.orderOut(nil)
        settings.refreshState()
        XCTAssertTrue(settings.needsRefreshOnShow)
        SettingsWindow.refreshIfVisible()
        SettingsWindow.refreshAmpStatusIfVisible()
        SettingsWindow.refreshCloudSyncStatusIfVisible()

        // Show window -> captures sessionSnapshot
        settings.show(tab: .general)
        XCTAssertNotNil(settings.sessionSnapshot)
        SettingsWindow.refreshIfVisible()
        SettingsWindow.refreshAmpStatusIfVisible()
        SettingsWindow.refreshCloudSyncStatusIfVisible()
        settings.relayoutCurrentTabHeightIfVisible(animated: false)
        settings.helpButtonClicked()

        // Mutate state across subsystems, then press Cancel -> must rollback to sessionSnapshot
        let origBitPerfect = BitPerfectLogMonitor.shared.isEnabled
        let origGuard = CoreAudioDeviceManager.shared.isMutingGuardEnabled
        let origDeClip = MasteringRestorationService.shared.deClipMode
        let origDRC = LateNightDRCService.shared.mode
        let origTVMy = TVLibraryConfigurationStore.shared.current.showMyStation

        BitPerfectLogMonitor.shared.isEnabled = !origBitPerfect
        CoreAudioDeviceManager.shared.isMutingGuardEnabled = !origGuard
        CoreAudioDeviceManager.shared.mutingGuardDurationMs = 250
        MasteringRestorationService.shared.setDeClipMode(origDeClip == .off ? .gentle : .off)
        LateNightDRCService.shared.setMode(origDRC == .off ? .gentle : .off)
        TVLibraryConfigurationStore.shared.update { $0.showMyStation = !origTVMy }
        SignalPathTopologyStore.shared.update { $0.dacNameOverride = "Temporary Uncommitted DAC" }

        settings.cancelButtonClicked()
        XCTAssertNil(settings.sessionSnapshot)
        XCTAssertEqual(BitPerfectLogMonitor.shared.isEnabled, origBitPerfect)
        XCTAssertEqual(CoreAudioDeviceManager.shared.isMutingGuardEnabled, origGuard)
        XCTAssertEqual(MasteringRestorationService.shared.deClipMode, origDeClip)
        XCTAssertEqual(LateNightDRCService.shared.mode, origDRC)
        XCTAssertEqual(TVLibraryConfigurationStore.shared.current.showMyStation, origTVMy)

        // Show again, open signal path sheet, commit via OK
        settings.show(tab: .playback)
        settings.openSignalPathConfigClicked()
        settings.signalPathDacOverrideField?.stringValue = "Committed DAC"
        settings.commitPendingTextFields()
        settings.okButtonClicked()
        XCTAssertNil(settings.activeSignalPathSheetWindow)
        XCTAssertEqual(SignalPathTopologyStore.shared.current.dacNameOverride, "Committed DAC")
    }

    // MARK: - 6. SettingsWindow DSP Tab, Presets CRUD, Hi-Res Bridge States & Room Acoustic Inspector

    @MainActor
    func testSettingsWindowDSPTabPresetsModesAndRoomAcousticInspector() async {
        _ = NSApplication.shared
        let settings = SettingsWindow.shared
        let prevLang = AMRLocalization.overrideIsEnglishForTesting
        let baseline = settings.capturePreferencesSnapshot()
        let prevActiveDLNA = DLNADiscoveryManager.shared.activeRendererUID
        let prevDLNAEnabled = DLNADiscoveryManager.shared.isEnabled

        let bluOSMockID = "bluos:UNITTEST01"
        let upnpDSDMockID = "uuid:upnp-native-dsd-unittest"
        var createdPresetIDs: [String] = []
        var createdRoomProfileIDs: [String] = []

        defer {
            settings.interceptedAlertHandlerForTesting = nil
            settings.closeRoomProfileInspectorSheet()
            AMRHiResBridgeManager.shared.configureSimulatedBridgeForTesting(deviceID: nil, operation: .idle)
            DLNADiscoveryManager.shared.activeRendererUID = prevActiveDLNA
            DLNADiscoveryManager.shared.lock.withLock {
                DLNADiscoveryManager.shared.discoveredRenderers.removeValue(forKey: bluOSMockID)
                DLNADiscoveryManager.shared.discoveredRenderers.removeValue(forKey: upnpDSDMockID)
            }
            AppStorageProvider.shared.set(prevDLNAEnabled, forKey: DLNADiscoveryManager.defaultsKey)
            for pid in createdPresetIDs {
                _ = DSPPresetManager.shared.deleteCustomPreset(id: pid)
            }
            for rid in createdRoomProfileIDs {
                _ = RoomAcousticService.shared.deleteProfile(id: rid)
            }
            settings.restorePreferencesSnapshot(baseline)
            settings.window?.orderOut(nil)
            AMRLocalization.overrideIsEnglishForTesting = prevLang
        }

        AMRLocalization.overrideIsEnglishForTesting = true
        settings.show(tab: .dsp)

        // --- Part A: Room Acoustic Auto-PEQ Profiles, Chart Drawing & Inspector Sheet ---
        let bands = RoomAcousticService.isoThirdOctaveBandsHz
        let measured = bands.enumerated().map { idx, _ in sin(Double(idx) * 0.4) * 5.0 }
        let target = Array(repeating: 0.0, count: bands.count)
        let corrected = bands.enumerated().map { idx, _ in sin(Double(idx) * 0.4) * 1.1 }

        let profWithBands = RoomAcousticProfile(
            id: "unit-room-\(UUID().uuidString.lowercased())",
            name: "Main Listening Room",
            measuredOnDevice: "iPhone 16 Pro",
            updatedAt: Date().timeIntervalSince1970 + 50,
            bandsHz: bands,
            measuredResponseDB: measured,
            targetCurveDB: target,
            correctedResponseDB: corrected,
            maxPeakDeviationDB: 5.0,
            eqBands: [
                RoomEQBand(frequencyHz: 63.0, gainDB: -5.2, q: 4.0, filterType: "peaking"),
                RoomEQBand(frequencyHz: 450.0, gainDB: -2.4, q: 2.2, filterType: "peaking"),
                RoomEQBand(frequencyHz: 2400.0, gainDB: 2.1, q: 1.2, filterType: "peaking")
            ],
            preampGainDB: -2.5
        )
        let profFlat = RoomAcousticProfile(
            id: "unit-room-flat-\(UUID().uuidString.lowercased())",
            name: "Flat Studio",
            measuredOnDevice: "iPad Pro",
            updatedAt: Date().timeIntervalSince1970 + 40,
            bandsHz: bands,
            measuredResponseDB: target,
            targetCurveDB: target,
            correctedResponseDB: target,
            maxPeakDeviationDB: 0.8,
            eqBands: [],
            preampGainDB: 0.0
        )
        createdRoomProfileIDs = [profWithBands.id, profFlat.id]

        _ = RoomAcousticService.shared.mergeCloudProfiles(
            remoteProfiles: [profWithBands, profFlat],
            remoteDeletedTimestamps: [:],
            remoteCorrectionEnabled: true,
            remoteActiveProfileID: profWithBands.id,
            remoteStateUpdatedAt: Date().timeIntervalSince1970 + 60
        )
        settings.refreshDSPControlsState()

        // Offscreen draw RoomAcousticChartView (nil profile & populated profile, EN & RU)
        let chart = RoomAcousticChartView(frame: NSRect(x: 0, y: 0, width: 580, height: 190))
        renderViewOffscreen(chart, appearanceName: .darkAqua)
        chart.profile = profWithBands
        renderViewOffscreen(chart, appearanceName: .darkAqua)
        AMRLocalization.overrideIsEnglishForTesting = false
        renderViewOffscreen(chart, appearanceName: .darkAqua)
        AMRLocalization.overrideIsEnglishForTesting = true

        // Open Room Profile Inspector sheet for profWithBands & toggle Auto-PEQ from sheet
        settings.showRoomProfileInspectorClicked()
        XCTAssertNotNil(settings.activeRoomInspectorSheetWindow)
        settings.toggleRoomEQFromInspectorSheetClicked()
        XCTAssertNil(settings.activeRoomInspectorSheetWindow)
        XCTAssertFalse(RoomAcousticService.shared.isCorrectionEnabled)

        // Select profFlat via popup, inspect flat bands message, and close sheet
        if let flatItem = settings.dspRoomProfilePopUp.itemArray.first(where: { ($0.representedObject as? String) == profFlat.id }) {
            settings.dspRoomProfilePopUp.select(flatItem)
            settings.roomProfileSelectionChanged(settings.dspRoomProfilePopUp)
        }
        XCTAssertEqual(RoomAcousticService.shared.activeProfile?.id, profFlat.id)
        settings.showRoomProfileInspectorClicked()
        XCTAssertNotNil(settings.activeRoomInspectorSheetWindow)
        settings.closeRoomProfileInspectorSheet()
        XCTAssertNil(settings.activeRoomInspectorSheetWindow)

        // Toggle Room EQ switch back on
        settings.dspRoomCorrectionSwitch.state = .on
        settings.roomCorrectionSwitchToggled(settings.dspRoomCorrectionSwitch)
        XCTAssertTrue(RoomAcousticService.shared.isCorrectionEnabled)

        // Rename & delete profFlat via intercepted alert handler
        settings.interceptedAlertHandlerForTesting = { alert in
            if let tf = alert.accessoryView as? NSTextField {
                tf.stringValue = "Renamed Nearfield Room"
            }
            return .alertFirstButtonReturn
        }
        settings.renameSelectedRoomProfileClicked()
        XCTAssertEqual(RoomAcousticService.shared.activeProfile?.name, "Renamed Nearfield Room")

        settings.deleteSelectedRoomProfileClicked()
        XCTAssertNil(RoomAcousticService.shared.allProfiles().first(where: { $0.id == profFlat.id }))

        // --- Part B: Blocked BluOS DLNA vs Unlocked UPnP Native DSD & Custom Preset CRUD ---
        AppStorageProvider.shared.set(true, forKey: DLNADiscoveryManager.defaultsKey)
        let bluOSRenderer = DiscoveredDLNARenderer(
            id: bluOSMockID,
            friendlyName: "Living Room NODE",
            manufacturer: "Bluesound",
            modelName: "NODE",
            locationURL: URL(string: "http://192.168.1.60:11000/SyncStatus")!,
            isBluOS: true
        )
        let upnpDSDRenderer = DiscoveredDLNARenderer(
            id: upnpDSDMockID,
            friendlyName: "Holo Red NAA UPnP",
            manufacturer: "Holo Audio",
            modelName: "Red",
            locationURL: URL(string: "http://192.168.1.61:49152/description.xml")!,
            isBluOS: false,
            supportsNativeDSD: true,
            preferredDSDContainer: .dff,
            supportsHiResNOS: true
        )
        DLNADiscoveryManager.shared.lock.withLock {
            DLNADiscoveryManager.shared.discoveredRenderers[bluOSMockID] = bluOSRenderer
            DLNADiscoveryManager.shared.discoveredRenderers[upnpDSDMockID] = upnpDSDRenderer
        }

        // 1. Blocked PCM BluOS renderer active
        DLNADiscoveryManager.shared.activeRendererUID = "dlna:\(bluOSMockID)"
        settings.performRefreshState()
        XCTAssertFalse(settings.dspPresetPopUp.isEnabled)
        settings.dspSettingsControlChanged(nil)
        settings.dspPresetSelectionChanged(settings.dspPresetPopUp)

        // 2. Unlocked UPnP Native DSD renderer active (unlocks DSD64..512 & HQ NOS without HAL Hog Mode)
        AMRHiResBridgeManager.shared.configureSimulatedBridgeForTesting(
            deviceID: 999,
            rates: [44_100, 192_000, 384_000],
            engagedSampleRateHz: nil,
            operation: .idle
        )
        DLNADiscoveryManager.shared.activeRendererUID = "dlna:\(upnpDSDMockID)"
        settings.performRefreshState()
        XCTAssertTrue(settings.dspPresetPopUp.isEnabled)

        // Switch to HQ NOS PCM & mutate NOS controls
        if let nosItem = settings.dspModePopUp.itemArray.first(where: { ($0.representedObject as? String) == DSPEngineMode.hqNOSPCM.rawValue }) {
            settings.dspModePopUp.select(nosItem)
        }
        settings.dspNosMaxRatePopUp.selectItem(withTag: 384_000)
        if let ditherItem = settings.dspNosDitherPopUp.itemArray.first(where: { ($0.representedObject as? String) == NOSPCMDitherMode.lns15R2R20.rawValue }) {
            settings.dspNosDitherPopUp.select(ditherItem)
        }
        if let osItem = settings.dspOversamplerPopUp.itemArray.first(where: { ($0.representedObject as? String) == "metal:min" }) {
            settings.dspOversamplerPopUp.select(osItem)
        }
        if let hrItem = settings.dspHeadroomPopUp.itemArray.first(where: { (($0.representedObject as? Double) ?? 0) == -4.5 }) {
            settings.dspHeadroomPopUp.select(hrItem)
        }
        settings.dspZohSwitch.state = .off
        settings.dspIspSwitch.state = .on
        settings.dspSettingsControlChanged(settings.dspModePopUp)
        for _ in 0..<80 {
            if AudioEngineController.shared.currentConfigurationSnapshot().mode == .hqNOSPCM { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(AudioEngineController.shared.currentConfigurationSnapshot().mode, .hqNOSPCM)

        // Switch to SDM DoP & mutate DSD controls
        if let dsdItem = settings.dspModePopUp.itemArray.first(where: { ($0.representedObject as? String) == DSPEngineMode.sdmDoP.rawValue }) {
            settings.dspModePopUp.select(dsdItem)
        }
        settings.dspRatePopUp.selectItem(withTag: 128)
        settings.dspProfilePopUp.selectItem(withTag: SDM7Profile.transient.rawValue)
        settings.dspTrellisPopUp.selectItem(withTag: TrellisOrder.m4.rawValue)
        if let clkItem = settings.dspClockPolicyPopUp.itemArray.first(where: { ($0.representedObject as? String) == ClockGridPolicy.forceDualGridDoP.rawValue }) {
            settings.dspClockPolicyPopUp.select(clkItem)
        }
        if let osItem = settings.dspOversamplerPopUp.itemArray.first(where: { ($0.representedObject as? String) == "amx:lin" }) {
            settings.dspOversamplerPopUp.select(osItem)
        }
        settings.dspIsiSwitch.state = .on
        settings.dspHogSwitch.state = .on
        settings.dspSettingsControlChanged(settings.dspRatePopUp)
        for _ in 0..<80 {
            let snap = AudioEngineController.shared.currentConfigurationSnapshot()
            if snap.mode == .sdmDoP && snap.dsdRate == .dsd128 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(AudioEngineController.shared.currentConfigurationSnapshot().mode, .sdmDoP)
        XCTAssertEqual(AudioEngineController.shared.currentConfigurationSnapshot().dsdRate, .dsd128)

        // Mastering De-Clipper, De-Esser & Late-Night DRC popups
        if let dcItem = settings.dspDeClipPopUp.itemArray.first(where: { ($0.representedObject as? String) == MasteringDeClipMode.auto.rawValue }) {
            settings.dspDeClipPopUp.select(dcItem)
            settings.dspDeClipModeChanged(settings.dspDeClipPopUp)
        }
        XCTAssertEqual(MasteringRestorationService.shared.deClipMode, .auto)

        if let deItem = settings.dspDeEsserPopUp.itemArray.first(where: { ($0.representedObject as? String) == MasteringDeEsserMode.gentle.rawValue }) {
            settings.dspDeEsserPopUp.select(deItem)
            settings.dspDeEsserModeChanged(settings.dspDeEsserPopUp)
        }
        XCTAssertEqual(MasteringRestorationService.shared.deEsserMode, .gentle)

        if let lnItem = settings.dspLateNightPopUp.itemArray.first(where: { ($0.representedObject as? String) == LateNightDRCMode.concert.rawValue }) {
            settings.dspLateNightPopUp.select(lnItem)
            settings.dspLateNightModeChanged(settings.dspLateNightPopUp)
        }
        XCTAssertEqual(LateNightDRCService.shared.mode, .concert)

        // Custom DSP Preset Save -> Unsaved edit -> Update -> Rename -> Select -> Delete
        let presetsBefore = Set(DSPPresetManager.shared.customPresets().map(\.id))
        settings.interceptedAlertHandlerForTesting = { alert in
            if let tf = alert.accessoryView as? NSTextField {
                tf.stringValue = "Unit Test DSD128 Hybrid"
            }
            return .alertFirstButtonReturn
        }
        settings.saveNewDSPPresetClicked()
        let savedCustom = DSPPresetManager.shared.customPresets().first(where: { !presetsBefore.contains($0.id) })
        XCTAssertNotNil(savedCustom)
        if let id = savedCustom?.id {
            createdPresetIDs.append(id)
        }
        XCTAssertEqual(savedCustom?.name, "Unit Test DSD128 Hybrid")

        // Change headroom so config becomes unsaved, then click Update
        if let hrItem = settings.dspHeadroomPopUp.itemArray.first(where: { (($0.representedObject as? Double) ?? 0) == -2.5 }) {
            settings.dspHeadroomPopUp.select(hrItem)
            settings.dspSettingsControlChanged(settings.dspHeadroomPopUp)
            for _ in 0..<30 {
                if AudioEngineController.shared.currentConfigurationSnapshot().headroomDB == -2.5 {
                    break
                }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        settings.updateSelectedDSPPresetClicked()
        XCTAssertEqual(DSPPresetManager.shared.preset(withID: savedCustom?.id ?? "")?.configuration.headroomDB, -2.5)

        // Rename custom preset
        settings.interceptedAlertHandlerForTesting = { alert in
            if let tf = alert.accessoryView as? NSTextField {
                tf.stringValue = "Unit Test DSD128 Renamed"
            }
            return .alertFirstButtonReturn
        }
        settings.renameSelectedDSPPresetClicked()
        XCTAssertEqual(DSPPresetManager.shared.preset(withID: savedCustom?.id ?? "")?.name, "Unit Test DSD128 Renamed")

        // Select built-in passthrough preset via popup
        if let bpItem = settings.dspPresetPopUp.itemArray.first(where: { ($0.representedObject as? String) == "builtin_passthrough" }) {
            settings.dspPresetPopUp.select(bpItem)
            settings.dspPresetSelectionChanged(settings.dspPresetPopUp)
            for _ in 0..<30 {
                if AudioEngineController.shared.currentConfigurationSnapshot().mode == .bitPerfectPassthrough {
                    break
                }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        XCTAssertEqual(AudioEngineController.shared.currentConfigurationSnapshot().mode, .bitPerfectPassthrough)

        // Re-select custom preset and delete it
        if let savedID = savedCustom?.id,
           let customItem = settings.dspPresetPopUp.itemArray.first(where: { ($0.representedObject as? String) == savedID }) {
            settings.dspPresetPopUp.select(customItem)
            settings.dspPresetSelectionChanged(settings.dspPresetPopUp)
            for _ in 0..<30 {
                if AudioEngineController.shared.currentConfigurationSnapshot().mode == .sdmDoP
                    && (settings.dspPresetPopUp.selectedItem?.representedObject as? String) == savedID {
                    break
                }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        settings.interceptedAlertHandlerForTesting = { _ in .alertFirstButtonReturn }
        settings.deleteSelectedDSPPresetClicked()
        if let savedID = savedCustom?.id {
            XCTAssertNil(DSPPresetManager.shared.preset(withID: savedID))
        }

        // Reset back to passthrough & test Hi-Res Bridge UI states + safe alert cancellation
        await AudioEngineController.shared.updateConfiguration(EngineConfiguration(mode: .bitPerfectPassthrough))
        DLNADiscoveryManager.shared.activeRendererUID = nil

        AMRHiResBridgeManager.shared.configureSimulatedBridgeForTesting(deviceID: nil, operation: .installing)
        settings.refreshHiResBridgeControlsState()
        settings.installHiResBridgeDriverClicked() // hits idle guard safely

        AMRHiResBridgeManager.shared.configureSimulatedBridgeForTesting(deviceID: nil, operation: .uninstalling)
        settings.refreshHiResBridgeControlsState()

        AMRHiResBridgeManager.shared.configureSimulatedBridgeForTesting(
            deviceID: 999,
            rates: [44_100, 192_000],
            engagedSampleRateHz: 192_000,
            operation: .idle
        )
        settings.refreshHiResBridgeControlsState()

        AMRHiResBridgeManager.shared.configureSimulatedBridgeForTesting(deviceID: nil, operation: .idle)
        settings.refreshHiResBridgeControlsState()

        var alertCount = 0
        settings.interceptedAlertHandlerForTesting = { _ in
            alertCount += 1
            return .alertSecondButtonReturn // Cancel so no admin AppleScript is launched
        }
        settings.promptToInstallHiResBridgeForDSPIfNeeded(selectedMode: .sdmDoP)
        settings.removeHiResBridgeDriverClicked()
        XCTAssertGreaterThanOrEqual(alertCount, 2)
    }

    // MARK: - 7. SettingsWindow Device Permissions Sheet & General Tab Actions

    @MainActor
    func testSettingsWindowDevicePermissionsSheetAndGeneralActions() {
        _ = NSApplication.shared
        let settings = SettingsWindow.shared
        let manager = ClientDeviceManager.shared
        let baseline = settings.capturePreferencesSnapshot()

        let pendingConn = UUID()
        let authConn = UUID()
        let tvConn = UUID()
        let pendingId = "unit-pending-\(UUID().uuidString.lowercased())"
        let authId = "unit-auth-\(UUID().uuidString.lowercased())"
        let tvId = "unit-tv-\(UUID().uuidString.lowercased())"

        defer {
            settings.closeClientDeviceSettingsSheet()
            QRCodeWindow.shared.window?.orderOut(nil)
            manager.unregisterConnection(connectionId: pendingConn)
            manager.unregisterConnection(connectionId: authConn)
            manager.unregisterConnection(connectionId: tvConn)
            manager.removeDevice(deviceId: pendingId)
            manager.removeDevice(deviceId: authId)
            manager.removeDevice(deviceId: tvId)
            settings.restorePreferencesSnapshot(baseline)
            settings.window?.orderOut(nil)
        }

        // Register pending mobile, authorized tablet, and authorized TV devices
        _ = manager.registerConnection(
            connectionId: pendingConn,
            deviceId: pendingId,
            deviceName: "Guest iPhone",
            deviceType: "mobile",
            preferredLockScreen: true,
            remoteIP: "192.168.1.91"
        )
        let invite1 = manager.createInviteToken()
        _ = manager.registerConnection(
            connectionId: authConn,
            deviceId: authId,
            deviceName: "Owner iPad",
            deviceType: "tablet",
            preferredLockScreen: true,
            remoteIP: "192.168.1.92",
            inviteToken: invite1
        )
        let invite2 = manager.createInviteToken()
        _ = manager.registerConnection(
            connectionId: tvConn,
            deviceId: tvId,
            deviceName: "Living Room TV",
            deviceType: "tv",
            preferredLockScreen: false,
            remoteIP: "192.168.1.93",
            inviteToken: invite2
        )

        settings.show(tab: .general)

        // Authorize pending device
        let authBtn = NSButton()
        authBtn.identifier = NSUserInterfaceItemIdentifier(pendingId)
        settings.authorizeClientDeviceClicked(authBtn)
        XCTAssertEqual(manager.getDevice(deviceId: pendingId)?.isAuthorized, true)

        // Open per-device permissions sheet on authId
        let optsBtn = NSButton()
        optsBtn.identifier = NSUserInterfaceItemIdentifier(authId)
        settings.openClientDeviceSettingsClicked(optsBtn)
        XCTAssertNotNil(settings.activeDeviceSheetWindow)
        XCTAssertEqual(settings.activeEditingDeviceId, authId)

        // Toggle all 6 per-device switches off
        settings.activeDeviceAllowDACSwitch?.state = .off
        settings.clientAllowDACSwitchToggled(settings.activeDeviceAllowDACSwitch!)
        settings.activeDeviceAllowDSPSwitch?.state = .off
        settings.clientAllowDSPSwitchToggled(settings.activeDeviceAllowDSPSwitch!)
        settings.activeDeviceAllowRoomSwitch?.state = .off
        settings.clientAllowRoomSwitchToggled(settings.activeDeviceAllowRoomSwitch!)
        settings.activeDeviceAllowLateNightSwitch?.state = .off
        settings.clientAllowLateNightSwitchToggled(settings.activeDeviceAllowLateNightSwitch!)
        settings.activeDeviceAllowLibrarySwitch?.state = .off
        settings.clientAllowLibrarySwitchToggled(settings.activeDeviceAllowLibrarySwitch!)
        settings.activeDeviceLockSwitch?.state = .off
        settings.clientLockScreenSwitchToggled(settings.activeDeviceLockSwitch!)

        // Rename & close sheet
        settings.activeDeviceNameField?.stringValue = "Mastering Studio iPad"
        settings.saveAndCloseDeviceSettingsSheet()
        XCTAssertNil(settings.activeDeviceSheetWindow)

        let updatedDev = manager.getDevice(deviceId: authId)
        XCTAssertEqual(updatedDev?.deviceName, "Mastering Studio iPad")
        XCTAssertEqual(updatedDev?.allowDACSelection, false)
        XCTAssertEqual(updatedDev?.allowDSPPresetSelection, false)
        XCTAssertEqual(updatedDev?.allowRoomMeasurement, false)
        XCTAssertEqual(updatedDev?.allowLateNightMode, false)
        XCTAssertEqual(updatedDev?.allowLibraryModification, false)
        XCTAssertEqual(updatedDev?.lockScreenControls, false)

        // Re-open sheet & revoke access
        settings.openClientDeviceSettingsClicked(optsBtn)
        let revokeBtn = NSButton()
        revokeBtn.identifier = NSUserInterfaceItemIdentifier(authId)
        settings.revokeClientDeviceClicked(revokeBtn)
        XCTAssertNil(settings.activeDeviceSheetWindow)
        XCTAssertEqual(manager.getDevice(deviceId: authId)?.isAuthorized, false)

        // Re-authorize, re-open sheet, and remove device while sheet is open
        settings.authorizeClientDeviceClicked(optsBtn)
        settings.openClientDeviceSettingsClicked(optsBtn)
        settings.removeClientDeviceClicked(optsBtn)
        XCTAssertNil(settings.activeDeviceSheetWindow)
        XCTAssertNil(manager.getDevice(deviceId: authId))

        // General tab buttons: verifyPermissionsClicked, aiCuratorToggled, showQRClicked
        settings.verifyPermissionsClicked()
        settings.aiCuratorSwitch.state = .off
        settings.aiCuratorToggled(settings.aiCuratorSwitch)
        XCTAssertFalse(NativeMusicCuratorService.shared.isEnabled)
        settings.showQRClicked()
        XCTAssertEqual(QRCodeWindow.shared.window?.isVisible, true)
    }

    // MARK: - 8. SettingsWindow TV Mode & Virtualized NSTableView Picker Sheet

    @MainActor
    func testSettingsWindowTVModeAndVirtualizedTVPickerSheet() async {
        _ = NSApplication.shared
        let settings = SettingsWindow.shared
        let baseline = settings.capturePreferencesSnapshot()

        LibraryService.shared.lock.withLock {
            LibraryService.shared.playlistsCache = (
                Date(),
                [
                    PlaylistInfo(name: "Audiophile Jazz", trackCount: 24),
                    PlaylistInfo(name: "Ambient Focus", trackCount: 12)
                ]
            )
            LibraryService.shared.rawLibrarySongsCache = (
                Date(),
                [
                    TrackInfo(id: "501", name: "Time", artist: "Pink Floyd", album: "The Dark Side of the Moon", duration: 413, isLocal: true),
                    TrackInfo(id: "502", name: "Take Five", artist: "The Dave Brubeck Quartet", album: "Time Out", duration: 324, isLocal: true)
                ]
            )
        }

        defer {
            settings.closeTVPickerSheet()
            LibraryService.shared.invalidatePlaylistsCache()
            LibraryService.shared.invalidateLibrarySongsCache()
            settings.restorePreferencesSnapshot(baseline)
            settings.window?.orderOut(nil)
        }

        TVLibraryConfigurationStore.shared.update { cfg in
            cfg.selectedPlaylistNames = ["Saved Legacy Playlist"]
            cfg.selectedAlbums = [TVLibraryAlbumSelection(key: "", id: "999", name: "Kind of Blue", artist: "Miles Davis")]
        }

        settings.show(tab: .tv)

        // Core station/mix checkboxes
        settings.tvMyStationCheckbox.state = .off
        settings.tvDiscoveryStationCheckbox.state = .on
        settings.tvFavoritesMixCheckbox.state = .off
        settings.tvHeavyRotationCheckbox.state = .on
        settings.tvCoreTileCheckboxChanged(settings.tvMyStationCheckbox)
        XCTAssertFalse(TVLibraryConfigurationStore.shared.current.showMyStation)
        XCTAssertFalse(TVLibraryConfigurationStore.shared.current.showFavoritesMix)

        // Playlists mode popup ("none" -> "all" -> "selected" opening picker)
        settings.tvPlaylistsModePopUp.selectItem(withTag: 2)
        settings.tvPlaylistsModeChanged(settings.tvPlaylistsModePopUp)
        XCTAssertEqual(TVLibraryConfigurationStore.shared.current.playlistsMode, "none")

        settings.tvPlaylistsModePopUp.selectItem(withTag: 0)
        settings.tvPlaylistsModeChanged(settings.tvPlaylistsModePopUp)
        XCTAssertEqual(TVLibraryConfigurationStore.shared.current.playlistsMode, "all")

        settings.tvPlaylistsModePopUp.selectItem(withTag: 1)
        settings.tvPlaylistsModeChanged(settings.tvPlaylistsModePopUp)
        XCTAssertNotNil(settings.activeTVPickerSheetWindow)

        // Wait briefly for cached async playlist load
        for _ in 0..<10 where settings.tvPickerIsLoading {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(settings.tvPickerIsLoading)
        XCTAssertGreaterThanOrEqual(settings.tvPickerPlaylistEntries.count, 3)

        // NSTableView dataSource & delegate methods
        XCTAssertEqual(settings.numberOfRows(in: NSTableView()), 0)
        guard let tableView = settings.tvPickerTableView else {
            XCTFail("Expected tvPickerTableView")
            return
        }
        let col = tableView.tableColumns.first
        let rowCount = settings.numberOfRows(in: tableView)
        XCTAssertEqual(rowCount, settings.tvPickerPlaylistEntries.count)
        XCTAssertNil(settings.tableView(tableView, viewFor: col, row: -1))
        for r in 0..<rowCount {
            XCTAssertNotNil(settings.tableView(tableView, viewFor: col, row: r))
        }

        // Search filtering (match & no-match)
        settings.tvPickerSearchField?.stringValue = "Jazz"
        if let sf = settings.tvPickerSearchField {
            settings.tvPickerSearchChanged(sf)
        }
        settings.rebuildTVPickerCheckboxList()
        XCTAssertEqual(settings.numberOfRows(in: tableView), 1)
        settings.tvPickerSelectAllClicked()
        settings.tvPickerDeselectAllClicked() // filtered deselect branch

        settings.tvPickerSearchField?.stringValue = "__NO_PLAYLIST_MATCH__"
        settings.rebuildTVPickerCheckboxList()
        XCTAssertEqual(settings.numberOfRows(in: tableView), 0)
        XCTAssertEqual(settings.tvPickerEmptyOverlayLabel?.isHidden, false)

        settings.tvPickerSearchField?.stringValue = ""
        settings.rebuildTVPickerCheckboxList()
        settings.tvPickerSelectAllClicked()
        XCTAssertEqual(settings.tvPickerSelectedKeys.count, settings.tvPickerPlaylistEntries.count)
        settings.tvPickerDeselectAllClicked()
        XCTAssertTrue(settings.tvPickerSelectedKeys.isEmpty)

        // Toggle row 0 checkbox on and confirm
        let rowCheck = NSButton()
        rowCheck.tag = 0
        rowCheck.state = .on
        settings.tvPickerItemCheckboxToggled(rowCheck)
        settings.confirmTVPickerSheetClicked()
        XCTAssertNil(settings.activeTVPickerSheetWindow)
        XCTAssertEqual(TVLibraryConfigurationStore.shared.current.playlistsMode, "selected")
        XCTAssertEqual(TVLibraryConfigurationStore.shared.current.selectedPlaylistNames.count, 1)

        // Albums mode popup & picker sheet
        settings.tvAlbumsModePopUp.selectItem(withTag: 2)
        settings.tvAlbumsModeChanged(settings.tvAlbumsModePopUp)
        XCTAssertEqual(TVLibraryConfigurationStore.shared.current.albumsMode, "none")

        settings.tvAlbumsModePopUp.selectItem(withTag: 0)
        settings.tvAlbumsModeChanged(settings.tvAlbumsModePopUp)
        XCTAssertEqual(TVLibraryConfigurationStore.shared.current.albumsMode, "recent")

        settings.chooseTVAlbumsClicked()
        XCTAssertNotNil(settings.activeTVPickerSheetWindow)
        for _ in 0..<15 where settings.tvPickerIsLoading {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        if settings.tvPickerIsLoading {
            settings.tvPickerLoadGeneration &+= 1
            settings.tvPickerIsLoading = false
        }
        // Append edge-case album entries (empty artist & empty name) to cover all cell formatting branches
        settings.tvPickerAlbumEntries.append(SettingsWindow.TVAlbumPickerEntry(key: "solo-alb", id: "1", name: "Solo Album", artist: ""))
        settings.tvPickerAlbumEntries.append(SettingsWindow.TVAlbumPickerEntry(key: "artist-only", id: "2", name: "", artist: "Artist Only"))
        settings.rebuildTVPickerCheckboxList()

        if let albTable = settings.tvPickerTableView {
            let albCol = albTable.tableColumns.first
            for r in 0..<settings.numberOfRows(in: albTable) {
                XCTAssertNotNil(settings.tableView(albTable, viewFor: albCol, row: r))
            }
        }
        settings.tvPickerSearchField?.stringValue = "Floyd"
        settings.tvPickerSelectAllClicked()
        settings.tvPickerDeselectAllClicked()
        settings.tvPickerSearchField?.stringValue = ""
        settings.rebuildTVPickerCheckboxList()

        let albCheck = NSButton()
        albCheck.tag = 0
        albCheck.state = .on
        settings.tvPickerItemCheckboxToggled(albCheck)
        settings.confirmTVPickerSheetClicked()
        XCTAssertNil(settings.activeTVPickerSheetWindow)
        XCTAssertEqual(TVLibraryConfigurationStore.shared.current.albumsMode, "selected")

        // Open once more and cancel
        settings.tvAlbumsModePopUp.selectItem(withTag: 1)
        settings.tvAlbumsModeChanged(settings.tvAlbumsModePopUp)
        settings.cancelTVPickerSheetClicked()
        XCTAssertNil(settings.activeTVPickerSheetWindow)
    }

    // MARK: - 9. SettingsWindow Amplifier, WLED & Advanced Tabs

    @MainActor
    func testSettingsWindowAmplifierWLEDAndAdvancedTabControls() throws {
        _ = NSApplication.shared
        let settings = SettingsWindow.shared
        let baseline = settings.capturePreferencesSnapshot()
        let prevPasteboard = NSPasteboard.general.string(forType: .string)

        let fm = FileManager.default
        let tempCloudDir = fm.temporaryDirectory.appendingPathComponent("AMRCloudTabTest_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempCloudDir, withIntermediateDirectories: true)

        // Back up shared diagnostic log if present so clearLogFileClicked() is 100% non-destructive
        let sharedLogURL = DiagnosticLogger.shared.logFileURL
        let backupSharedLogData = try? Data(contentsOf: sharedLogURL)

        defer {
            ExternalAmpTCPController.shared.updateConfiguration(
                profile: baseline.extAmpProfile,
                host: baseline.extAmpHost,
                port: baseline.extAmpPort,
                maxVolumeCap: baseline.extAmpMaxCap,
                isEnabled: baseline.extAmpEnabled
            )
            UPnPMediaRendererServer.shared.isEnabled = baseline.localDMREnabled
            settings.restorePreferencesSnapshot(baseline)
            if let backupSharedLogData {
                try? fm.createDirectory(at: DiagnosticLogger.shared.logDirectoryURL, withIntermediateDirectories: true)
                try? backupSharedLogData.write(to: sharedLogURL)
            }
            if let prevPasteboard {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(prevPasteboard, forType: .string)
            }
            try? fm.removeItem(at: tempCloudDir)
            settings.window?.orderOut(nil)
        }

        // --- Amplifier Tab ---
        settings.show(tab: .amplifier)

        // Guard paths when Volume Lock 100% is disabled
        PlaybackStateStore.shared.isVolumeLockedTo100 = false
        settings.enableExtAmpSwitch.state = .on
        settings.extAmpEnabledToggled(settings.enableExtAmpSwitch)
        XCTAssertEqual(settings.enableExtAmpSwitch.state, .off)
        settings.extAmpSoundCheckToggled(settings.extAmpSoundCheckSwitch)
        settings.extAmpLowVolSmartNormToggled(settings.extAmpLowVolSmartNormSwitch)
        settings.extAmpCompressionCompToggled(settings.extAmpCompressionCompSwitch)
        settings.extAmpAutoWakeToggled(settings.extAmpAutoWakeSwitch)
        settings.refreshAmpStatusLabel()

        // Enable Volume Lock 100% & exercise Amplifier controls
        PlaybackStateStore.shared.isVolumeLockedTo100 = true
        settings.extAmpIPField.stringValue = ""
        settings.enableExtAmpSwitch.state = .on
        settings.extAmpEnabledToggled(settings.enableExtAmpSwitch)
        XCTAssertTrue(ExternalAmpTCPController.shared.isEnabled)

        // Empty IP test connection hits immediate orange warning without network timeout
        settings.testExtAmpConnectionClicked()
        XCTAssertTrue(settings.extAmpStatusLabel.stringValue.contains("🟠"))

        if settings.extAmpProfilePopUp.numberOfItems > 1 {
            settings.extAmpProfilePopUp.selectItem(at: 1)
            settings.extAmpProfileChanged(settings.extAmpProfilePopUp)
        }
        settings.extAmpMaxCapStepper.integerValue = 75
        settings.extAmpMaxCapStepperChanged(settings.extAmpMaxCapStepper)
        XCTAssertEqual(ExternalAmpTCPController.shared.maxVolumeCap, 75)

        settings.extAmpSoundCheckSwitch.state = .on
        settings.extAmpSoundCheckToggled(settings.extAmpSoundCheckSwitch)
        XCTAssertTrue(ExternalAmpTCPController.shared.isSoundCheckEnabled)

        settings.extAmpLowVolSmartNormSwitch.state = .on
        settings.extAmpLowVolSmartNormToggled(settings.extAmpLowVolSmartNormSwitch)
        XCTAssertTrue(ExternalAmpTCPController.shared.isLowVolumeSmartNormEnabled)

        settings.extAmpCompressionCompSwitch.state = .on
        settings.extAmpCompressionCompToggled(settings.extAmpCompressionCompSwitch)
        XCTAssertTrue(ExternalAmpTCPController.shared.isCompressionCompensationEnabled)

        settings.extAmpAutoWakeSwitch.state = .on
        settings.extAmpAutoWakeToggled(settings.extAmpAutoWakeSwitch)
        XCTAssertTrue(ExternalAmpTCPController.shared.isAutoWakeOnPlayEnabled)

        settings.extAmpWarmupDelayPopUp.selectItem(withTag: 10)
        settings.extAmpWarmupDelayChanged(settings.extAmpWarmupDelayPopUp)
        XCTAssertEqual(ExternalAmpTCPController.shared.powerOnDelaySeconds, 10)

        settings.extAmpIdleStandbyPopUp.selectItem(withTag: 600)
        settings.extAmpIdleStandbyChanged(settings.extAmpIdleStandbyPopUp)
        XCTAssertEqual(ExternalAmpTCPController.shared.idleStandbySeconds, 600)

        settings.saveExtAmpSettingsClicked()
        settings.extAmpPowerOnClicked()
        settings.extAmpStandbyClicked()
        settings.extAmpReconnectClicked()
        settings.refreshAmpStatusLabel()

        // Turn off external amp immediately so no background socket attempts run
        settings.enableExtAmpSwitch.state = .off
        settings.extAmpEnabledToggled(settings.enableExtAmpSwitch)

        // --- WLED Tab ---
        settings.selectTabForTesting(.wled)
        settings.wledIPField.stringValue = ""
        settings.enableWLEDSwitch.state = .on
        settings.wledEnabledToggled(settings.enableWLEDSwitch)

        settings.wledIPField.stringValue = "192.168.1.140"
        settings.wledLedCountField.stringValue = "144"
        settings.saveWLEDIPClicked()
        XCTAssertEqual(WLEDDDPController.shared.ipAddress, "192.168.1.140")
        XCTAssertEqual(WLEDDDPController.shared.ledCount, 144)

        if let offMode = settings.wledModePopUp.itemArray.first(where: { ($0.representedObject as? String) == "off" }) {
            settings.wledModePopUp.select(offMode)
            settings.wledModeSelectionChanged(settings.wledModePopUp)
        }
        if let vuMode = settings.wledModePopUp.itemArray.first(where: { ($0.representedObject as? String) == "vu_center" }) {
            settings.wledModePopUp.select(vuMode)
            settings.wledModeSelectionChanged(settings.wledModePopUp)
        }
        settings.wledIdleTimeoutPopUp.selectItem(withTag: 60)
        settings.wledIdleTimeoutChanged(settings.wledIdleTimeoutPopUp)
        XCTAssertEqual(WLEDDDPController.shared.idleAutoOffSeconds, 60)

        // Custom non-preset WLED idle timeout branch in performRefreshState()
        _ = WLEDDDPController.shared.updateSettings(idleAutoOffSeconds: 45)
        settings.performRefreshState()
        XCTAssertEqual(settings.wledIdleTimeoutPopUp.selectedTag(), 45)

        settings.enableWLEDSwitch.state = .off
        settings.wledEnabledToggled(settings.enableWLEDSwitch)

        // --- Advanced Tab ---
        settings.openCloudSyncTabClicked()
        XCTAssertEqual(settings.currentTab, .advanced)

        CloudSettingsSyncService.shared.customFolderPath = tempCloudDir.path
        settings.refreshCloudSyncStatusLabel()
        settings.enableCloudSyncSwitch.state = .on
        settings.cloudSyncSwitchToggled(settings.enableCloudSyncSwitch)
        settings.syncCloudNowClicked()
        settings.revealCloudSyncFolderClicked()
        settings.chooseCloudSyncFolderClicked() // guarded under XCTest
        settings.exportCloudSnapshotClicked()   // guarded under XCTest
        settings.importCloudSnapshotClicked()   // guarded under XCTest
        settings.enableCloudSyncSwitch.state = .off
        settings.cloudSyncSwitchToggled(settings.enableCloudSyncSwitch)
        settings.resetCloudSyncToICloudClicked()
        XCTAssertNil(CloudSettingsSyncService.shared.customFolderPath)

        // UPnP DMR controls
        settings.upnpFriendlyNameField.stringValue = "AMR Studio Renderer"
        settings.saveFriendlyNameClicked()
        XCTAssertEqual(SSDPService.shared.friendlyName, "AMR Studio Renderer")
        settings.upnpFriendlyNameField.stringValue = "   "
        settings.saveFriendlyNameClicked()
        XCTAssertEqual(SSDPService.shared.friendlyName, "AMR — Audio & Music Remote (Mac)")
        settings.copyUpnpUrlClicked()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), settings.upnpUrlField.stringValue)

        settings.enableLocalDMRSwitch.state = .off
        settings.localDMRToggled(settings.enableLocalDMRSwitch)
        XCTAssertFalse(UPnPMediaRendererServer.shared.isEnabled)

        // Diagnostic file logging controls
        settings.fileLoggingRotationPopUp.selectItem(withTag: 203)
        settings.fileLoggingRotationChanged(settings.fileLoggingRotationPopUp)
        XCTAssertEqual(DiagnosticLogger.shared.maxFileSizeMB, 2)
        XCTAssertEqual(DiagnosticLogger.shared.maxBackupCount, 3)

        settings.openLogFileClicked()
        settings.revealLogFileClicked()
        settings.rotateLogFileClicked()
        settings.clearLogFileClicked()
    }

    // MARK: - 10. MenuManager, QRCodeWindow, LaunchAtLoginManager & Models Codable Suite

    @MainActor
    func testMenuManagerQRCodeWindowLaunchAtLoginAndModelsSerialization() throws {
        _ = NSApplication.shared
        let prevLang = AMRLocalization.overrideIsEnglishForTesting
        let prevPasteboard = NSPasteboard.general.string(forType: .string)
        let prevActiveDLNA = DLNADiscoveryManager.shared.activeRendererUID
        let initialLoginEnabled = LaunchAtLoginManager.shared.isEnabled
        let baseline = SettingsWindow.shared.capturePreferencesSnapshot()

        let pendingConn = UUID()
        let pendingId = "menu-pending-\(UUID().uuidString.lowercased())"
        let upnpDSDMockID = "uuid:menu-upnp-dsd"
        let bluOSMockID = "bluos:MENU01"
        let roomProfID = "menu-room-\(UUID().uuidString.lowercased())"
        var customPresetID: String?

        defer {
            QRCodeWindow.shared.window?.orderOut(nil)
            SettingsWindow.shared.window?.orderOut(nil)
            ClientDeviceManager.shared.unregisterConnection(connectionId: pendingConn)
            ClientDeviceManager.shared.removeDevice(deviceId: pendingId)
            DLNADiscoveryManager.shared.activeRendererUID = prevActiveDLNA
            DLNADiscoveryManager.shared.lock.withLock {
                DLNADiscoveryManager.shared.discoveredRenderers.removeValue(forKey: upnpDSDMockID)
                DLNADiscoveryManager.shared.discoveredRenderers.removeValue(forKey: bluOSMockID)
            }
            if let cid = customPresetID {
                _ = DSPPresetManager.shared.deleteCustomPreset(id: cid)
            }
            _ = RoomAcousticService.shared.deleteProfile(id: roomProfID)
            _ = LaunchAtLoginManager.shared.setEnabled(initialLoginEnabled)
            SettingsWindow.shared.restorePreferencesSnapshot(baseline)
            if let prevPasteboard {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(prevPasteboard, forType: .string)
            }
            AMRLocalization.overrideIsEnglishForTesting = prevLang
        }

        // 1. QRCodeWindow rendering & Copy Address button
        let testShareURL = "http://192.168.1.25:8080/?invite=qrtest99"
        QRCodeWindow.shared.show(for: testShareURL)
        XCTAssertNotNil(QRCodeWindow.shared.window)
        if let stack = QRCodeWindow.shared.window?.contentView?.subviews.first(where: { $0 is NSStackView }) as? NSStackView {
            let imgView = stack.arrangedSubviews.compactMap { $0 as? NSImageView }.first
            XCTAssertNotNil(imgView?.image, "CIQRCodeGenerator must produce a valid QR NSImage")
            if let copyBtn = stack.arrangedSubviews.compactMap({ $0 as? NSButton }).first,
               let action = copyBtn.action {
                _ = NSApp.sendAction(action, to: copyBtn.target, from: copyBtn)
                XCTAssertEqual(NSPasteboard.general.string(forType: .string), testShareURL)
            }
        }
        QRCodeWindow.shared.window?.orderOut(nil)

        // 2. LaunchAtLoginManager
        LaunchAtLoginManager.shared.refreshStatus()
        _ = LaunchAtLoginManager.shared.setEnabled(false)
        LaunchAtLoginManager.shared.refreshStatus()

        // 3. MenuManager setup, client counters, status animation & submenus in EN & RU
        let roomBands = RoomAcousticService.isoThirdOctaveBandsHz
        let flatCurve = Array(repeating: 0.0, count: roomBands.count)
        let menuRoomProf = RoomAcousticProfile(
            id: roomProfID,
            name: "Menu Room EQ",
            measuredOnDevice: "iPhone",
            updatedAt: Date().timeIntervalSince1970 + 100,
            bandsHz: roomBands,
            measuredResponseDB: flatCurve,
            targetCurveDB: flatCurve,
            correctedResponseDB: flatCurve,
            maxPeakDeviationDB: 2.0,
            eqBands: [RoomEQBand(frequencyHz: 80, gainDB: -3.0, q: 3.0)],
            preampGainDB: -1.5
        )
        _ = RoomAcousticService.shared.mergeCloudProfiles(
            remoteProfiles: [menuRoomProf],
            remoteDeletedTimestamps: [:],
            remoteCorrectionEnabled: true,
            remoteActiveProfileID: roomProfID,
            remoteStateUpdatedAt: Date().timeIntervalSince1970 + 110
        )

        let savedPreset = DSPPresetManager.shared.saveCustomPreset(
            name: "Menu Custom NOS",
            configuration: EngineConfiguration(mode: .hqNOSPCM, headroomDB: -4.2, nosDitherMode: .ns9R2R20)
        )
        customPresetID = savedPreset.id

        DLNADiscoveryManager.shared.lock.withLock {
            DLNADiscoveryManager.shared.discoveredRenderers[upnpDSDMockID] = DiscoveredDLNARenderer(
                id: upnpDSDMockID,
                friendlyName: "Menu UPnP DSD",
                manufacturer: "AMR",
                modelName: "NAA",
                locationURL: URL(string: "http://192.168.1.70:49152/desc.xml")!,
                isBluOS: false,
                supportsNativeDSD: true
            )
            DLNADiscoveryManager.shared.discoveredRenderers[bluOSMockID] = DiscoveredDLNARenderer(
                id: bluOSMockID,
                friendlyName: "Menu BluOS",
                manufacturer: "Bluesound",
                modelName: "NODE",
                locationURL: URL(string: "http://192.168.1.71:11000/SyncStatus")!,
                isBluOS: true
            )
        }

        for isEn in [true, false] {
            AMRLocalization.overrideIsEnglishForTesting = isEn
            MenuManager.shared.setup()
            MenuManager.shared.updateClientCount(0)
            MenuManager.shared.updateClientCount(1)
            MenuManager.shared.updateClientCount(2)
            MenuManager.shared.updateClientCount(5)

            let playingTrack = TrackInfo(id: "t1", name: "Menu Track", artist: "Artist", sampleRate: 192_000, bitDepth: 24)
            let playingStatus = PlayerStatus(playerState: "playing", track: playingTrack)
            MenuManager.shared.updateMenuState(with: playingStatus)
            MenuManager.shared.updateMenuState(with: playingStatus)
            MenuManager.shared.updateMenuState(with: playingStatus)

            let stoppedStatus = PlayerStatus(playerState: "stopped", audioDeviceSampleRate: 88_200, audioDeviceBitDepth: 24)
            MenuManager.shared.updateMenuState(with: stoppedStatus)

            DLNADiscoveryManager.shared.activeRendererUID = "dlna:\(bluOSMockID)"
            MenuManager.shared.updateMenuState(with: playingStatus)

            DLNADiscoveryManager.shared.activeRendererUID = "dlna:\(upnpDSDMockID)"
            MenuManager.shared.updateMenuState(with: playingStatus)
        }

        // Pending client device branch in updateClientCount
        _ = ClientDeviceManager.shared.registerConnection(
            connectionId: pendingConn,
            deviceId: pendingId,
            deviceName: "Pending Phone",
            deviceType: "mobile",
            preferredLockScreen: true,
            remoteIP: "192.168.1.99"
        )
        AMRLocalization.overrideIsEnglishForTesting = true
        MenuManager.shared.updateClientCount(1)
        AMRLocalization.overrideIsEnglishForTesting = false
        MenuManager.shared.updateClientCount(1)

        // Dispatch safe MenuManager submenu actions via Mirror
        let mirror = Mirror(reflecting: MenuManager.shared)
        if let roomRoot = mirror.children.first(where: { $0.label == "roomMenuItem" })?.value as? NSMenuItem,
           let roomSub = roomRoot.submenu {
            for item in roomSub.items where item.isEnabled {
                if let action = item.action, let target = item.target {
                    _ = NSApp.sendAction(action, to: target, from: item)
                }
            }
        }
        if let dspRoot = mirror.children.first(where: { $0.label == "dspMenuItem" })?.value as? NSMenuItem,
           let dspSub = dspRoot.submenu {
            if let passthroughItem = dspSub.items.first(where: { ($0.representedObject as? String) == "builtin_passthrough" }),
               let action = passthroughItem.action, let target = passthroughItem.target {
                _ = NSApp.sendAction(action, to: target, from: passthroughItem)
            }
        }

        // 4. Models/* Complete Codable & Edge-Case Verification
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        // BookletModels
        let bPage = BookletPageInfo(
            pageIndex: 0, pageNumber: 1, width: 1200, height: 1200,
            aspectRatio: 1.0, title: "Cover", imageUrl: "/page/0.jpg", thumbUrl: "/thumb/0.jpg"
        )
        let bTrack = BookletTrackCreditInfo(
            number: 1, discNumber: 1, title: "Speak to Me", artist: "Pink Floyd",
            composer: "Nick Mason", durationSeconds: 68, isrc: "GBAYE7300001",
            audioBadge: "24-bit/192 kHz", commentary: "Intro", producers: ["Pink Floyd"],
            vocals: ["Clare Torry"], instruments: ["Tape Loops"], samples: [], studios: ["Abbey Road"]
        )
        let bEdit = BookletEditorialContent(
            genre: "Progressive Rock", releaseDate: "1973-03-01", recordLabel: "Harvest",
            copyright: "℗ 1973", isMasteredForItunes: true, audioTraits: ["hi-res-lossless"],
            artworkUrl: "https://example.com/art.jpg", summaryQuote: "Iconic.",
            editorialParagraphs: ["Recorded at Abbey Road."], recordingStudios: ["Abbey Road"],
            tracks: [bTrack]
        )
        let booklet = BookletInfo(
            available: true, bookletId: "bk-1", title: "Digital Booklet",
            album: "The Dark Side of the Moon", artist: "Pink Floyd",
            source: "apple_editorial", sourceTitle: "Apple Music",
            isOriginalPdf: false, hasEditorialNotes: true, pageCount: 1,
            fileSizeBytes: 262_144, recordLabel: "Harvest", copyright: "℗ 1973",
            releaseDate: "1973", pdfUrl: "/api/booklet.pdf", pages: [bPage], editorial: bEdit
        )
        let decodedBooklet = try decoder.decode(BookletInfo.self, from: try encoder.encode(booklet))
        XCTAssertEqual(decodedBooklet, booklet)

        // CatalogModels (full & sparse JSON decode + TrackInfo.formattedDuration)
        XCTAssertEqual(TrackInfo(duration: 0).formattedDuration, "0:00")
        XCTAssertEqual(TrackInfo(duration: -10).formattedDuration, "0:00")
        XCTAssertEqual(TrackInfo(duration: 65).formattedDuration, "1:05")
        XCTAssertEqual(TrackInfo(duration: 245.9).formattedDuration, "4:05")

        let fullTrack = TrackInfo(
            id: "tr-1", numericId: 101, name: "Money", artist: "Pink Floyd", album: "DSOTM",
            duration: 382, hasArtwork: true, artworkUrl: "/art.jpg", artworkDataBase64: "AA==",
            favorited: true, isLocal: true, playedCount: 7, playedDate: 1_700_000_000,
            dateAdded: 1_690_000_000, url: "https://music.apple.com/track/1",
            previewUrl: "https://preview.example/1.m4a", index: 0, isCurrent: true,
            sampleRate: 192_000, bitDepth: 24, bitRate: 9216, catalogId: "10101",
            persistentId: "ABCD1234", inLibrary: true
        )
        let decodedTrack = try decoder.decode(TrackInfo.self, from: try encoder.encode(fullTrack))
        XCTAssertEqual(decodedTrack.id, "tr-1")
        XCTAssertEqual(decodedTrack.sampleRate, 192_000)

        let sparseTrack = try decoder.decode(TrackInfo.self, from: Data("{}".utf8))
        XCTAssertFalse(sparseTrack.id.isEmpty)
        XCTAssertEqual(sparseTrack.name, "")
        XCTAssertEqual(sparseTrack.formattedDuration, "0:00")

        let playlist = PlaylistInfo(
            name: "Reference", trackCount: 10, artworkUrl: "/pl.jpg", isPlaylist: true,
            id: "p.1", catalogId: "pl.cat1", alternateNames: ["Ref"], url: "https://music.apple.com",
            curatorName: "AMR", description: "Hi-Res"
        )
        let artist = ArtistInfo(
            name: "Pink Floyd", id: "ar.1", genre: "Rock", url: "https://music.apple.com",
            trackCount: 50, albumCount: 15, artwork: "/ar.jpg"
        )
        let album = AlbumInfo(
            id: "al.1", name: "Animals", artist: "Pink Floyd", artwork: "/al.jpg",
            releaseDate: "1977", trackCount: 5, genre: "Rock", url: "https://music.apple.com",
            tracks: [fullTrack], inLibrary: true, libraryTrackCount: 5, catalogTrackCount: 5,
            catalogAlbumId: "cat.al.1", isCompleteInLibrary: true, isLibraryView: true, dateAdded: 1_700_000_000
        )
        let station = StationInfo(
            id: "st.1", name: "Personal Station", subtitle: "Live", artwork: "/st.jpg",
            url: "music://station", isLive: true, color: "#FA2D48", isPersonal: true, provider: "apple"
        )
        let queueInfo = PlaybackQueueInfo(
            playlist: "Queue", currentIndex: 1, totalTracks: 2, shuffle: true, revision: 9,
            stopAfterCurrent: true, upcomingTracks: [fullTrack], tracks: [fullTrack], historyTracks: [sparseTrack]
        )
        XCTAssertEqual(try decoder.decode(PlaylistInfo.self, from: try encoder.encode(playlist)).name, "Reference")
        XCTAssertEqual(try decoder.decode(ArtistInfo.self, from: Data("{}".utf8)).name, "")
        XCTAssertEqual(try decoder.decode(AlbumInfo.self, from: Data("{}".utf8)).id, "")
        XCTAssertEqual(try decoder.decode(StationInfo.self, from: try encoder.encode(station)).id, "st.1")
        XCTAssertEqual(try decoder.decode(PlaybackQueueInfo.self, from: try encoder.encode(queueInfo)).revision, 9)
        XCTAssertEqual(try decoder.decode(PlaybackQueueInfo.self, from: Data("{}".utf8)).currentIndex, 0)

        // Models.swift (SpectralAnalysisInfo & PlayerStatus full + sparse JSON decode)
        let spectral = SpectralAnalysisInfo(
            isEnabled: true, isCached: true, verdict: "verified_hires",
            verdictTitle: "True Hi-Res", verdictDescription: " ultrasonic energy verified",
            isAuthentic: true, sampleRate: 192_000, claimedBitDepth: 24, effectiveBitDepth: 24,
            isZeroPadded: false, cutoffFrequencyHz: 82_000, nyquistFrequencyHz: 96_000,
            ultrasonicEnergyDb: -48.0, highBandEnergyDb: -28.0, dynamicRangeCrestDb: 16.5,
            analyzedFramesCount: 131_072, rtaBands: Array(repeating: -24.0, count: 32),
            ttDrScore: 14, ttDrStatus: "ready", integratedLufs: -14.2, shortTermLufs: -13.8,
            momentaryLufs: -12.5, loudnessRangeLu: 8.4, truePeakDbtp: -0.8, ispClipCount: 0,
            phaseCorrelation: 0.92, stereoWidthPercent: 68.0, channelBalanceDb: 0.1
        )
        XCTAssertEqual(try decoder.decode(SpectralAnalysisInfo.self, from: try encoder.encode(spectral)), spectral)
        XCTAssertEqual(try decoder.decode(SpectralAnalysisInfo.self, from: Data("{}".utf8)).sampleRate, 44_100)

        let fullStatus = PlayerStatus(
            playerState: "playing", position: 42.5, duration: 382.0, volume: 100,
            shuffle: true, repeatMode: "all", playlist: "Reference", isRadio: false,
            audioQuality: "Hi-Res Lossless", isMusicAppRunning: true, isDucked: false,
            isVolumeLockedTo100: true, track: fullTrack, audioDeviceName: "Holo May",
            audioDeviceSampleRate: 192_000, audioDeviceBitDepth: 24, isBitPerfect: true,
            isStereoMasterEnforced: true, isClockSyncedDsp: true, isDacMutingGuardEnabled: true,
            dacMutingGuardMs: 100, spectralAnalysis: spectral, ampVolumeControlEnabled: true,
            ampBrandName: "Rotel", ampVolume: 52, ampMaxVolume: 80, ampMuted: false,
            ampConnected: true, ampSoundCheckEnabled: true, ampLowVolSmartNormEnabled: true,
            ampSoundCheckGainDb: -2.4, ampSoundCheckOffset: -2, ampBaseVolume: 54,
            ampPoweredOn: true, ampWarmingUp: false, ampWarmupRemainingSec: 0,
            ampPowerOnDelaySec: 5, ampIdleStandbySec: 900, ampEndpoint: "192.168.1.50:9590",
            ampReconnecting: false, ampReconnectAttempt: 0, ampNextRetrySec: nil, ampLastError: nil,
            dspMode: "sdm_dop", dspBadge: "DSD256", dspProfile: "7EC-Balanced",
            dspOutputSampleRate: 11_289_600, dspDoPCarrierRate: 705_600, dspIsHogMode: true,
            dspIsIntegerMode: true, dspCpuLoadPercent: 8.4, dspRingBufferFillPercent: 98.0,
            isDlnaActive: false, roomCorrectionActive: true, roomProfileName: "Main Room",
            lateNightDrcMode: "gentle", lateNightDrcEnabled: true, lateNightDrcProfile: "gentle",
            lateNightDrcGainDb: 1.8, masteringDeclipMode: "auto", masteringDeclipRestoredDb: 1.2,
            masteringDeesserMode: "gentle", masteringDeesserGainDb: -1.1, isBuffering: false,
            isStreamStalled: false, isStagingBuffer: false, loadingStage: nil,
            sourceSampleRate: 192_000, sourceBitDepth: 24, sourceBitRate: 9216,
            stopAfterCurrent: true, dspConfiguredMode: "sdm_dop", hiresBridgeInstalled: true,
            dspTrellisOrder: 8, dspTrellisBranches: 16, dspConfiguredTrellisBranches: 16,
            dspTrellisGovernorActive: false, isUpnpNativeDsd: false, upnpDsdContainer: "dff"
        )
        XCTAssertTrue(fullStatus.isPlaying)
        let decodedStatus = try decoder.decode(PlayerStatus.self, from: try encoder.encode(fullStatus))
        XCTAssertTrue(decodedStatus.isPlaying)
        XCTAssertEqual(decodedStatus.dspBadge, "DSD256")
        let sparseStatus = try decoder.decode(PlayerStatus.self, from: Data("{}".utf8))
        XCTAssertFalse(sparseStatus.isPlaying)
        XCTAssertEqual(sparseStatus.playerState, "stopped")

        // ResponseModels.swift & AnyCodable
        struct CustomDescribable: CustomStringConvertible { var description: String { "custom-desc" } }
        let anyPayload = AnyCodable([
            "nilVal": (nil as Any?) as Any,
            "str": "hello",
            "bool": true,
            "cfBool": NSNumber(value: false),
            "int": 99,
            "double": 12.5,
            "nanDouble": Double.nan,
            "float": Float(2.5),
            "infFloat": Float.infinity,
            "arr": [1, "two", true] as [Any],
            "fallback": CustomDescribable()
        ] as [String: Any])
        let encodedAny = try encoder.encode(anyPayload)
        let decodedAny = try decoder.decode(AnyCodable.self, from: encodedAny)
        let unwrapped = decodedAny.value as? [String: Any?]
        XCTAssertEqual(unwrapped?["str"] as? String, "hello")
        XCTAssertEqual(unwrapped?["int"] as? Int, 99)
        XCTAssertEqual((unwrapped?["nanDouble"] as? NSNumber)?.doubleValue, 0.0)
        XCTAssertEqual((unwrapped?["infFloat"] as? NSNumber)?.doubleValue, 0.0)
        XCTAssertEqual(unwrapped?["fallback"] as? String, "custom-desc")
        XCTAssertNil( AnyCodable(nil).value )

        // All Response DTOs
        _ = try decoder.decode(PlaylistTracksResponse.self, from: try encoder.encode(PlaylistTracksResponse(playlist: "P", tracks: [fullTrack])))
        _ = try decoder.decode(PlaylistsResponse.self, from: try encoder.encode(PlaylistsResponse(playlists: [playlist])))
        _ = try decoder.decode(ArtistsResponse.self, from: try encoder.encode(ArtistsResponse(artists: [artist])))
        _ = try decoder.decode(AlbumsResponse.self, from: try encoder.encode(AlbumsResponse(albums: [album])))
        _ = try decoder.decode(SongsResponse.self, from: try encoder.encode(SongsResponse(songs: [fullTrack])))
        _ = try decoder.decode(LibraryRecentResponse.self, from: try encoder.encode(LibraryRecentResponse(albums: [album], songs: [fullTrack])))
        _ = try decoder.decode(ArtistLibraryDetailResponse.self, from: try encoder.encode(ArtistLibraryDetailResponse(artist: "Pink Floyd", trackCount: 5, albumCount: 1, albums: [album], songs: [fullTrack])))
        _ = try decoder.decode(ArtistDetailResponse.self, from: try encoder.encode(ArtistDetailResponse(id: "ar.1", artist: "Pink Floyd", genre: "Rock", artwork: "/a.jpg", url: nil, inLibrary: true, isLibraryView: true, trackCount: 5, albumCount: 1, libraryTrackCount: 5, libraryAlbumCount: 1, catalogTrackCount: 10, catalogAlbumCount: 2, albums: [album], songs: [fullTrack])))
        _ = try decoder.decode(StationsResponse.self, from: try encoder.encode(StationsResponse(stations: [station])))
        _ = try decoder.decode(SearchResponse.self, from: try encoder.encode(SearchResponse(songs: [fullTrack], albums: [album], artists: [artist])))
        let recRes = RecommendationResource(id: "r1", type: "albums", name: "Animals", subtitle: "Pink Floyd", artworkUrl: "/a.jpg", url: nil)
        let recGroup = PersonalRecommendationGroup(id: "g1", title: "Top Picks", contents: [recRes])
        _ = try decoder.decode(PersonalRecommendationGroup.self, from: try encoder.encode(recGroup))
        _ = try decoder.decode(PersonalMixesResponse.self, from: try encoder.encode(PersonalMixesResponse(mixes: [playlist], stations: [station])))
    }

    // MARK: - 11. Node.js VM & DOM Verification for PWA Request #40

    func testPWAWebUIRequest40LogicViaNode() throws {
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        probe.arguments = ["node", "--version"]
        probe.standardOutput = Pipe()
        probe.standardError = Pipe()
        do {
            try probe.run()
            probe.waitUntilExit()
        } catch {
            throw XCTSkip("Node.js runtime not available: \(error.localizedDescription)")
        }
        guard probe.terminationStatus == 0 else {
            throw XCTSkip("Node.js runtime returned non-zero status \(probe.terminationStatus)")
        }

        let html = WebUIContent.indexHTML
        let js = WebUIContent.appJS
        let css = WebUIContent.styleCSS
        let sw = WebUIContent.swJS
        let manifest = WebUIContent.manifestJSON

        XCTAssertFalse(js.isEmpty, "WebUIContent.appJS must load from Web bundle")
        XCTAssertFalse(css.isEmpty, "WebUIContent.styleCSS must load from Web bundle")
        XCTAssertTrue(html.contains("id=\"station-picker-modal\""))

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("AMRNodeVerify_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        try Data(html.utf8).write(to: tempDir.appendingPathComponent("index.html"))
        try Data(js.utf8).write(to: tempDir.appendingPathComponent("app.js"))
        try Data(css.utf8).write(to: tempDir.appendingPathComponent("style.css"))
        try Data(sw.utf8).write(to: tempDir.appendingPathComponent("sw.js"))
        try Data(manifest.utf8).write(to: tempDir.appendingPathComponent("manifest.json"))

        let verifyScript = #"""
        const fs = require('fs');
        const path = require('path');
        const vm = require('vm');
        const assert = require('assert');

        const dir = process.argv[2];
        const html = fs.readFileSync(path.join(dir, 'index.html'), 'utf8');
        const js = fs.readFileSync(path.join(dir, 'app.js'), 'utf8');
        const css = fs.readFileSync(path.join(dir, 'style.css'), 'utf8');
        const sw = fs.readFileSync(path.join(dir, 'sw.js'), 'utf8');
        const manifest = JSON.parse(fs.readFileSync(path.join(dir, 'manifest.json'), 'utf8'));

        // 1. Syntax compilation via V8 vm.Script
        new vm.Script(js, { filename: 'app.js' });
        new vm.Script(sw, { filename: 'sw.js' });
        assert.strictEqual(manifest.short_name, 'AMR');

        // 2. Request #40: Removed legacy buttons from index.html
        assert.strictEqual(html.includes('id="btn-amp-power"'), false, '#btn-amp-power must not exist in index.html');
        assert.strictEqual(html.includes('id="standby-btn-amp-power"'), false, '#standby-btn-amp-power must not exist in index.html');
        assert.strictEqual(html.includes('id="btn-toggle-queue-history"'), false, '#btn-toggle-queue-history must not exist in index.html');

        // 3. Request #40: Exact button order inside #station-picker-modal .station-options-list
        const modalStart = html.indexOf('id="station-picker-modal"');
        const qualityModalStart = html.indexOf('id="quality-modal"');
        assert(modalStart > 0 && qualityModalStart > modalStart, 'Expected #station-picker-modal before #quality-modal');
        const stationModalHtml = html.slice(modalStart, qualityModalStart);
        const listStart = stationModalHtml.indexOf('class="station-options-list"');
        assert(listStart > 0, 'Expected .station-options-list in #station-picker-modal');
        const optionsSection = stationModalHtml.slice(listStart);
        const buttonIds = [...optionsSection.matchAll(/<button\s+id="([^"]+)"/g)].map(m => m[1]);
        const expectedOrder = [
          'btn-go-to-artist',
          'btn-go-to-library-artist',
          'btn-go-to-album',
          'btn-modal-stop-after-current',
          'btn-station-by-track',
          'btn-station-by-artist',
          'btn-open-booklet',
          'btn-ai-mix-by-track',
          'btn-sonic-bridge-by-track',
          'btn-track-play-next',
          'btn-track-add-queue',
          'btn-track-remove-from-queue',
          'btn-add-track-library',
          'btn-remove-track-library',
          'btn-remove-artist-library'
        ];
        assert.deepStrictEqual(buttonIds, expectedOrder, 'Station picker menu order mismatch');

        // 4. Request #40 + Per-Device macOS-only Signal Path: quality-convert badge & read-only PWA chain slots (no PWA editor)
        assert(!html.includes('id="signal-topology-editor"'), 'PWA #signal-topology-editor must be removed (configured in macOS Settings only)');
        assert(!html.includes('id="btn-configure-signal-path"'), 'PWA #btn-configure-signal-path must be removed');
        assert(html.includes('id="signal-custom-before-dac"') && html.includes('id="signal-custom-after-dac"'), 'Missing read-only custom signal stage slots');
        assert(css.includes('.quality-badge.quality-convert .icon-dac'), 'Missing .quality-badge.quality-convert in style.css');
        assert(css.includes('.standby-dac-badge.quality-convert'), 'Missing .standby-dac-badge.quality-convert in style.css');
        assert(css.includes('.signal-node.is-custom-stage'), 'Missing .signal-node.is-custom-stage in style.css');
        assert(js.includes("badge.classList.add('quality-convert')"), 'Missing quality-convert assignment in app.js');

        // 5. Execute extracted pure PWA functions inside Node VM sandbox
        const roleMetaStart = js.indexOf('const SIGNAL_TOPO_ROLE_META =');
        const roleFnEnd = js.indexOf('let lastRenderedCustomSignalKey', roleMetaStart);
        assert(roleMetaStart > 0 && roleFnEnd > roleMetaStart, 'Failed to locate SIGNAL_TOPO_ROLE_META / getSignalStageRoleMeta');
        const extractedSnippet = js.slice(roleMetaStart, roleFnEnd) + '\nglobalThis.getSignalStageRoleMeta = getSignalStageRoleMeta;';
        const sandbox = {};
        sandbox.globalThis = sandbox;
        vm.runInNewContext(extractedSnippet, sandbox);

        assert.strictEqual(sandbox.getSignalStageRoleMeta('ddc').defaultPlacement, 'before_dac');
        assert.strictEqual(sandbox.getSignalStageRoleMeta('preamp').defaultPlacement, 'after_dac');
        assert.strictEqual(sandbox.getSignalStageRoleMeta('power_amp').defaultPlacement, 'after_amp');
        assert.strictEqual(sandbox.getSignalStageRoleMeta('UNKNOWN_ROLE').shortEn, 'Stage');

        // 6. v3.1.0 iOS Client Parity Audit (3-Tab Signal Path, Sleep Timer, VU Canvas, Swipe & Context Menu)
        const requiredParityIds = [
          'audio-quality-dr-inline',
          'mobile-dac-dr-inline',
          'player-sleep-timer-pill',
          'btn-queue-sleep-timer',
          'btn-queue-options-menu',
          'queue-options-popover',
          'btn-artist-toggle-source',
          'btn-detail-open-artist',
          'btn-detail-artist-radio',
          'station-quick-tiles-row',
          'btn-station-create-playlist',
          'btn-track-remove-from-queue',
          'signal-tab-btn-path',
          'signal-tab-btn-dsp',
          'signal-tab-btn-analysis',
          'signal-overview-pills',
          'btn-signal-open-dsp-tab',
          'btn-toggle-mastering-drc',
          'dsp-ab-compare-card',
          'btn-dsp-blind-toggle',
          'room-peq-ab-section',
          'sleep-timer-modal',
          'sleep-fade-out-checkbox',
          'sleep-amp-standby-checkbox',
          'standby-btn-display-settings',
          'standby-visual-mode-select',
          'standby-oled-shield-checkbox',
          'amr-vol-step-buttons-checkbox',
          'new-playlist-modal',
          'amr-context-menu'
        ];
        for (const reqId of requiredParityIds) {
          assert(html.includes(`id="${reqId}"`), `Missing iOS-parity DOM element #${reqId} in index.html`);
        }
        assert(!html.includes('id="signal-stereo-master-checkbox"'), 'Stereo Master priority toggle must only exist in macOS System Settings');
        assert(!html.includes('id="standby-vu-canvas"') && !html.includes('value="vuMeters"'), 'Analog VU meters must be absent from index.html');
        assert(!html.includes('id="standby-btn-wled-toggle"'), 'Duplicate WLED gear button must be absent from StandBy/TV header');
        assert(css.includes('.ios-compact-detail-hero > .detail-primary-actions'), 'Missing side-by-side detail primary actions CSS');
        assert(!css.includes('.amr-swipe-host'), 'Mobile row swipe styles must be removed from style.css');
        assert(css.includes('#station-picker-modal .station-modal-card > .modal-header'), 'Missing pinned safe-area header CSS for track actions modal');
        assert(css.includes('.library-group-block') && css.includes('.library-group-heading'), 'Missing library-group-block spacing CSS');
        assert(css.includes('#quality-modal .signal-tab-header-bar'), 'Missing 3-tab signal header CSS in style.css');

        const sleepFmtStart = js.indexOf('function formatSleepCountdownSeconds(totalSec)');
        const sleepFmtEnd = js.indexOf('function clearSleepTimerTicker', sleepFmtStart);
        assert(sleepFmtStart > 0 && sleepFmtEnd > sleepFmtStart, 'Missing Sleep Timer pure helper');
        vm.runInNewContext(
          js.slice(sleepFmtStart, sleepFmtEnd) +
          '\nglobalThis.formatSleepCountdownSeconds = formatSleepCountdownSeconds;',
          sandbox
        );
        assert.strictEqual(sandbox.formatSleepCountdownSeconds(905), '15:05');
        assert.strictEqual(sandbox.formatSleepCountdownSeconds(3661), '1:01:01');

        console.log('NODE_REQUEST40_OK');
        """#

        let scriptURL = tempDir.appendingPathComponent("verify.js")
        try Data(verifyScript.utf8).write(to: scriptURL)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["node", scriptURL.path, tempDir.path]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()

        let stdoutStr = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderrStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(proc.terminationStatus, 0, "Node verification failed:\nSTDOUT: \(stdoutStr)\nSTDERR: \(stderrStr)")
        XCTAssertTrue(stdoutStr.contains("NODE_REQUEST40_OK"))
    }
}
