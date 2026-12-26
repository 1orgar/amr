//
//  CoreAudioDeviceManager.swift
//  AMRMac
//
//  CoreAudio Hardware Device Management & Bit-Perfect Sample Rate Control
//  Inspired by Choritsu (jcongaku/apple-music-lossless-eq)
//

import Foundation
import CoreAudio

public struct DeviceDSPCapabilities: Sendable, Equatable {
    public let transportType: String
    public let isUSB: Bool
    public let maxBitDepth: Int
    public let supportsNOS: Bool
    public let supportsDSDDoP: Bool
    public let maxDSDRate: Int

    public init(
        transportType: String,
        isUSB: Bool,
        maxBitDepth: Int,
        supportsNOS: Bool,
        supportsDSDDoP: Bool,
        maxDSDRate: Int
    ) {
        self.transportType = transportType
        self.isUSB = isUSB
        self.maxBitDepth = maxBitDepth
        self.supportsNOS = supportsNOS
        self.supportsDSDDoP = supportsDSDDoP
        self.maxDSDRate = maxDSDRate
    }
}

public struct AudioOutputDevice: Identifiable, Hashable, Sendable {
    public let id: AudioDeviceID
    public let uid: String
    public let name: String
    public let iconName: String
    public let currentSampleRate: Double
    public let availableSampleRates: [Double]
    public let isDefault: Bool
    public let transportType: String
    public let isUSB: Bool
    public let maxBitDepth: Int
    public let supportsNOS: Bool
    public let supportsDSDDoP: Bool
    public let maxDSDRate: Int

    public init(
        id: AudioDeviceID,
        uid: String,
        name: String,
        iconName: String,
        currentSampleRate: Double,
        availableSampleRates: [Double],
        isDefault: Bool,
        transportType: String = "unknown",
        isUSB: Bool = false,
        maxBitDepth: Int = 24,
        supportsNOS: Bool = false,
        supportsDSDDoP: Bool = false,
        maxDSDRate: Int = 0
    ) {
        self.id = id
        self.uid = uid
        self.name = name
        self.iconName = iconName
        self.currentSampleRate = currentSampleRate
        self.availableSampleRates = availableSampleRates
        self.isDefault = isDefault
        self.transportType = transportType
        self.isUSB = isUSB
        self.maxBitDepth = maxBitDepth
        self.supportsNOS = supportsNOS
        self.supportsDSDDoP = supportsDSDDoP
        self.maxDSDRate = maxDSDRate
    }

    public var dictionary: [String: Any] {
        [
            "id": Int(id),
            "uid": uid,
            "name": name,
            "icon": iconName,
            "currentSampleRate": currentSampleRate,
            "availableSampleRates": availableSampleRates,
            "isDefault": isDefault,
            "transportType": transportType,
            "isUSB": isUSB,
            "maxBitDepth": maxBitDepth,
            "supportsNOS": supportsNOS,
            "supportsDSDDoP": supportsDSDDoP,
            "maxDSDRate": maxDSDRate
        ]
    }
}

public final class CoreAudioDeviceManager: @unchecked Sendable {
    public static let shared = CoreAudioDeviceManager()

    private let handlersLock = NSLock()
    private var _onDevicesChanged: (([AudioOutputDevice]) -> Void)?
    private var devicesChangedObservers: [String: ([AudioOutputDevice]) -> Void] = [:]
    private var _onSampleRateChanged: ((AudioDeviceID, Double) -> Void)?
    private var sampleRateChangedObservers: [String: (AudioDeviceID, Double) -> Void] = [:]

    public func addDevicesChangedObserver(id: String, handler: @escaping ([AudioOutputDevice]) -> Void) {
        handlersLock.lock()
        devicesChangedObservers[id] = handler
        handlersLock.unlock()
    }

    public func addSampleRateChangedObserver(id: String, handler: @escaping (AudioDeviceID, Double) -> Void) {
        handlersLock.lock()
        sampleRateChangedObservers[id] = handler
        handlersLock.unlock()
    }

