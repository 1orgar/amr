//
//  AMRHiResBridgeManager.swift
//  AMRMac
//
//  Manages the bundled User-Space CoreAudio HAL Plug-In (`AMRHiResBridge.driver`, 44.1 – 384 kHz)
//  and automatic Default Output routing during Exclusive Hog Mode DSP (`DSD DoP` / `HQ NOS PCM`).
//
//  Why this exists:
//  When AMR locks an external USB/Thunderbolt DAC in Exclusive `Hog Mode` (`kAudioDevicePropertyHogMode`),
//  macOS automatically moves `kAudioHardwarePropertyDefaultOutputDevice` (which clocks `Music.app`)
//  to the built-in Mac speaker codec, whose hardware sample rate caps at `96 kHz` — forcing `Music.app`
//  to downsample `176.4 / 192 kHz` Hi-Res tracks by `÷2` (`88.2 / 96 kHz`) before `CATapDescription`.
//  Engaging `AMR Hi-Res Virtual Transport` (`44.1 – 384 kHz`) as the silent `DefaultOutputDevice`
//  exclusively while `Hog Mode` DSP is active unlocks 100% 1:1 native `176.4 / 192 kHz` capture!
//

import AppKit
import CoreAudio
import Foundation
import os

public final class AMRHiResBridgeManager: @unchecked Sendable {
    public static let shared = AMRHiResBridgeManager()

    public static let bridgeDeviceUID = "com.amraudio.hires-bridge"
    public static let bridgeDeviceName = "AMR Hi-Res Virtual Transport"
    public static let driverBundleName = "AMRHiResBridge.driver"
    public static let systemHALPlugInsDir = "/Library/Audio/Plug-Ins/HAL"
    public static let installedDriverPath = "/Library/Audio/Plug-Ins/HAL/AMRHiResBridge.driver"
    /// SHA-256 of `AMRHiResBridge.c` shipped with `v1.0.1` (`CFBundleVersion = 2`) before `AMRDriverSourceSHA256`
    /// Info.plist stamping was introduced, ensuring existing `v1.0.1` installs are recognized without redundant prompts.
    public static let baselineBuild2SourceSHA256 = "6166d6d09ba494ae699d1ba90b45ff90174b5eafb151ceccd341dbc7b25998cf"

    public struct DriverVersionInfo: Equatable, Sendable {
        public let shortVersion: String
        public let buildNumber: Int
        public let sourceSHA256: String?

        public init(shortVersion: String, buildNumber: Int, sourceSHA256: String? = nil) {
            let trimmedVer = shortVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            self.shortVersion = trimmedVer.isEmpty ? "1.0.0" : trimmedVer
            self.buildNumber = max(1, buildNumber)
            let trimmedHash = sourceSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            self.sourceSHA256 = (trimmedHash?.isEmpty == false) ? trimmedHash : nil
        }
    }

    public enum HiResBridgeOperation: Equatable, Sendable {
        case idle
        case installing
        case uninstalling
    }

    public enum DriverActionOutcome: Equatable, Sendable {
        case succeeded
        case cancelled
        case failed(String)
    }

    public enum HiResBridgeUIState: Equatable, Sendable {
        case installing
        case uninstalling
        case engagedInHogMode(version: String, sampleRateHz: Double)
        case installedReady(version: String)
        case updateAvailable(installedVersion: String, bundledVersion: String, isEngaged: Bool)
        case installedPendingReload(version: String)
        case notInstalledUsingThirdParty(deviceName: String, maxRateHz: Double)
        case notInstalled
    }

    private let kSavedPreBridgeOutputUIDKey = "amr_hires_bridge_saved_output_uid"
    private let kActiveEngagedBridgeUIDKey = "amr_hires_bridge_active_uid"
    private let kBridgeEngagedFlagKey = "amr_hires_bridge_engaged"

    private let lock = OSAllocatedUnfairLock()
    private let rateSwitchLock = NSLock()
    private var currentOperationInternal: HiResBridgeOperation = .idle
    private var simulatedBridgeDeviceIDForTesting: AudioDeviceID? = nil
    private var simulatedBridgeRatesForTesting: [Double] = []
    private var simulatedBridgeEngagedRateForTesting: Double? = nil

    private struct CachedVirtualHostSnapshot {
        let timestampMono: Double
        let hoggedID: AudioDeviceID
        let amrBridgeDeviceID: AudioDeviceID?
        let bestHost: (id: AudioDeviceID, uid: String, name: String, maxRateHz: Double, isAMRBridge: Bool)?
    }
    private var cachedVirtualHostSnapshot: CachedVirtualHostSnapshot? = nil
    private var cachedAMRBridgeLookup: (timestampMono: Double, deviceID: AudioDeviceID?)? = nil

    /// Invalidates cached CoreAudio virtual host lookup (called when `kAudioHardwarePropertyDevices` changes or after driver install/remove).
    public func invalidateBridgeLookupCache() {
        lock.withLock {
            cachedVirtualHostSnapshot = nil
            cachedAMRBridgeLookup = nil
        }
    }

    public var currentOperation: HiResBridgeOperation {
        lock.withLock { currentOperationInternal }
    }

    public var savedPreBridgeOutputUID: String {
        lock.withLock {
            AppStorageProvider.shared.string(forKey: kSavedPreBridgeOutputUIDKey) ?? ""
        }
    }