    public var onDevicesChanged: (([AudioOutputDevice]) -> Void)? {
        get {
            handlersLock.lock()
            let primary = _onDevicesChanged
            let observers = Array(devicesChangedObservers.values)
            handlersLock.unlock()
            guard primary != nil || !observers.isEmpty else { return nil }
            return { devices in
                primary?(devices)
                for observer in observers {
                    observer(devices)
                }
            }
        }
        set {
            handlersLock.lock()
            _onDevicesChanged = newValue
            handlersLock.unlock()
        }
    }

    public var onSampleRateChanged: ((AudioDeviceID, Double) -> Void)? {
        get {
            handlersLock.lock()
            let primary = _onSampleRateChanged
            let observers = Array(sampleRateChangedObservers.values)
            handlersLock.unlock()
            guard primary != nil || !observers.isEmpty else { return nil }
            return { deviceID, rate in
                primary?(deviceID, rate)
                for observer in observers {
                    observer(deviceID, rate)
                }
            }
        }
        set {
            handlersLock.lock()
            _onSampleRateChanged = newValue
            handlersLock.unlock()
        }
    }

    // MARK: - DAC Muting Guard Configuration & Telemetry

    private static let keyMutingGuardEnabled = "DACMutingGuardEnabled"
    private static let keyMutingGuardDurationMs = "DACMutingGuardDurationMs"
    public static let supportedMutingGuardDurationsMs: [Int] = [50, 100, 150, 250]

    internal let mutingGuardLock = NSLock()
    internal let mutingGuardQueue = DispatchQueue(label: "org.ksholokhov.amr.dacmutingguard", qos: .userInteractive)
    internal var unmuteWorkItem: DispatchWorkItem?
    internal var mutingGuardGeneration: UInt64 = 0
    internal var isMutingGuardEnabledInternal: Bool
    internal var mutingGuardDurationMsInternal: Int
    internal var isMutingGuardActiveInternal: Bool = false
    internal var mutingGuardActivationCountInternal: Int = 0
    internal var preGuardAppVolume: Int?
    internal var pendingAsyncVolumeRestoreTarget: Int?
    internal var preGuardWasDucked: Bool = false
    internal var preGuardUnduckedVolume: Int?
    internal var hardwareMutedDeviceID: AudioDeviceID?
    internal var hardwareMutedElements: [AudioObjectPropertyElement] = []
    internal var didAcquireTransportHoldForGuard: Bool = false
    internal var didSuspendPassiveTapForGuard: Bool = false
    internal var pendingGuardBitDepth: Int?
    internal var allowLiveSoftwareMuteInTesting: Bool = false

    public enum FormatSwitchStrategy: Equatable {
        case none
        case nominalRateOnly
        case physicalStreamFormatAtomicFirst
    }

    public static func resolveFormatSwitchPlan(
        needsRateSwitch: Bool,
        needsBitDepthSwitch: Bool
    ) -> FormatSwitchStrategy {
        if !needsRateSwitch && !needsBitDepthSwitch {
            return .none
        }
        if needsBitDepthSwitch {
            return .physicalStreamFormatAtomicFirst
        }
        return .nominalRateOnly
    }

    public static func baseClockGridHz(for sampleRate: Double) -> Int? {
        guard sampleRate >= 44_000.0 else { return nil }
        let rounded = Int(sampleRate.rounded())
        if rounded % 44_100 == 0 {
            return 44_100
        }
        if rounded % 48_000 == 0 {
            return 48_000
        }
        let ratio44 = sampleRate / 44_100.0
        if abs(ratio44 - ratio44.rounded()) < 0.005 {
            return 44_100
        }
        let ratio48 = sampleRate / 48_000.0
        if abs(ratio48 - ratio48.rounded()) < 0.005 {
            return 48_000
        }
        return nil
    }

    public static func isCrossClockGridSwitch(fromRate: Double, toRate: Double) -> Bool {
        guard let g1 = baseClockGridHz(for: fromRate),
              let g2 = baseClockGridHz(for: toRate) else {
            return false
        }
        return g1 != g2
    }

    /// Pre-guard Music.app volume preserved for UI status snapshots while DAC Muting Guard temporarily zeroes digital output.
    public var savedPreGuardVolumeForUI: Int? {
        mutingGuardLock.lock()
        defer { mutingGuardLock.unlock() }
        guard isMutingGuardActiveInternal || pendingAsyncVolumeRestoreTarget != nil else {
            return nil
        }
        return preGuardAppVolume ?? pendingAsyncVolumeRestoreTarget
    }

    /// Whether DAC Muting Guard (click-free relay switching) is enabled in app configuration.
    public var isMutingGuardEnabled: Bool {
        get {
            mutingGuardLock.lock()
            defer { mutingGuardLock.unlock() }
            return isMutingGuardEnabledInternal
        }
        set {
            mutingGuardLock.lock()
            let changed = (isMutingGuardEnabledInternal != newValue)
            isMutingGuardEnabledInternal = newValue
            AppStorageProvider.shared.set(newValue, forKey: Self.keyMutingGuardEnabled)
            mutingGuardLock.unlock()
            if changed {
                NSLog("[CoreAudioDeviceManager] 🔇 DAC Muting Guard is now: %@", newValue ? "ON (\(mutingGuardDurationMs) ms)" : "OFF")
            }
        }
    }

    /// Silence pre-pause / relay settling duration in milliseconds (30...500 ms, default 100 ms).
    public var mutingGuardDurationMs: Int {
        get {
            mutingGuardLock.lock()
            defer { mutingGuardLock.unlock() }
            return mutingGuardDurationMsInternal
        }
        set {
            let clamped = max(30, min(500, newValue))
            mutingGuardLock.lock()
            let changed = (mutingGuardDurationMsInternal != clamped)
            mutingGuardDurationMsInternal = clamped
            AppStorageProvider.shared.set(clamped, forKey: Self.keyMutingGuardDurationMs)
            mutingGuardLock.unlock()
            if changed {
                NSLog("[CoreAudioDeviceManager] ⏱️ DAC Muting Guard duration set to: %d ms", clamped)
            }
        }
    }

    /// True while DAC Muting Guard is actively holding digital silence during a sample-rate switch.
    public var isMutingGuardActive: Bool {
        mutingGuardLock.lock()
        defer { mutingGuardLock.unlock() }
        return isMutingGuardActiveInternal
    }

    /// Total number of times DAC Muting Guard has engaged during this session.
    public var mutingGuardActivationCount: Int {
        mutingGuardLock.lock()
        defer { mutingGuardLock.unlock() }
        return mutingGuardActivationCountInternal
    }

    internal let listenerLock = NSLock()
    internal let halNotifyQueue = DispatchQueue(label: "org.ksholokhov.amr.coreaudio.notify", qos: .utility)
    internal let halWorkerQueue = DispatchQueue(label: "org.ksholokhov.amr.coreaudio.worker", qos: .utility)
    internal var defaultDeviceListenerBlock: AudioObjectPropertyListenerBlock?
    internal var sampleRateListenerBlock: AudioObjectPropertyListenerBlock?
    internal var devicesListListenerBlock: AudioObjectPropertyListenerBlock?
    internal var monitoredDeviceID: AudioDeviceID?
    internal var _lastKnownDefaultOutputID: AudioDeviceID = 0
    internal var _lastKnownDevicesSignature: String = ""
    internal var _lastKnownBridgeLoaded: Bool = false

    internal struct CachedOutputDevicesSnapshot {
        let devices: [AudioOutputDevice]
        let activeDSPID: AudioDeviceID
        let savedPreBridgeUID: String
        let timestampMono: Double
    }
    internal let outputDevicesCacheLock = NSLock()
    internal var _cachedOutputDevicesSnapshot: CachedOutputDevicesSnapshot?

    public func invalidateOutputDevicesCache() {
        outputDevicesCacheLock.withLock {
            _cachedOutputDevicesSnapshot = nil
        }
    }