    public var activeEngagedBridgeUID: String {
        lock.withLock {
            let engaged = AppStorageProvider.shared.bool(forKey: kBridgeEngagedFlagKey)
            guard engaged else { return "" }
            return AppStorageProvider.shared.string(forKey: kActiveEngagedBridgeUIDKey) ?? ""
        }
    }

    private var isTestingEnv: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    private init() {}

    // MARK: - Identification, Raw CoreAudio Discovery & UI State Machine

    public static func isInternalBridgeDevice(uid: String, name: String) -> Bool {
        return uid == bridgeDeviceUID || name == bridgeDeviceName
    }

    public var isDriverInstalledOnDisk: Bool {
        FileManager.default.fileExists(atPath: Self.installedDriverPath)
    }

    /// Queries CoreAudio (`kAudioHardwarePropertyDevices`) directly so internal virtual transports
    /// filtered out of user-facing `CoreAudioDeviceManager.getOutputDevices()` (like `com.amraudio.hires-bridge`)
    /// are always discovered reliably.
    public static func lookupRawCoreAudioOutputDeviceID(byUID targetUID: String) -> AudioDeviceID? {
        guard !targetUID.isEmpty else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return nil
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        guard count > 0 else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return nil
        }
        for devID in ids where devID != 0 {
            let uid = CoreAudioDeviceManager.shared.stringProperty(objectID: devID, selector: kAudioDevicePropertyDeviceUID) ?? ""
            if uid == targetUID && CoreAudioDeviceManager.shared.hasOutputStreams(deviceID: devID) {
                return devID
            }
        }
        return nil
    }

    public static func readDriverVersionInfo(at bundleURL: URL) -> DriverVersionInfo? {
        let plistURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        let shortVer = (plist["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "1.0.0"
        let buildRaw = (plist["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "1"
        let buildNum = Int(buildRaw) ?? 1
        let srcSHA256 = plist["AMRDriverSourceSHA256"] as? String
        return DriverVersionInfo(
            shortVersion: shortVer,
            buildNumber: buildNum,
            sourceSHA256: srcSHA256
        )
    }

    /// Determines whether an installed `AMRHiResBridge.driver` needs to be updated.
    /// Update prompts are strictly gated on actual C driver source code changes (`AMRDriverSourceSHA256`),
    /// never on host app rebuilds or marketing/build number bumps when the driver code is unchanged.
    public static func isDriverUpdateRequired(installed: DriverVersionInfo, bundled: DriverVersionInfo) -> Bool {
        if let instHash = installed.sourceSHA256, let bundHash = bundled.sourceSHA256 {
            return instHash != bundHash
        }
        if installed.sourceSHA256 == nil, let bundHash = bundled.sourceSHA256 {
            if installed.buildNumber >= 2 && bundHash == baselineBuild2SourceSHA256 {
                return false
            }
            return true
        }
        return installed.buildNumber < bundled.buildNumber
    }

    public func findInstalledAMRBridgeDeviceID() -> AudioDeviceID? {
        if let sim = lock.withLock({ simulatedBridgeDeviceIDForTesting }) {
            return sim
        }
        guard !isTestingEnv else { return nil }
        let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9
        if let cached = lock.withLock({ cachedAMRBridgeLookup }),
           (nowMono - cached.timestampMono) <= 3.0 {
            return cached.deviceID
        }
        let found = Self.lookupRawCoreAudioOutputDeviceID(byUID: Self.bridgeDeviceUID)
        lock.withLock {
            cachedAMRBridgeLookup = (nowMono, found)
            if let existing = cachedVirtualHostSnapshot, (nowMono - existing.timestampMono) <= 3.0 {
                cachedVirtualHostSnapshot = CachedVirtualHostSnapshot(
                    timestampMono: nowMono,
                    hoggedID: existing.hoggedID,
                    amrBridgeDeviceID: found,
                    bestHost: existing.bestHost
                )
            }
        }
        return found
    }

    public var isBridgeLoadedInCoreAudio: Bool {
        findInstalledAMRBridgeDeviceID() != nil
    }

    /// O(1) cached check used by periodic `PlayerStatus` and `dsp_settings` payloads so status polling performs zero synchronous `coreaudiod` IPC.
    public func hasAnyHiResVirtualTransportReady(excludingHoggedDeviceID hoggedID: AudioDeviceID = 0) -> Bool {
        findBestHiResVirtualHostDevice(excludingHoggedDeviceID: hoggedID) != nil
    }

    public func resolveUIState(activeHoggedDeviceID: AudioDeviceID = 0) -> HiResBridgeUIState {
        let (op, simID, simEngagedRate) = lock.withLock {
            (currentOperationInternal, simulatedBridgeDeviceIDForTesting, simulatedBridgeEngagedRateForTesting)
        }
        switch op {
        case .installing:
            return .installing
        case .uninstalling:
            return .uninstalling
        case .idle:
            break
        }

        if let simID, simID != 0 {
            if let engagedRate = simEngagedRate, engagedRate > 0 {
                return .engagedInHogMode(version: "1.0.1", sampleRateHz: engagedRate)
            }
            return .installedReady(version: "1.0.1")
        }

        let installedURL = URL(fileURLWithPath: Self.installedDriverPath, isDirectory: true)
        let onDisk = isDriverInstalledOnDisk
        let installedVer = onDisk ? Self.readDriverVersionInfo(at: installedURL) : nil
        let bundledVer = locateBundledDriverURL().flatMap { Self.readDriverVersionInfo(at: $0) }

        if let bridgeID = findInstalledAMRBridgeDeviceID(), bridgeID != 0 {
            guard onDisk else {
                return .notInstalled
            }
            let curDefID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID() ?? 0
            let isEngaged = (curDefID == bridgeID)
            let dispVer = installedVer?.shortVersion ?? "1.0.0"

            if let inst = installedVer, let bund = bundledVer, Self.isDriverUpdateRequired(installed: inst, bundled: bund) {
                return .updateAvailable(
                    installedVersion: inst.shortVersion,
                    bundledVersion: bund.shortVersion,
                    isEngaged: isEngaged
                )
            }
            if isEngaged {
                let rate = HALDeviceManager.nominalSampleRate(deviceID: bridgeID)
                return .engagedInHogMode(version: dispVer, sampleRateHz: max(44_100.0, rate))
            }
            return .installedReady(version: dispVer)
        }

        if onDisk {
            return .installedPendingReload(version: installedVer?.shortVersion ?? "1.0.0")
        }

        if let other = findBestHiResVirtualHostDevice(excludingHoggedDeviceID: activeHoggedDeviceID), !other.isAMRBridge {
            return .notInstalledUsingThirdParty(deviceName: other.name, maxRateHz: other.maxRateHz)
        }

        return .notInstalled
    }

    /// Finds the best non-hogged virtual output device capable of `176.4` & `192 kHz` (`>= 192 kHz`):
    /// 1. Prefers AMR's own `com.amraudio.hires-bridge` (`44.1 – 384 kHz`).
    /// 2. Falls back to any other installed `kAudioDeviceTransportTypeVirtual` stereo sink supporting `176.4` & `192 kHz`
    ///    (e.g. BlackHole / Loopback) if `AMRHiResBridge.driver` has not been installed yet.
    public func findBestHiResVirtualHostDevice(
        excludingHoggedDeviceID hoggedID: AudioDeviceID
    ) -> (id: AudioDeviceID, uid: String, name: String, maxRateHz: Double, isAMRBridge: Bool)? {
        if let simID = lock.withLock({ simulatedBridgeDeviceIDForTesting }) {
            let rates = lock.withLock { simulatedBridgeRatesForTesting }
            let maxR = rates.max() ?? 384_000.0
            return (simID, Self.bridgeDeviceUID, Self.bridgeDeviceName, maxR, true)
        }
        guard !isTestingEnv else { return nil }

        let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9
        if let cached = lock.withLock({ cachedVirtualHostSnapshot }),
           cached.hoggedID == hoggedID,
           (nowMono - cached.timestampMono) <= 3.0 {
            return cached.bestHost
        }

        let rawAMRBridgeID = Self.lookupRawCoreAudioOutputDeviceID(byUID: Self.bridgeDeviceUID)
        lock.withLock {
            cachedAMRBridgeLookup = (nowMono, rawAMRBridgeID)
        }
        if let amrID = rawAMRBridgeID, amrID != 0, amrID != hoggedID {
            let rates = CoreAudioDeviceManager.shared.availableSampleRates(deviceID: amrID)
            let maxR = rates.max() ?? 384_000.0
            let result = (id: amrID, uid: Self.bridgeDeviceUID, name: Self.bridgeDeviceName, maxRateHz: maxR, isAMRBridge: true)
            lock.withLock {
                cachedVirtualHostSnapshot = CachedVirtualHostSnapshot(
                    timestampMono: nowMono,
                    hoggedID: hoggedID,
                    amrBridgeDeviceID: rawAMRBridgeID,
                    bestHost: result
                )
            }
            return result
        }

        // Scan existing third-party virtual devices (strictly virtual transport only — never physical speakers or HDMI!)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return nil
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return nil
        }

        for devID in ids where devID != 0 && devID != hoggedID {
            guard CoreAudioDeviceManager.shared.hasOutputStreams(deviceID: devID) else { continue }
            guard let transport = CoreAudioDeviceManager.shared.uint32Property(
                objectID: devID,
                selector: kAudioDevicePropertyTransportType
            ), transport == kAudioDeviceTransportTypeVirtual else {
                continue
            }
            let uid = CoreAudioDeviceManager.shared.stringProperty(objectID: devID, selector: kAudioDevicePropertyDeviceUID) ?? ""
            let name = CoreAudioDeviceManager.shared.stringProperty(objectID: devID, selector: kAudioObjectPropertyName) ?? ""
            if Self.isInternalBridgeDevice(uid: uid, name: name)
                || name.contains("AMR Tap Aggregate")
                || uid.contains("AMR-Tap-Aggregate") {
                continue
            }
            let rates = CoreAudioDeviceManager.shared.availableSampleRates(deviceID: devID)
            let has176k4 = rates.contains { abs($0 - 176_400.0) <= 1.5 }
            let has192k = rates.contains { abs($0 - 192_000.0) <= 1.5 }
            if has176k4 && has192k {
                let result = (id: devID, uid: uid, name: name, maxRateHz: rates.max() ?? 192_000.0, isAMRBridge: false)
                lock.withLock {
                    cachedVirtualHostSnapshot = CachedVirtualHostSnapshot(
                        timestampMono: nowMono,
                        hoggedID: hoggedID,
                        amrBridgeDeviceID: rawAMRBridgeID,
                        bestHost: result
                    )
                }
                return result
            }
        }
        lock.withLock {
            cachedVirtualHostSnapshot = CachedVirtualHostSnapshot(
                timestampMono: nowMono,
                hoggedID: hoggedID,
                amrBridgeDeviceID: rawAMRBridgeID,
                bestHost: nil
            )
        }
        return nil
    }

    // MARK: - Automatic Hog Mode Routing & Crash-Safe Restoration

    /// Switches macOS `DefaultOutputDevice` to `AMR Hi-Res Virtual Transport` (or an eligible `192 kHz` virtual sink)
    /// while `Hog Mode` DSP holds the physical USB/Thunderbolt DAC, locking the virtual clock to `targetSampleRateHz`.
    @discardableResult
    public func engageForHogDSP(
        hoggedDeviceID: AudioDeviceID,
        hoggedDeviceUID: String,
        targetSampleRateHz: Int
    ) -> AudioDeviceID? {
        guard !isTestingEnv else {
            return lock.withLock { simulatedBridgeDeviceIDForTesting }
        }
        guard let bridge = findBestHiResVirtualHostDevice(excludingHoggedDeviceID: hoggedDeviceID) else {
            return nil
        }

        let currentDefID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID() ?? 0
        let currentDefUID = (currentDefID != 0)
            ? (CoreAudioDeviceManager.shared.stringProperty(objectID: currentDefID, selector: kAudioDevicePropertyDeviceUID) ?? "")
            : ""

        lock.withLock {
            if currentDefID != bridge.id {
                let uidToRemember = !hoggedDeviceUID.isEmpty ? hoggedDeviceUID : currentDefUID
                if !uidToRemember.isEmpty && uidToRemember != bridge.uid && !uidToRemember.contains("AMR-Tap-Aggregate") {
                    AppStorageProvider.shared.set(uidToRemember, forKey: kSavedPreBridgeOutputUIDKey)
                }
            }
            AppStorageProvider.shared.set(bridge.uid, forKey: kActiveEngagedBridgeUIDKey)
            AppStorageProvider.shared.set(true, forKey: kBridgeEngagedFlagKey)
        }

        // Keep macOS system alert sounds on built-in speakers rather than the silent Hi-Res transport
        ensureSystemAlertOutputStaysOnPhysicalSpeaker(excludingIDs: [hoggedDeviceID, bridge.id])

        // Pre-set the virtual transport's nominal sample rate and rate-aligned IO buffer quantum (`512` @ <=48k,
        // `1024` @ 88.2/96k, `2048` @ >96k) to match the active track rate (44.1 .. 384 kHz)
        let clampedRate = Double(max(44_100, min(Int(bridge.maxRateHz.rounded()), targetSampleRateHz)))
        setNominalSampleRateDirect(deviceID: bridge.id, sampleRateHz: clampedRate)
        Self.alignVirtualBridgeBufferFrameSize(deviceID: bridge.id, sampleRateHz: Int(clampedRate.rounded()))

        if currentDefID != bridge.id {
            let wasDACRunningBeforeMove = (hoggedDeviceID != 0)
                && ((currentDefID == hoggedDeviceID && AudioProcessTapService.isMusicAppRunningAudioOutput())
                    || HALDeviceManager.isDeviceCurrentlyRunningSomewhere(hoggedDeviceID))
            if Self.setDefaultOutputWithVerification(deviceID: bridge.id) {
                AudioProcessTapService.shared.noteVirtualHostClockSwitched(
                    toSampleRateHz: Int(clampedRate.rounded())
                )
                NSLog("[AMRHiResBridge] 🚀 Engaged '%@' (%u) at %.1f kHz for 1:1 Hi-Res capture while USB DAC (%u) is in Hog Mode.",
                      bridge.name, bridge.id, clampedRate / 1000.0, hoggedDeviceID)
                // If we just moved macOS DefaultOutputDevice away from the physical USB DAC during active playback,
                // wait for ALL external clients (`Music.app`, `CADefaultDeviceAggregate`) to detach and allow XMOS UAC2
                // `AltSetting = 0` FIFO reset to complete before HALDeviceManager acquires Exclusive Hog Mode and flips to 705.6/768 kHz.
                if hoggedDeviceID != 0,
                   AudioEngineController.shared.activeHardwareOutputDeviceID != hoggedDeviceID {
                    HALDeviceManager.waitForExternalClientsAndUAC2Quiescence(
                        deviceID: hoggedDeviceID,
                        wasMovedFromDefaultOutput: (currentDefID == hoggedDeviceID) || wasDACRunningBeforeMove,
                        assumedInitiallyActive: wasDACRunningBeforeMove,
                        maxWaitMs: 360
                    )
                }
            } else {
                NSLog("[AMRHiResBridge] ⚠️ Failed to switch DefaultOutputDevice to '%@'", bridge.name)
                return nil
            }
        } else if hoggedDeviceID != 0,
                  AudioEngineController.shared.activeHardwareOutputDeviceID != hoggedDeviceID {
            HALDeviceManager.waitForExternalClientsAndUAC2Quiescence(
                deviceID: hoggedDeviceID,
                wasMovedFromDefaultOutput: false,
                assumedInitiallyActive: false,
                maxWaitMs: 360
            )
        }
        return bridge.id
    }

    /// Restores macOS `DefaultOutputDevice` back to the physical DAC or built-in speakers when DSP stops, suspends for DLNA, or quits.
    public func disengageFromHogDSP(preferredRestoreUID: String? = nil, applySwitchToPreferredEvenIfNotOnBridge: Bool = false) {
        AudioProcessTapService.shared.clearVirtualHostClockSwitchedFlag()
        guard !isTestingEnv else { return }

        let (savedUID, engagedBridgeUID): (String, String) = lock.withLock {
            let s = AppStorageProvider.shared.string(forKey: kSavedPreBridgeOutputUIDKey) ?? ""
            let b = AppStorageProvider.shared.string(forKey: kActiveEngagedBridgeUIDKey) ?? ""
            AppStorageProvider.shared.set("", forKey: kActiveEngagedBridgeUIDKey)
            AppStorageProvider.shared.set(false, forKey: kBridgeEngagedFlagKey)
            return (s, b)
        }

        let currentDefID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID() ?? 0
        let currentDefUID = (currentDefID != 0)
            ? (CoreAudioDeviceManager.shared.stringProperty(objectID: currentDefID, selector: kAudioDevicePropertyDeviceUID) ?? "")
            : ""
        let currentDefName = (currentDefID != 0)
            ? (CoreAudioDeviceManager.shared.stringProperty(objectID: currentDefID, selector: kAudioObjectPropertyName) ?? "")
            : ""

        let isCurrentlyOnEngagedBridge = Self.isInternalBridgeDevice(uid: currentDefUID, name: currentDefName)
            || (!engagedBridgeUID.isEmpty && currentDefUID == engagedBridgeUID)
        guard isCurrentlyOnEngagedBridge || applySwitchToPreferredEvenIfNotOnBridge else {
            return
        }

        let excludedBridgeUIDs: Set<String> = Set([Self.bridgeDeviceUID, engagedBridgeUID].filter { !$0.isEmpty })
        var candidateUIDs: [String] = []
        if let pref = preferredRestoreUID, !pref.isEmpty, !excludedBridgeUIDs.contains(pref) {
            candidateUIDs.append(pref)
        }
        if !savedUID.isEmpty, !excludedBridgeUIDs.contains(savedUID), !candidateUIDs.contains(savedUID) {
            candidateUIDs.append(savedUID)
        }

        for uid in candidateUIDs {
            if let restoreID = Self.lookupRawCoreAudioOutputDeviceID(byUID: uid), restoreID != 0 {
                if Self.setDefaultOutputWithVerification(deviceID: restoreID) {
                    NSLog("[AMRHiResBridge] 🔓 Restored DefaultOutputDevice to '%@' (%u)", uid, restoreID)
                    return
                }
            }
        }

        if isCurrentlyOnEngagedBridge {
            let physicalDevices = CoreAudioDeviceManager.shared.getOutputDevices()
                .filter { !excludedBridgeUIDs.contains($0.uid) }
            if let fallback = physicalDevices.first(where: { $0.isUSB }) ?? physicalDevices.first {
                _ = Self.setDefaultOutputWithVerification(deviceID: fallback.id)
                NSLog("[AMRHiResBridge] 🔓 Restored DefaultOutputDevice to fallback '%@' (%u)", fallback.name, fallback.id)
            }
        }
    }

    private static func setDefaultOutputWithVerification(deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0 else { return false }
        guard CoreAudioDeviceManager.shared.setDefaultOutputDevice(id: deviceID) else {
            return false
        }
        for attempt in 0..<16 {
            if CoreAudioDeviceManager.shared.getDefaultOutputDeviceID() == deviceID {
                return true
            }
            usleep(8_000)
            if attempt == 5 {
                _ = CoreAudioDeviceManager.shared.setDefaultOutputDevice(id: deviceID)
            }
        }
        return CoreAudioDeviceManager.shared.getDefaultOutputDeviceID() == deviceID
    }

    /// Engages `AMR Hi-Res Virtual Transport` during `BluOS / DLNA` network streaming whenever the Mac's
    /// local `DefaultOutputDevice` (e.g. headless Mac mini built-in speakers `<= 96 kHz` or HDMI `<= 48 kHz`)
    /// cannot clock `Music.app` natively at `targetSampleRateHz` (`176.4 / 192 kHz`), preventing `192 -> 96 -> 192 kHz` double resampling.
    @discardableResult
    public func engageForDLNAIfNeeded(targetSampleRateHz: Int) -> AudioDeviceID? {
        guard !isTestingEnv else {
            return lock.withLock { simulatedBridgeDeviceIDForTesting }
        }
        let currentDefID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID() ?? 0
        let currentDefUID = (currentDefID != 0)
            ? (CoreAudioDeviceManager.shared.stringProperty(objectID: currentDefID, selector: kAudioDevicePropertyDeviceUID) ?? "")
            : ""
        let currentDefName = (currentDefID != 0)
            ? (CoreAudioDeviceManager.shared.stringProperty(objectID: currentDefID, selector: kAudioObjectPropertyName) ?? "")
            : ""
        let engagedUID = lock.withLock { AppStorageProvider.shared.string(forKey: kActiveEngagedBridgeUIDKey) ?? "" }
        let isAlreadyOnBridge = Self.isInternalBridgeDevice(uid: currentDefUID, name: currentDefName)
            || (!engagedUID.isEmpty && currentDefUID == engagedUID)

        if currentDefID != 0 && !isAlreadyOnBridge {
            let avail = CoreAudioDeviceManager.shared.availableSampleRates(deviceID: currentDefID)
            if avail.contains(where: { abs($0 - Double(targetSampleRateHz)) <= 1.5 }) {
                if BitPerfectLogMonitor.shared.isEnabled || AudioEngineController.shared.isNetworkTransportActive {
                    setNominalSampleRateDirect(deviceID: currentDefID, sampleRateHz: Double(targetSampleRateHz))
                }
                return currentDefID
            }
        }

        let rememberUID = isAlreadyOnBridge ? "" : currentDefUID
        return engageForHogDSP(
            hoggedDeviceID: 0,
            hoggedDeviceUID: rememberUID,
            targetSampleRateHz: targetSampleRateHz
        )
    }

    /// Returns `true` when macOS `DefaultOutputDevice` is currently `AMR Hi-Res Virtual Transport` (or an engaged virtual bridge).
    public var isVirtualBridgeCurrentlyDefaultOutput: Bool {
        guard !isTestingEnv else { return false }
        let currentDefID = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID() ?? 0
        guard currentDefID != 0 else { return false }
        let currentDefUID = CoreAudioDeviceManager.shared.stringProperty(objectID: currentDefID, selector: kAudioDevicePropertyDeviceUID) ?? ""
        let currentDefName = CoreAudioDeviceManager.shared.stringProperty(objectID: currentDefID, selector: kAudioObjectPropertyName) ?? ""
        let engagedUID = lock.withLock { AppStorageProvider.shared.string(forKey: kActiveEngagedBridgeUIDKey) ?? "" }
        return Self.isInternalBridgeDevice(uid: currentDefUID, name: currentDefName)
            || (!engagedUID.isEmpty && currentDefUID == engagedUID)
    }

    /// Crash-safe recovery on cold launch: if AMR was updated or force-terminated while `AMR Hi-Res Virtual Transport`
    /// was the system default output, immediately restore the saved physical DAC (`kSavedPreBridgeOutputUIDKey`)
    /// BEFORE `AudioEngineController` resolves the target output device for `HQ NOS PCM` / `DSD DoP`.
    public func recoverOrphanedVirtualOutputOnLaunch() {
        guard !isTestingEnv else { return }
        guard !AudioEngineController.shared.isActivePipelineHook,
              !DLNADiscoveryManager.shared.hasActiveRenderer else {
            return
        }
        disengageFromHogDSP(preferredRestoreUID: nil, applySwitchToPreferredEvenIfNotOnBridge: false)
    }

    @discardableResult
    internal func setNominalSampleRateDirect(deviceID: AudioDeviceID, sampleRateHz: Double) -> Bool {
        guard deviceID != 0, sampleRateHz >= 44_100.0 else { return false }
        rateSwitchLock.lock()
        defer { rateSwitchLock.unlock() }

        let avail = CoreAudioDeviceManager.shared.availableSampleRates(deviceID: deviceID)
        if !avail.isEmpty && !avail.contains(where: { abs($0 - sampleRateHz) <= 1.5 }) {
            return false
        }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cur: Float64 = 0
        var sz = UInt32(MemoryLayout<Float64>.size)
        if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &sz, &cur) == noErr, abs(cur - sampleRateHz) < 0.5 {
            return false
        }
        var desired = Float64(sampleRateHz)
        let status = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, sz, &desired)
        guard status == noErr else { return false }
        if cur >= 44_100.0 {
            AudioProcessTapService.shared.noteVirtualHostClockSwitched(toSampleRateHz: Int(sampleRateHz.rounded()))
        }

        // AMRHiResBridge.driver commits gNominalSampleRate asynchronously inside coreaudiod's
        // PerformDeviceConfigurationChange; wait until the new clock settles so CATapDescription
        // never binds to a stale 44.1 / 88.2 kHz virtual clock when starting a 48 / 96 kHz track.
        for _ in 0..<20 {
            var check: Float64 = 0
            var checkSz = UInt32(MemoryLayout<Float64>.size)
            if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &checkSz, &check) == noErr,
               abs(check - sampleRateHz) < 0.5 {
                if cur >= 44_100.0 {
                    NSLog("[AMRHiResBridge] 🔄 Switched virtual host clock %.1f -> %.1f kHz", cur / 1000.0, check / 1000.0)
                }
                Self.alignVirtualBridgeBufferFrameSize(deviceID: deviceID, sampleRateHz: Int(sampleRateHz.rounded()))
                return true
            }
            usleep(5_000)
        }
        Self.alignVirtualBridgeBufferFrameSize(deviceID: deviceID, sampleRateHz: Int(sampleRateHz.rounded()))
        return true
    }

    internal static func alignVirtualBridgeBufferFrameSize(deviceID: AudioDeviceID, sampleRateHz: Int) {
        guard deviceID != 0, sampleRateHz >= 44_100 else { return }
        let uid = CoreAudioDeviceManager.shared.stringProperty(objectID: deviceID, selector: kAudioDevicePropertyDeviceUID) ?? ""
        let name = CoreAudioDeviceManager.shared.stringProperty(objectID: deviceID, selector: kAudioObjectPropertyName) ?? ""
        guard isInternalBridgeDevice(uid: uid, name: name) else { return }

        let targetFrames: UInt32
        if sampleRateHz > 96_000 {
            targetFrames = 2048
        } else if sampleRateHz > 48_000 {
            targetFrames = 1024
        } else {
            targetFrames = 512
        }

        for scope in [kAudioDevicePropertyScopeOutput, kAudioObjectPropertyScopeGlobal] {
            var bufAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyBufferFrameSize,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectHasProperty(deviceID, &bufAddr) else { continue }
            var curFrames: UInt32 = 0
            var u32Size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(deviceID, &bufAddr, 0, nil, &u32Size, &curFrames) == noErr,
               curFrames == targetFrames {
                return
            }
            var desired = targetFrames
            if AudioObjectSetPropertyData(deviceID, &bufAddr, 0, nil, u32Size, &desired) == noErr {
                return
            }
        }
    }

    private func ensureSystemAlertOutputStaysOnPhysicalSpeaker(excludingIDs: Set<AudioDeviceID>) {
        var sysAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var curSysID: AudioDeviceID = 0
        var sz = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &sysAddr, 0, nil, &sz, &curSysID) == noErr else {
            return
        }
        guard excludingIDs.contains(curSysID) else { return }

        let phys = CoreAudioDeviceManager.shared.getOutputDevices()
        if let builtIn = phys.first(where: { $0.transportType == "builtin" && !excludingIDs.contains($0.id) })
            ?? phys.first(where: { !excludingIDs.contains($0.id) }) {
            var newSysID = builtIn.id
            _ = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &sysAddr, 0, nil, sz, &newSysID)
        }
    }

    /// Routes macOS system alert/notification chimes (`kAudioHardwarePropertyDefaultSystemOutputDevice`)
    /// to built-in Mac speakers whenever an external USB/Thunderbolt DAC is active, preventing OS alert
    /// sounds from mixing into the shared CoreAudio float bus during `Bit-Perfect` / `Local Pre-DSP` playback.
    public func isolateSystemAlertChimesFromExternalDAC(dacDeviceID: AudioDeviceID) {
        guard !isTestingEnv, dacDeviceID != 0 else { return }
        guard HALDeviceManager.isEligibleExternalDACDevice(dacDeviceID) else { return }
        let phys = CoreAudioDeviceManager.shared.getOutputDevices()
        guard phys.contains(where: { $0.transportType == "builtin" && $0.id != dacDeviceID }) else { return }
        ensureSystemAlertOutputStaysOnPhysicalSpeaker(excludingIDs: [dacDeviceID])
    }

    // MARK: - Bundled Driver Path & Sanctioned macOS Admin Installer

    public func locateBundledDriverURL() -> URL? {
        if let resURL = Bundle.main.resourceURL {
            let candidate = resURL.appendingPathComponent(Self.driverBundleName, isDirectory: true)
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("Contents/MacOS/AMRHiResBridge").path) {
                return candidate
            }
        }
        // Fallback for local debug / unbundled execution
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let devCandidates = [
            cwd.appendingPathComponent("AMRMac/build/Audio & Music Remote.app/Contents/Resources/\(Self.driverBundleName)"),
            cwd.appendingPathComponent("build/Audio & Music Remote.app/Contents/Resources/\(Self.driverBundleName)")
        ]
        for url in devCandidates {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/MacOS/AMRHiResBridge").path) {
                return url
            }
        }
        return nil
    }

    private static func shellSingleQuoted(_ raw: String) -> String {
        return "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    @MainActor
    public func installBundledDriverWithAdminPrompt() async -> DriverActionOutcome {
        let canBegin: Bool = lock.withLock {
            guard currentOperationInternal == .idle else { return false }
            currentOperationInternal = .installing
            return true
        }
        guard canBegin else { return .cancelled }
        defer {
            lock.withLock { currentOperationInternal = .idle }
        }

        let isEn = AMRLocalization.isEnglish
        guard let srcURL = locateBundledDriverURL() else {
            return .failed(
                isEn
                    ? "AMRHiResBridge.driver was not found in the application bundle Resources."
                    : "Пакет AMRHiResBridge.driver не найден в ресурсах приложения."
            )
        }
        let bundledInfo = Self.readDriverVersionInfo(at: srcURL)

        let srcQuoted = Self.shellSingleQuoted(srcURL.path)
        let dstDirQuoted = Self.shellSingleQuoted(Self.systemHALPlugInsDir)
        let dstQuoted = Self.shellSingleQuoted(Self.installedDriverPath)

        let shellCmd = [
            "mkdir -p \(dstDirQuoted)",
            "rm -rf \(dstQuoted)",
            "cp -R \(srcQuoted) \(dstQuoted)",
            "xattr -cr \(dstQuoted) 2>/dev/null || true",
            "chown -R root:wheel \(dstQuoted)",
            "chmod -R 755 \(dstQuoted)",
            "(launchctl kickstart -kp system/com.apple.audio.coreaudiod || killall coreaudiod)"
        ].joined(separator: " && ")

        let escapedForAppleScript = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let scriptSource = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"

        let execResult: (ok: Bool, errText: String?) = await Task.detached(priority: .userInitiated) {
            var errDict: NSDictionary?
            let appleScript = NSAppleScript(source: scriptSource)
            let desc = appleScript?.executeAndReturnError(&errDict)
            if desc != nil && errDict == nil {
                return (true, nil)
            }
            let errNum = (errDict?[NSAppleScript.errorNumber] as? Int) ?? 0
            if errNum == -128 {
                return (false, "cancelled")
            }
            let msg = (errDict?[NSAppleScript.errorMessage] as? String) ?? "OSStatus \(errNum)"
            return (false, msg)
        }.value

        if !execResult.ok {
            if execResult.errText == "cancelled" {
                return .cancelled
            }
            return .failed(
                isEn
                    ? "Failed to install Hi-Res driver: \(execResult.errText ?? "")"
                    : "Не удалось установить Hi-Res драйвер: \(execResult.errText ?? "")"
            )
        }

        // Wait up to ~3.6s for coreaudiod to respawn and register com.amraudio.hires-bridge
        let installedURL = URL(fileURLWithPath: Self.installedDriverPath, isDirectory: true)
        for _ in 0..<24 {
            invalidateBridgeLookupCache()
            let loadedID = findInstalledAMRBridgeDeviceID()
            if loadedID != nil {
                if let bundledInfo, let diskInfo = Self.readDriverVersionInfo(at: installedURL) {
                    if !Self.isDriverUpdateRequired(installed: diskInfo, bundled: bundledInfo) {
                        break
                    }
                } else if bundledInfo == nil {
                    break
                }
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }

        invalidateBridgeLookupCache()
        let loaded = isBridgeLoadedInCoreAudio
        await AudioEngineController.shared.recoverAfterCoreAudioDaemonRestart()

        if loaded {
            return .succeeded
        }
        return .failed(
            isEn
                ? "Driver copied to /Library/Audio/Plug-Ins/HAL, but CoreAudio has not loaded it yet. Click 'Activate in CoreAudio…' to retry."
                : "Драйвер скопирован в /Library/Audio/Plug-Ins/HAL, но CoreAudio ещё не зарегистрировал устройство. Нажмите «Активировать в CoreAudio…»."
        )
    }

    @MainActor
    public func uninstallDriverWithAdminPrompt() async -> DriverActionOutcome {
        let canBegin: Bool = lock.withLock {
            guard currentOperationInternal == .idle else { return false }
            currentOperationInternal = .uninstalling
            return true
        }
        guard canBegin else { return .cancelled }
        defer {
            lock.withLock { currentOperationInternal = .idle }
        }

        let isEn = AMRLocalization.isEnglish
        disengageFromHogDSP()

        let dstQuoted = Self.shellSingleQuoted(Self.installedDriverPath)
        let shellCmd = [
            "rm -rf \(dstQuoted)",
            "(launchctl kickstart -kp system/com.apple.audio.coreaudiod || killall coreaudiod)"
        ].joined(separator: " && ")

        let escapedForAppleScript = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let scriptSource = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"

        let execResult: (ok: Bool, errText: String?) = await Task.detached(priority: .userInitiated) {
            var errDict: NSDictionary?
            let appleScript = NSAppleScript(source: scriptSource)
            let desc = appleScript?.executeAndReturnError(&errDict)
            if desc != nil && errDict == nil {
                return (true, nil)
            }
            let errNum = (errDict?[NSAppleScript.errorNumber] as? Int) ?? 0
            if errNum == -128 {
                return (false, "cancelled")
            }
            let msg = (errDict?[NSAppleScript.errorMessage] as? String) ?? "OSStatus \(errNum)"
            return (false, msg)
        }.value

        if !execResult.ok {
            if execResult.errText == "cancelled" {
                return .cancelled
            }
            return .failed(
                isEn
                    ? "Failed to remove Hi-Res driver: \(execResult.errText ?? "")"
                    : "Не удалось удалить Hi-Res драйвер: \(execResult.errText ?? "")"
            )
        }

        for _ in 0..<20 {
            invalidateBridgeLookupCache()
            if !isDriverInstalledOnDisk && findInstalledAMRBridgeDeviceID() == nil {
                break
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        invalidateBridgeLookupCache()
        await AudioEngineController.shared.recoverAfterCoreAudioDaemonRestart()
        return .succeeded
    }

    // MARK: - Testing Hooks

    internal func configureSimulatedBridgeForTesting(
        deviceID: AudioDeviceID?,
        rates: [Double] = [],
        engagedSampleRateHz: Double? = nil,
        operation: HiResBridgeOperation = .idle
    ) {
        lock.withLock {
            simulatedBridgeDeviceIDForTesting = deviceID
            simulatedBridgeRatesForTesting = rates
            simulatedBridgeEngagedRateForTesting = engagedSampleRateHz
            currentOperationInternal = operation
            cachedVirtualHostSnapshot = nil
            cachedAMRBridgeLookup = nil
        }
    }
}