    internal var lastKnownDefaultOutputID: AudioDeviceID {
        get { listenerLock.withLock { _lastKnownDefaultOutputID } }
        set { listenerLock.withLock { _lastKnownDefaultOutputID = newValue } }
    }

    private init() {
        HALDeviceManager.ensureDetachedHALRunLoop()
        if AppStorageProvider.shared.object(forKey: Self.keyMutingGuardEnabled) == nil {
            self.isMutingGuardEnabledInternal = true
        } else {
            self.isMutingGuardEnabledInternal = AppStorageProvider.shared.bool(forKey: Self.keyMutingGuardEnabled)
        }
        let savedMs = AppStorageProvider.shared.integer(forKey: Self.keyMutingGuardDurationMs)
        self.mutingGuardDurationMsInternal = (savedMs >= 30 && savedMs <= 500) ? savedMs : 100
        setupHardwareListeners()
    }

    deinit {
        removeHardwareListeners()
    }

    // MARK: - Device Enumeration

    public func getOutputDevices() -> [AudioOutputDevice] {
        let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9
        let activeDSPID = AudioEngineController.shared.activeHardwareOutputDeviceID
        let savedPreBridgeUID = AMRHiResBridgeManager.shared.savedPreBridgeOutputUID
        let reconfigInFlight = AudioEngineController.shared.isHardwareReconfigurationInFlight

        if let cached = outputDevicesCacheLock.withLock({ _cachedOutputDevicesSnapshot }),
           !cached.devices.isEmpty {
            // Never block @MainActor / WebSocket status threads on CoreAudio's per-device HAL mutex
            // while HALDeviceManager is inside a ~600 ms USB UAC2 PLL format renegotiation!
            if reconfigInFlight {
                return cached.devices
            }
            if !PlaybackRouter.shared.isTestingEnvironment,
               (nowMono - cached.timestampMono) <= 0.75,
               cached.activeDSPID == activeDSPID,
               cached.savedPreBridgeUID == savedPreBridgeUID {
                return cached.devices
            }
        }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else {
            return []
        }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceIDs) == noErr else {
            return []
        }

        let rawDefaultID = getDefaultOutputDeviceID()
        let rawDefaultIsBridge: Bool = {
            guard let dID = rawDefaultID, dID != 0 else { return false }
            let dUID = stringProperty(objectID: dID, selector: kAudioDevicePropertyDeviceUID) ?? ""
            let dName = stringProperty(objectID: dID, selector: kAudioObjectPropertyName) ?? ""
            return AMRHiResBridgeManager.isInternalBridgeDevice(uid: dUID, name: dName)
        }()

        var mapped: [AudioOutputDevice] = deviceIDs
            .filter { hasOutputStreams(deviceID: $0) }
            .compactMap { deviceID in
                let name = stringProperty(objectID: deviceID, selector: kAudioObjectPropertyName)
                    ?? AMRLocalization.tr("Audio Device", "Аудиоустройство")
                let uid = stringProperty(objectID: deviceID, selector: kAudioDevicePropertyDeviceUID) ?? "\(deviceID)"
                if name.contains("AMR Tap Aggregate")
                    || uid.contains("AMR-Tap-Aggregate")
                    || AMRHiResBridgeManager.isInternalBridgeDevice(uid: uid, name: name) {
                    return nil
                }
                let sampleRate = doubleProperty(objectID: deviceID, selector: kAudioDevicePropertyNominalSampleRate) ?? 44100.0
                let availableRates = availableSampleRates(deviceID: deviceID)
                let icon = transportIconName(deviceID: deviceID)
                let rawTransport = uint32Property(objectID: deviceID, selector: kAudioDevicePropertyTransportType)
                let streamCaps = outputStreamCapabilities(deviceID: deviceID)
                let dspCaps = Self.evaluateDSPCapabilities(
                    rawTransport: rawTransport,
                    name: name,
                    uid: uid,
                    availableRates: availableRates,
                    maxBitDepth: streamCaps.maxBitDepth,
                    hasStereoOutput: streamCaps.hasStereoOutput,
                    hasBitTransparentInteger: streamCaps.hasBitTransparentInteger
                )

                return AudioOutputDevice(
                    id: deviceID,
                    uid: uid,
                    name: name,
                    iconName: icon,
                    currentSampleRate: sampleRate,
                    availableSampleRates: availableRates,
                    isDefault: (deviceID == rawDefaultID),
                    transportType: dspCaps.transportType,
                    isUSB: dspCaps.isUSB,
                    maxBitDepth: dspCaps.maxBitDepth,
                    supportsNOS: dspCaps.supportsNOS,
                    supportsDSDDoP: dspCaps.supportsDSDDoP,
                    maxDSDRate: dspCaps.maxDSDRate
                )
            }

        if rawDefaultIsBridge && !mapped.isEmpty && !mapped.contains(where: { $0.isDefault }) {
            let savedPreBridgeUID = AMRHiResBridgeManager.shared.savedPreBridgeOutputUID
            let fallbackIdx = mapped.firstIndex(where: { activeDSPID != 0 && $0.id == activeDSPID })
                ?? (!savedPreBridgeUID.isEmpty ? mapped.firstIndex(where: { $0.uid == savedPreBridgeUID }) : nil)
                ?? mapped.firstIndex(where: { $0.transportType == "builtin" })
                ?? 0
            let chosen = mapped[fallbackIdx]
            mapped[fallbackIdx] = AudioOutputDevice(
                id: chosen.id,
                uid: chosen.uid,
                name: chosen.name,
                iconName: chosen.iconName,
                currentSampleRate: chosen.currentSampleRate,
                availableSampleRates: chosen.availableSampleRates,
                isDefault: true,
                transportType: chosen.transportType,
                isUSB: chosen.isUSB,
                maxBitDepth: chosen.maxBitDepth,
                supportsNOS: chosen.supportsNOS,
                supportsDSDDoP: chosen.supportsDSDDoP,
                maxDSDRate: chosen.maxDSDRate
            )
        }

        outputDevicesCacheLock.withLock {
            _cachedOutputDevicesSnapshot = CachedOutputDevicesSnapshot(
                devices: mapped,
                activeDSPID: activeDSPID,
                savedPreBridgeUID: savedPreBridgeUID,
                timestampMono: nowMono
            )
        }

        return mapped
    }

    public func getDefaultOutputDevice() -> AudioOutputDevice? {
        guard let defaultID = getDefaultOutputDeviceID() else { return nil }
        let devices = getOutputDevices()
        return devices.first { $0.id == defaultID } ?? devices.first { $0.isDefault }
    }

    public func getDefaultOutputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        guard status == noErr, deviceID != 0 else { return nil }
        return deviceID
    }

    public func setDefaultOutputDevice(id: AudioDeviceID) -> Bool {
        if AppStorageProvider.isRunningUnderXCTest {
            guard id != 0 else { return false }
            invalidateOutputDevicesCache()
            return true
        }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var newID = id
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, size, &newID)
        if status == noErr {
            invalidateOutputDevicesCache()
            halWorkerQueue.async { [weak self] in
                self?.updateSampleRateMonitoring(for: id)
            }
            return true
        }
        return false
    }

    // MARK: - Sample Rate Control

    public func availableSampleRates(deviceID: AudioDeviceID) -> [Double] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyAvailableNominalSampleRates,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        guard AudioObjectHasProperty(deviceID, &address) else { return [] }

        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr else { return [] }

        let count = Int(size) / MemoryLayout<AudioValueRange>.size
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: count)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &ranges) == noErr else { return [] }

        let standardRates: [Double] = [
            44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000, 705600, 768000
        ]
        var rates = Set<Double>()
        for range in ranges {
            if range.mMinimum == range.mMaximum {
                rates.insert(range.mMinimum)
            } else {
                for rate in standardRates where rate >= (range.mMinimum - 0.5) && rate <= (range.mMaximum + 0.5) {
                    rates.insert(rate)
                }
            }
        }
        return rates.sorted()
    }

    public func nearestSupportedSampleRate(_ desired: Double, deviceID: AudioDeviceID) -> Double? {
        let available = availableSampleRates(deviceID: deviceID)
        guard !available.isEmpty else { return desired }

        // Exact match within 0.5 Hz
        if let exact = available.first(where: { abs($0 - desired) < 0.5 }) {
            return exact
        }

        // If user or stream requests high-res rates (>= 176.4k), allow direct attempt
        if desired >= 176400.0 {
            return desired
        }

        // Integer multiple match (e.g. 44.1k track on DAC supporting 88.2k or 176.4k, or vice versa)
        let exactOrMultiple = available.min(by: { abs($0 - desired) < abs($1 - desired) })
        return exactOrMultiple
    }

    @discardableResult
    public func setSampleRate(_ sampleRate: Double, for deviceID: AudioDeviceID? = nil) -> Bool {
        return setFormat(sampleRate: sampleRate, bitDepth: nil, for: deviceID)
    }

    @discardableResult
    public func setFormat(sampleRate: Double, bitDepth: Int? = nil, for deviceID: AudioDeviceID? = nil) -> Bool {
        // Если активен гибридный DSP-конвейер (SDM DoP / HQ NOS PCM), физический ЦАП управляется исключительно
        // через HALDeviceManager в Non-Mixable Integer / Hog Mode — защищаем его от сброса частоты внешними вызовами.
        let dspReconfigInFlight = AudioEngineController.shared.isHardwareReconfigurationInFlight
            && AudioEngineController.shared.currentConfigurationSnapshot().mode != .bitPerfectPassthrough
            && !DLNADiscoveryManager.shared.hasActiveRenderer
        if AudioEngineController.shared.isActiveOrStartingDSPPipelineHook || dspReconfigInFlight {
            let activeDSPDevice = AudioEngineController.shared.activeOrPendingHardwareOutputDeviceID
            if dspReconfigInFlight || (activeDSPDevice != 0 && (deviceID == nil || deviceID == activeDSPDevice)) {
                // Перенаправляем в активный DSP только автоматические обновления частоты входного трека Music.app
                // для системного выхода по умолчанию (`deviceID == nil`, диапазон `44.1 .. 192.0 кГц`).
                // Прямые вызовы для конкретного физического ID захваченного ЦАП (`deviceID == activeDSPDevice`)
                // или частоты несущей DSP (`> 192 кГц`: `352.8 / 384 / 705.6 / 768 кГц`) никогда не должны
                // перезаписывать `AMRHiResBridge` и `AudioEngineController._sourceSampleRateHz`!
                if deviceID == nil && sampleRate >= 44_100.0 && sampleRate <= 192_000.0 {
                    let effectiveTapRate = AudioProcessTapService.shared.resolveEffectiveTapSampleRate(
                        forRequestedRate: Int(sampleRate.rounded())
                    )
                    BitPerfectLogMonitor.routeFormatSwitchToActiveDSP(
                        effectiveTapRate: effectiveTapRate,
                        bitDepth: bitDepth,
                        dlnaActive: DLNADiscoveryManager.shared.hasActiveRenderer
                    )
                } else {
                    NSLog(
                        "[CoreAudioDeviceManager] 🛡 Ignored external setFormat(%.1f kHz, dev=%u) while DSP engine owns physical DAC %u",
                        sampleRate / 1_000.0,
                        deviceID ?? 0,
                        activeDSPDevice
                    )
                }
                return true
            }
        }

        guard let targetID = deviceID ?? getDefaultOutputDeviceID() else { return false }
        guard let targetRate = nearestSupportedSampleRate(sampleRate, deviceID: targetID) else { return false }

        let currentRate = doubleProperty(objectID: targetID, selector: kAudioDevicePropertyNominalSampleRate) ?? 0

        let defaultDevID = getDefaultOutputDeviceID()
        let isTargetingDefaultOutput = (deviceID == nil) || (targetID == defaultDevID)

        // If rate is already identical and bit depth does not require modification, skip CoreAudio calls
        let needsRateSwitch = abs(currentRate - targetRate) >= 0.5
        let needsBitDepthSwitch = (bitDepth != nil) && !isCurrentBitDepth(UInt32(bitDepth!), deviceID: targetID, sampleRate: targetRate)
        if !needsRateSwitch && !needsBitDepthSwitch {
            if !AppStorageProvider.isRunningUnderXCTest,
               !isMutingGuardActive,
               isExternalHardwareDAC(deviceID: targetID),
               isHardwareMuted(for: targetID) {
                let isUserOrRendererMuted = PlaybackStateStore.shared.withLock({ PlaybackStateStore.shared.isDLNAMuted })
                    || DLNADiscoveryManager.shared.isRendererMuted
                if !isUserOrRendererMuted {
                    _ = setHardwareMute(false, for: targetID)
                    NSLog(
                        "[CoreAudioDeviceManager] 🔊 Cleared residual hardware mute on external DAC %u (%.1f kHz)",
                        targetID,
                        targetRate / 1000.0
                    )
                }
            }
            if isTargetingDefaultOutput && RoomAcousticService.shared.isLocalPassthroughEQActive {
                RoomAcousticService.shared.notifyLocalOutputFormatChanged(sampleRateHz: targetRate)
            }
            return true
        }

        if AppStorageProvider.isRunningUnderXCTest {
            return true
        }

        let isExternalDAC = isExternalHardwareDAC(deviceID: targetID)
        let isCrossGrid = Self.isCrossClockGridSwitch(fromRate: currentRate, toRate: targetRate)
        let isLiveCrossGridExternalDACSwitch = isExternalDAC
            && needsRateSwitch
            && isCrossGrid
            && isDeviceActivelyRunningOutput(deviceID: targetID)
        let useMutingGuard = (isMutingGuardEnabled && (needsRateSwitch || needsBitDepthSwitch))
            || isLiveCrossGridExternalDACSwitch
        let guardMs = mutingGuardDurationMs

        var guardGeneration: UInt64 = 0
        if useMutingGuard {
            guardGeneration = engageMutingGuardPreSwitch(
                deviceID: targetID,
                durationMs: guardMs,
                fromRate: currentRate,
                toRate: targetRate,
                isExternalDAC: isExternalDAC,
                isCrossGrid: isCrossGrid,
                needsRateSwitch: needsRateSwitch,
                isTargetingDefaultOutput: isTargetingDefaultOutput,
                didSuspendPassiveTap: false,
                targetBitDepth: bitDepth
            )
        }

        // Detach the unmuted passive `CATapDescription` + `AMR Tap Aggregate` STRICTLY AFTER `engageMutingGuardPreSwitch`
        // has muted the DAC (`kAudioDevicePropertyMute` / `soundVolume = 0`), held `Music.app`, and drained `0x000000`
        // zeros into `AppleUSBAudioEngine` — preventing the audible click from tearing `HALS_MultiTap` off a live 100%-volume stream!
        let didSuspendPassiveTap = (isTargetingDefaultOutput && needsRateSwitch)
            ? AudioProcessTapService.shared.suspendPassiveTapForOutputRateSwitchSync(
                targetSampleRate: Int(targetRate.rounded()),
                targetBitDepth: bitDepth
            )
            : false
        if useMutingGuard && didSuspendPassiveTap {
            recordSuspendedPassiveTapForMutingGuard(generation: guardGeneration)
        }

        let switchPlan = Self.resolveFormatSwitchPlan(
            needsRateSwitch: needsRateSwitch,
            needsBitDepthSwitch: needsBitDepthSwitch
        )

        var rateChanged = false
        var bitsChanged = false
        var effectiveAppliedRate = currentRate > 0 ? currentRate : targetRate

        switch switchPlan {
        case .none:
            break

        case .physicalStreamFormatAtomicFirst:
            // Set kAudioStreamPropertyPhysicalFormat (both sampleRate and bitDepth) in ONE atomic CoreAudio HAL call
            // to avoid back-to-back UAC2 Alternate Interface + Clock Source double resets!
            if let targetBits = bitDepth, targetBits > 0 {
                bitsChanged = setStreamBitDepth(UInt32(targetBits), sampleRate: targetRate, deviceID: targetID)
            }
            if bitsChanged && needsRateSwitch {
                if waitForDeviceNominalRateCommit(deviceID: targetID, expectedRate: targetRate, timeoutMs: 24) {
                    rateChanged = true
                    effectiveAppliedRate = targetRate
                } else {
                    let applied = applyDeviceNominalSampleRate(targetRate, currentRate: currentRate, deviceID: targetID)
                    rateChanged = applied.changed
                    effectiveAppliedRate = applied.effectiveRate
                }
            } else if needsRateSwitch {
                let applied = applyDeviceNominalSampleRate(targetRate, currentRate: currentRate, deviceID: targetID)
                rateChanged = applied.changed
                effectiveAppliedRate = applied.effectiveRate
                if let targetBits = bitDepth, targetBits > 0, rateChanged, abs(effectiveAppliedRate - targetRate) >= 0.5 {
                    bitsChanged = setStreamBitDepth(UInt32(targetBits), sampleRate: effectiveAppliedRate, deviceID: targetID)
                }
            }

        case .nominalRateOnly:
            // Bit depth already matches at the target format (e.g. 88.2 kHz 24-bit -> 48.0 kHz 24-bit):
            // issue a SINGLE kAudioDevicePropertyNominalSampleRate transaction without firing a redundant
            // kAudioStreamPropertyPhysicalFormat reset 50 us later while AppleUSBAudioEngine is mid-commit!
            let applied = applyDeviceNominalSampleRate(targetRate, currentRate: currentRate, deviceID: targetID)
            rateChanged = applied.changed
            effectiveAppliedRate = applied.effectiveRate
            if rateChanged {
                _ = waitForDeviceNominalRateCommit(deviceID: targetID, expectedRate: effectiveAppliedRate, timeoutMs: 24)
                if let targetBits = bitDepth, targetBits > 0, !Thread.isMainThread,
                   !isCurrentBitDepth(UInt32(targetBits), deviceID: targetID, sampleRate: effectiveAppliedRate) {
                    bitsChanged = setStreamBitDepth(UInt32(targetBits), sampleRate: effectiveAppliedRate, deviceID: targetID)
                }
            }
        }

        if isTargetingDefaultOutput {
            AMRHiResBridgeManager.shared.isolateSystemAlertChimesFromExternalDAC(dacDeviceID: targetID)
            if RoomAcousticService.shared.isLocalPassthroughEQActive {
                RoomAcousticService.shared.notifyLocalOutputFormatChanged(sampleRateHz: effectiveAppliedRate)
            }
        }

        if useMutingGuard {
            scheduleMutingGuardPostSwitchRelease(
                deviceID: targetID,
                durationMs: guardMs,
                targetRate: effectiveAppliedRate,
                generation: guardGeneration,
                isExternalDAC: isExternalDAC,
                isCrossGrid: isCrossGrid
            )
        } else if didSuspendPassiveTap {
            AudioProcessTapService.shared.resumePassiveTapAfterOutputRateSwitchSync(
                settledSampleRate: Int(effectiveAppliedRate.rounded()),
                settledBitDepth: bitDepth
            )
        }

        if rateChanged || bitsChanged {
            invalidateOutputDevicesCache()
            let bitDepthStr = bitDepth != nil ? ", \(bitDepth!)-bit" : ""
            let guardTag = useMutingGuard ? " [🔇 DAC Muting Guard \(guardMs)ms]" : ""
            NSLog("[CoreAudioDeviceManager] ✅ Switched device %u format: %.1f kHz%@ (was %.1f kHz)%@",
                  targetID, effectiveAppliedRate / 1000.0, bitDepthStr, currentRate / 1000.0, guardTag)
        }
        return (!needsRateSwitch || rateChanged) && (!needsBitDepthSwitch || bitsChanged)
    }
}
