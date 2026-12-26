//
//  CoreAudioDeviceManagerTests.swift
//  AMRMacTests
//

import XCTest
import CoreAudio
import CoreAudio.AudioServerPlugIn
import CryptoKit
import Darwin
@testable import AMRMac

private nonisolated(unsafe) var gLastRequestedChangeAction: UInt64 = 0
private nonisolated(unsafe) var gRequestedChangeCount: Int = 0
private nonisolated(unsafe) var gPropertiesChangedCount: Int = 0

private func mockHostPropertiesChanged(
    _ inHost: AudioServerPlugInHostRef,
    _ inObjectID: AudioObjectID,
    _ inNumberAddresses: UInt32,
    _ inAddresses: UnsafePointer<AudioObjectPropertyAddress>
) -> OSStatus {
    gPropertiesChangedCount += Int(inNumberAddresses)
    return noErr
}

private func mockHostCopyFromStorage(
    _ inHost: AudioServerPlugInHostRef,
    _ inKey: CFString,
    _ outData: UnsafeMutablePointer<Unmanaged<CFPropertyList>?>
) -> OSStatus {
    return kAudioHardwareUnknownPropertyError
}

private func mockHostWriteToStorage(
    _ inHost: AudioServerPlugInHostRef,
    _ inKey: CFString,
    _ inData: CFPropertyList
) -> OSStatus {
    return noErr
}

private func mockHostDeleteFromStorage(
    _ inHost: AudioServerPlugInHostRef,
    _ inKey: CFString
) -> OSStatus {
    return noErr
}

private func mockHostRequestDeviceConfigurationChange(
    _ inHost: AudioServerPlugInHostRef,
    _ inDeviceObjectID: AudioObjectID,
    _ inChangeAction: UInt64,
    _ inChangeInfo: UnsafeMutableRawPointer?
) -> OSStatus {
    gRequestedChangeCount += 1
    gLastRequestedChangeAction = inChangeAction
    return noErr
}

final class CoreAudioDeviceManagerTests: XCTestCase {

    func testSharedInstanceInitialization() {
        let manager = CoreAudioDeviceManager.shared
        XCTAssertNotNil(manager)
    }

    func testGetOutputDevicesReturnsValidArray() {
        let manager = CoreAudioDeviceManager.shared
        let devices = manager.getOutputDevices()

        // macOS systems will always have at least 1 audio device (e.g., MacBook speakers, headphones, or virtual)
        XCTAssertFalse(devices.isEmpty, "macOS system should enumerate at least one output device")

        for dev in devices {
            XCTAssertFalse(dev.name.isEmpty, "Device name must not be empty")
            XCTAssertFalse(dev.uid.isEmpty, "Device UID must not be empty")
            XCTAssertTrue(dev.currentSampleRate > 0, "Current sample rate must be positive: \(dev.currentSampleRate)")
            XCTAssertFalse(dev.iconName.isEmpty, "Icon name must be non-empty")
        }
    }

    func testDefaultOutputDeviceDetection() {
        let manager = CoreAudioDeviceManager.shared
        let defaultID = manager.getDefaultOutputDeviceID()
        XCTAssertNotNil(defaultID, "System must report a default output device ID")

        let devices = manager.getOutputDevices()
        let defaultDevices = devices.filter { $0.isDefault }
        XCTAssertEqual(defaultDevices.count, 1, "Exactly one audio output device should be flagged as default")
    }

    func testTransportIconFallback() {
        let manager = CoreAudioDeviceManager.shared
        // For an invalid device ID 0, it should safely return default speaker icon
        let icon = manager.transportIconName(deviceID: 0)
        XCTAssertEqual(icon, "speaker.wave.2.fill")
    }

    func testNearestSupportedSampleRateExactOrFallback() {
        let manager = CoreAudioDeviceManager.shared
        guard let defaultID = manager.getDefaultOutputDeviceID() else { return }

        // Test high-res passthrough / fallback
        let targetRate = 96000.0
        let nearest = manager.nearestSupportedSampleRate(targetRate, deviceID: defaultID)
        XCTAssertNotNil(nearest)
        XCTAssertTrue(nearest! > 0)
    }

    func testSetFormatWithCurrentRateSucceedsImmediately() {
        let manager = CoreAudioDeviceManager.shared
        guard let defaultDevice = manager.getDefaultOutputDevice() else { return }

        // Setting the already-active rate should return true immediately without altering hardware
        let result = manager.setFormat(sampleRate: defaultDevice.currentSampleRate, bitDepth: nil, for: defaultDevice.id)
        XCTAssertTrue(result)
    }

    func testAMRHiResBridgeCapabilitiesExclusionAnd192kHzTapRateResolution() {
        // 1. AMR Hi-Res Virtual Transport must NEVER be classified as an external USB DSP target DAC
        let caps = CoreAudioDeviceManager.evaluateDSPCapabilities(
            rawTransport: kAudioDeviceTransportTypeVirtual,
            name: AMRHiResBridgeManager.bridgeDeviceName,
            uid: AMRHiResBridgeManager.bridgeDeviceUID,
            availableRates: [44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000],
            maxBitDepth: 32,
            hasStereoOutput: true,
            hasBitTransparentInteger: true
        )
        XCTAssertEqual(caps.transportType, "virtual")
        XCTAssertFalse(caps.isUSB)
        XCTAssertFalse(caps.supportsNOS)
        XCTAssertFalse(caps.supportsDSDDoP)
        XCTAssertTrue(AMRHiResBridgeManager.isInternalBridgeDevice(
            uid: AMRHiResBridgeManager.bridgeDeviceUID,
            name: "Other"
        ))

        // 2. When simulated 44.1-384 kHz Hi-Res bridge is active, 176.4 kHz and 192 kHz resolve 1:1 with zero ÷2 downsampling
        AMRHiResBridgeManager.shared.configureSimulatedBridgeForTesting(
            deviceID: 9991,
            rates: [44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000]
        )
        defer {
            AMRHiResBridgeManager.shared.configureSimulatedBridgeForTesting(deviceID: nil, rates: [])
        }
        XCTAssertEqual(AudioProcessTapService.shared.resolveEffectiveTapSampleRate(forRequestedRate: 176_400), 176_400)
        XCTAssertEqual(AudioProcessTapService.shared.resolveEffectiveTapSampleRate(forRequestedRate: 192_000), 192_000)
        XCTAssertEqual(AudioProcessTapService.shared.resolveEffectiveTapSampleRate(forRequestedRate: 96_000), 96_000)
        XCTAssertEqual(AudioProcessTapService.shared.resolveEffectiveTapSampleRate(forRequestedRate: 44_100), 44_100)
    }

    func testAMRHiResBridgeDriverVTableSupports176k4And192kHzAndRealtimeClock() throws {
        // Compile or locate AMRHiResBridge Mach-O bundle in temporary test path so `swift test` succeeds standalone too
        let fm = FileManager.default
        let binaryPath: String
        if let bundled = AMRHiResBridgeManager.shared.locateBundledDriverURL() {
            binaryPath = bundled.appendingPathComponent("Contents/MacOS/AMRHiResBridge").path
        } else {
            let repoRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            let srcPath = repoRoot.appendingPathComponent("Sources/AMRHiResBridgeDriver/AMRHiResBridge.c").path
            let tmpOut = NSTemporaryDirectory() + "AMRHiResBridge_xctest_\(UUID().uuidString).so"
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            proc.arguments = [
                "clang", "-O2", "-bundle",
                "-framework", "CoreAudio",
                "-framework", "CoreFoundation",
                srcPath, "-o", tmpOut
            ]
            try proc.run()
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, 0)
            binaryPath = tmpOut
        }
        XCTAssertTrue(fm.fileExists(atPath: binaryPath))

        guard let handle = dlopen(binaryPath, RTLD_NOW | RTLD_LOCAL) else {
            XCTFail("dlopen failed for \(binaryPath)")
            return
        }
        defer { dlclose(handle) }

        typealias FactoryFn = @convention(c) (CFAllocator?, CFUUID?) -> UnsafeMutableRawPointer?
        guard let sym = dlsym(handle, "AMRHiResBridgeFactory") else {
            XCTFail("Missing AMRHiResBridgeFactory symbol")
            return
        }
        let factory = unsafeBitCast(sym, to: FactoryFn.self)
        let typeUUID = CFUUIDGetConstantUUIDWithBytes(
            nil,
            0x44, 0x3A, 0xBA, 0xB8, 0xE7, 0xB3, 0x49, 0x1A,
            0xB9, 0x85, 0xBE, 0xB9, 0x18, 0x70, 0x30, 0xDB
        )
        guard let rawDriverPtr = factory(kCFAllocatorDefault, typeUUID) else {
            XCTFail("Factory returned nil for kAudioServerPlugInTypeUUID")
            return
        }
        let driverRef = rawDriverPtr.assumingMemoryBound(to: UnsafeMutablePointer<AudioServerPlugInDriverInterface>?.self)
        guard let ifacePtr = driverRef.pointee else {
            XCTFail("Driver interface vtable is nil")
            return
        }
        let iface = ifacePtr.pointee

        var mockHost = AudioServerPlugInHostInterface(
            PropertiesChanged: mockHostPropertiesChanged,
            CopyFromStorage: mockHostCopyFromStorage,
            WriteToStorage: mockHostWriteToStorage,
            DeleteFromStorage: mockHostDeleteFromStorage,
            RequestDeviceConfigurationChange: mockHostRequestDeviceConfigurationChange
        )
        gRequestedChangeCount = 0
        gPropertiesChangedCount = 0

        let initStatus = withUnsafePointer(to: &mockHost) { hostPtr in
            iface.Initialize(driverRef, hostPtr)
        }
        XCTAssertEqual(initStatus, noErr)

        let deviceObjID: AudioObjectID = 2
        let streamObjID: AudioObjectID = 3

        // 1. Verify AvailableNominalSampleRates includes 44.1, 48, 88.2, 96, 176.4, 192, 352.8, 384 kHz
        var availAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyAvailableNominalSampleRates,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var availBytes: UInt32 = 0
        XCTAssertEqual(iface.GetPropertyDataSize(driverRef, deviceObjID, 0, &availAddr, 0, nil, &availBytes), noErr)
        let rangeCount = Int(availBytes) / MemoryLayout<AudioValueRange>.size
        XCTAssertEqual(rangeCount, 8)
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: rangeCount)
        var writtenBytes: UInt32 = 0
        XCTAssertEqual(iface.GetPropertyData(driverRef, deviceObjID, 0, &availAddr, 0, nil, availBytes, &writtenBytes, &ranges), noErr)
        let reportedRates = ranges.map { $0.mMinimum }
        XCTAssertEqual(reportedRates, [44100.0, 48000.0, 88200.0, 96000.0, 176400.0, 192000.0, 352800.0, 384000.0])

        // 2. Verify CanBeDefaultDevice = 1 for Output, 0 for Input, and CanBeDefaultSystemDevice = 0
        var defOutAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceCanBeDefaultDevice,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var defInAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceCanBeDefaultDevice,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var sysDefAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceCanBeDefaultSystemDevice,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var flagVal: UInt32 = 99
        let u32Sz = UInt32(MemoryLayout<UInt32>.size)
        XCTAssertEqual(iface.GetPropertyData(driverRef, deviceObjID, 0, &defOutAddr, 0, nil, u32Sz, &writtenBytes, &flagVal), noErr)
        XCTAssertEqual(flagVal, 1)
        XCTAssertEqual(iface.GetPropertyData(driverRef, deviceObjID, 0, &defInAddr, 0, nil, u32Sz, &writtenBytes, &flagVal), noErr)
        XCTAssertEqual(flagVal, 0)
        XCTAssertEqual(iface.GetPropertyData(driverRef, deviceObjID, 0, &sysDefAddr, 0, nil, u32Sz, &writtenBytes, &flagVal), noErr)
        XCTAssertEqual(flagVal, 0)

        // 3. Test dynamic switching to 176.4 kHz and 192 kHz + GetZeroTimeStamp clock seed bump
        XCTAssertEqual(iface.StartIO(driverRef, deviceObjID, 1), noErr)
        var sampleTime0: Float64 = -1
        var hostTime0: UInt64 = 0
        var seed0: UInt64 = 0
        XCTAssertEqual(iface.GetZeroTimeStamp(driverRef, deviceObjID, 1, &sampleTime0, &hostTime0, &seed0), noErr)
        XCTAssertGreaterThan(hostTime0, 0)

        var rateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyPhysicalFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        for targetHiRes in [176_400.0, 192_000.0] {
            let prevReqs = gRequestedChangeCount
            var reqRate: Float64 = targetHiRes
            let setSt = withUnsafePointer(to: &mockHost) { _ in
                iface.SetPropertyData(
                    driverRef,
                    deviceObjID,
                    0,
                    &rateAddr,
                    0,
                    nil,
                    UInt32(MemoryLayout<Float64>.size),
                    &reqRate
                )
            }
            XCTAssertEqual(setSt, noErr)
            XCTAssertEqual(gRequestedChangeCount, prevReqs + 1)

            let perfSt = withUnsafePointer(to: &mockHost) { _ in
                iface.PerformDeviceConfigurationChange(driverRef, deviceObjID, gLastRequestedChangeAction, nil)
            }
            XCTAssertEqual(perfSt, noErr)

            var activeRate: Float64 = 0
            XCTAssertEqual(
                iface.GetPropertyData(driverRef, deviceObjID, 0, &rateAddr, 0, nil, UInt32(MemoryLayout<Float64>.size), &writtenBytes, &activeRate),
                noErr
            )
            XCTAssertEqual(activeRate, targetHiRes, accuracy: 0.1)

            var streamASBD = AudioStreamBasicDescription()
            XCTAssertEqual(
                iface.GetPropertyData(driverRef, streamObjID, 0, &fmtAddr, 0, nil, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &writtenBytes, &streamASBD),
                noErr
            )
            XCTAssertEqual(streamASBD.mSampleRate, targetHiRes, accuracy: 0.1)
            XCTAssertEqual(streamASBD.mChannelsPerFrame, 2)
            XCTAssertEqual(streamASBD.mBitsPerChannel, 32)
        }

        var sampleTime1: Float64 = -1
        var hostTime1: UInt64 = 0
        var seed1: UInt64 = 0
        XCTAssertEqual(iface.GetZeroTimeStamp(driverRef, deviceObjID, 1, &sampleTime1, &hostTime1, &seed1), noErr)
        XCTAssertGreaterThan(seed1, seed0, "Clock seed must increment across sample-rate transitions")

        var willDo: DarwinBoolean = false
        var willDoInPlace: DarwinBoolean = false
        XCTAssertEqual(
            iface.WillDoIOOperation(driverRef, deviceObjID, 1, AudioServerPlugInIOOperation.writeMix.rawValue, &willDo, &willDoInPlace),
            noErr
        )
        XCTAssertTrue(willDo.boolValue)
        XCTAssertTrue(willDoInPlace.boolValue)
        XCTAssertEqual(iface.StopIO(driverRef, deviceObjID, 1), noErr)
        _ = iface.Release(UnsafeMutableRawPointer(driverRef))
    }

    @MainActor
    func testHiResBridgeUIStateMachineAndDisabledInstallButtonWhenInstalled() {
        let mgr = AMRHiResBridgeManager.shared
        defer {
            mgr.configureSimulatedBridgeForTesting(deviceID: nil, rates: [], engagedSampleRateHz: nil, operation: .idle)
        }

        // 1. Verify driver Info.plist version reader parses v1.0.1 (build 2)
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let srcPlistURL = repoRoot.appendingPathComponent("Sources/AMRHiResBridgeDriver/Info.plist")
        let tmpBundle = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("amr_ver_test_\(UUID().uuidString).driver/Contents", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpBundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpBundle.deletingLastPathComponent()) }
        try? FileManager.default.copyItem(at: srcPlistURL, to: tmpBundle.appendingPathComponent("Info.plist"))

        let verInfo = AMRHiResBridgeManager.readDriverVersionInfo(at: tmpBundle.deletingLastPathComponent())
        XCTAssertEqual(verInfo?.shortVersion, "1.0.1")
        XCTAssertEqual(verInfo?.buildNumber, 2)

        let settings = SettingsWindow.shared
        settings.selectTabForTesting(.dsp)

        // 2. Installing state -> both buttons locked, spinner visible
        mgr.configureSimulatedBridgeForTesting(deviceID: nil, operation: .installing)
        XCTAssertEqual(mgr.resolveUIState(), .installing)
        settings.refreshHiResBridgeControlsState()
        XCTAssertFalse(settings.dspHiResBridgeInstallButton.isEnabled)
        XCTAssertEqual(settings.dspHiResBridgeRemoveButton.isHidden, true)
        XCTAssertEqual(settings.dspHiResBridgeSpinner.isHidden, false)

        // 3. Installed & Ready (standby) -> Install button MUST be disabled ("✓ Installed / ✓ Установлен"), Uninstall visible & enabled
        mgr.configureSimulatedBridgeForTesting(
            deviceID: 999,
            rates: [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000],
            engagedSampleRateHz: nil,
            operation: .idle
        )
        XCTAssertEqual(mgr.resolveUIState(), .installedReady(version: "1.0.1"))
        settings.refreshHiResBridgeControlsState()
        XCTAssertFalse(settings.dspHiResBridgeInstallButton.isEnabled, "Install button must be locked when driver is already installed")
        XCTAssertTrue(settings.dspHiResBridgeInstallButton.title.contains("✓"))
        XCTAssertFalse(settings.dspHiResBridgeRemoveButton.isHidden)
        XCTAssertTrue(settings.dspHiResBridgeRemoveButton.isEnabled)
        XCTAssertTrue(settings.dspHiResBridgeSpinner.isHidden)

        // 4. Engaged in Hog Mode at 192.0 kHz -> Install button still locked, live 192.0 kHz rate displayed
        mgr.configureSimulatedBridgeForTesting(
            deviceID: 999,
            rates: [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000],
            engagedSampleRateHz: 192_000.0,
            operation: .idle
        )
        XCTAssertEqual(mgr.resolveUIState(), .engagedInHogMode(version: "1.0.1", sampleRateHz: 192_000.0))
        settings.refreshHiResBridgeControlsState()
        XCTAssertFalse(settings.dspHiResBridgeInstallButton.isEnabled)
        XCTAssertTrue(settings.dspHiResBridgeStatusLabel.stringValue.contains("192.0"))
    }

    func testDriverUpdateDetectionStrictlyFollowsSourceCodeSHA256() throws {
        let hashA = AMRHiResBridgeManager.baselineBuild2SourceSHA256
        let hashB = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"

        // 1. Identical C source SHA-256 -> NO update required even across app rebuilds / version bumps
        let installedSameCode = AMRHiResBridgeManager.DriverVersionInfo(
            shortVersion: "1.0.1",
            buildNumber: 2,
            sourceSHA256: hashA
        )
        let rebuiltSameCode = AMRHiResBridgeManager.DriverVersionInfo(
            shortVersion: "2.5.0",
            buildNumber: 99,
            sourceSHA256: hashA.uppercased()
        )
        XCTAssertFalse(
            AMRHiResBridgeManager.isDriverUpdateRequired(installed: installedSameCode, bundled: rebuiltSameCode),
            "Must never offer driver update on rebuild when driver C source SHA-256 is unchanged"
        )

        // 2. Modified C source SHA-256 -> update IS required even if CFBundleVersion was not bumped
        let modifiedCodeSameBuild = AMRHiResBridgeManager.DriverVersionInfo(
            shortVersion: "1.0.1",
            buildNumber: 2,
            sourceSHA256: hashB
        )
        XCTAssertTrue(
            AMRHiResBridgeManager.isDriverUpdateRequired(installed: installedSameCode, bundled: modifiedCodeSameBuild),
            "Must offer driver update when driver C source SHA-256 changes"
        )

        // 3. Pre-hash v1.0.1 (build 2) already installed on disk -> seamless match with baselineBuild2SourceSHA256
        let legacyBuild2NoHash = AMRHiResBridgeManager.DriverVersionInfo(
            shortVersion: "1.0.1",
            buildNumber: 2,
            sourceSHA256: nil
        )
        let freshlyStampedBaseline = AMRHiResBridgeManager.DriverVersionInfo(
            shortVersion: "1.0.1",
            buildNumber: 2,
            sourceSHA256: hashA
        )
        XCTAssertFalse(
            AMRHiResBridgeManager.isDriverUpdateRequired(installed: legacyBuild2NoHash, bundled: freshlyStampedBaseline),
            "Existing v1.0.1 (build 2) install without stamped key must match unchanged baseline C source without re-prompting"
        )
        XCTAssertTrue(
            AMRHiResBridgeManager.isDriverUpdateRequired(installed: legacyBuild2NoHash, bundled: modifiedCodeSameBuild),
            "Existing v1.0.1 install must prompt once C source diverges from baseline SHA-256"
        )
        let legacyBuild1NoHash = AMRHiResBridgeManager.DriverVersionInfo(
            shortVersion: "1.0.0",
            buildNumber: 1,
            sourceSHA256: nil
        )
        XCTAssertTrue(
            AMRHiResBridgeManager.isDriverUpdateRequired(installed: legacyBuild1NoHash, bundled: freshlyStampedBaseline)
        )

        // 4. Verify Info.plist reader parses stamped AMRDriverSourceSHA256
        let tmpDriverDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("amr_sha_test_\(UUID().uuidString).driver", isDirectory: true)
        let contentsDir = tmpDriverDir.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDriverDir) }

        let plistDict: [String: Any] = [
            "CFBundleShortVersionString": "1.0.1",
            "CFBundleVersion": "2",
            "AMRDriverSourceSHA256": hashA
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
        try plistData.write(to: contentsDir.appendingPathComponent("Info.plist"))

        let parsed = AMRHiResBridgeManager.readDriverVersionInfo(at: tmpDriverDir)
        XCTAssertEqual(parsed?.shortVersion, "1.0.1")
        XCTAssertEqual(parsed?.buildNumber, 2)
        XCTAssertEqual(parsed?.sourceSHA256, hashA)
    }

    @MainActor
    func testSettingsDialogPromptsDriverInstallOnNOSAndDSDWhenDriverMissing() {
        let mgr = AMRHiResBridgeManager.shared
        let settings = SettingsWindow.shared
        settings.selectTabForTesting(.dsp)

        var capturedAlerts: [String] = []
        settings.interceptedAlertHandlerForTesting = { alert in
            capturedAlerts.append("\(alert.messageText) | \(alert.informativeText)")
            return .alertSecondButtonReturn // "Позже" / "Not Now"
        }
        defer {
            settings.interceptedAlertHandlerForTesting = nil
            mgr.configureSimulatedBridgeForTesting(deviceID: nil, rates: [], engagedSampleRateHz: nil, operation: .idle)
        }

        // 1. Driver NOT loaded in CoreAudio: Passthrough does not prompt; DSD and NOS both prompt
        mgr.configureSimulatedBridgeForTesting(deviceID: nil, operation: .idle)
        settings.promptToInstallHiResBridgeForDSPIfNeeded(selectedMode: .bitPerfectPassthrough)
        XCTAssertEqual(capturedAlerts.count, 0)

        settings.promptToInstallHiResBridgeForDSPIfNeeded(selectedMode: .sdmDoP)
        XCTAssertEqual(capturedAlerts.count, 1)
        XCTAssertTrue(capturedAlerts[0].contains("DSD (DoP)"))

        settings.promptToInstallHiResBridgeForDSPIfNeeded(selectedMode: .hqNOSPCM)
        XCTAssertEqual(capturedAlerts.count, 2)
        XCTAssertTrue(capturedAlerts[1].contains("HQ NOS PCM"))

        // 2. Driver IS loaded in CoreAudio: neither DSD nor NOS prompts
        capturedAlerts.removeAll()
        mgr.configureSimulatedBridgeForTesting(
            deviceID: 999,
            rates: [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000],
            operation: .idle
        )
        settings.promptToInstallHiResBridgeForDSPIfNeeded(selectedMode: .sdmDoP)
        settings.promptToInstallHiResBridgeForDSPIfNeeded(selectedMode: .hqNOSPCM)
        XCTAssertEqual(capturedAlerts.count, 0, "Dialog must not appear when AMR Hi-Res driver is already installed")
    }

    func testWebSocketAndPWABannerExposeHiResBridgeRequirementForNOSAndDSD() throws {
        let mgr = AMRHiResBridgeManager.shared
        defer {
            mgr.configureSimulatedBridgeForTesting(deviceID: nil, rates: [], engagedSampleRateHz: nil, operation: .idle)
        }

        mgr.configureSimulatedBridgeForTesting(deviceID: nil, operation: .idle)
        let uninstalledDict = WebSocketServer.buildDSPSettingsDictionary()
        XCTAssertEqual(uninstalledDict["hires_bridge_installed"] as? Bool, false)

        mgr.configureSimulatedBridgeForTesting(
            deviceID: 999,
            rates: [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000],
            operation: .idle
        )
        let installedDict = WebSocketServer.buildDSPSettingsDictionary()
        XCTAssertEqual(installedDict["hires_bridge_installed"] as? Bool, true)
        XCTAssertEqual(installedDict["hires_bridge_ready"] as? Bool, true)

        var sampleStatus = PlayerStatus()
        sampleStatus.dspConfiguredMode = DSPEngineMode.sdmDoP.rawValue
        sampleStatus.hiresBridgeInstalled = false
        let jsonData = try JSONEncoder().encode(sampleStatus)
        let jsonObj = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        XCTAssertEqual(jsonObj["dsp_configured_mode"] as? String, "sdm_dop")
        XCTAssertEqual(jsonObj["hires_bridge_installed"] as? Bool, false)

        XCTAssertTrue(WebUIContent.indexHTML.contains("id=\"dsp-hires-bridge-banner\""))
        XCTAssertTrue(WebUIContent.indexHTML.contains("id=\"player-hires-bridge-pill\""))
        XCTAssertTrue(WebUIContent.styleCSS.contains(".signal-hires-bridge-banner"))
        XCTAssertTrue(WebUIContent.styleCSS.contains(".player-hires-bridge-pill"))
        XCTAssertTrue(WebUIContent.appJS.contains("function syncHiResBridgeRequirementBannerUI()"))
    }

    func testHiResBridgeFallbackRateClampingCacheInvalidationAndDriverSourceHash() throws {
        let mgr = AMRHiResBridgeManager.shared
        let tap = AudioProcessTapService.shared
        let savedSimRates = tap.simulatedHostSupportedRatesForTesting
        defer {
            tap.simulatedHostSupportedRatesForTesting = savedSimRates
            mgr.configureSimulatedBridgeForTesting(deviceID: nil, rates: [], engagedSampleRateHz: nil, operation: .idle)
            mgr.invalidateBridgeLookupCache()
        }

        // 1. VerifyAMRHiResBridge.c source SHA-256 matches baselineBuild2SourceSHA256 so rebuilds NEVER prompt spurious driver updates
        let driverSrcURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/AMRHiResBridgeDriver/AMRHiResBridge.c")
        if FileManager.default.fileExists(atPath: driverSrcURL.path) {
            let data = try Data(contentsOf: driverSrcURL)
            let shaHex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(
                shaHex,
                AMRHiResBridgeManager.baselineBuild2SourceSHA256,
                "AMRHiResBridge.c SHA-256 changed without bumping driver hash — would trigger update prompts on rebuild!"
            )
        }

        // 2. Without AMRHiResBridge installed (built-in Mac speakers capped at <= 96 kHz):
        // transitioning 96 kHz -> 192 kHz (or 88.2 kHz -> 176.4 kHz) in Hog Mode must deterministically resolve to 96 kHz / 88.2 kHz
        mgr.configureSimulatedBridgeForTesting(deviceID: nil, operation: .idle)
        tap.simulatedHostSupportedRatesForTesting = [44_100, 48_000, 88_200, 96_000]
        XCTAssertFalse(mgr.hasAnyHiResVirtualTransportReady(excludingHoggedDeviceID: 42))
        XCTAssertEqual(
            tap.resolveEffectiveTapSampleRate(forRequestedRate: 96_000, explicitHoggedDeviceID: 42, explicitHoggedDeviceUID: "usb-dac"),
            96_000
        )
        XCTAssertEqual(
            tap.resolveEffectiveTapSampleRate(forRequestedRate: 192_000, explicitHoggedDeviceID: 42, explicitHoggedDeviceUID: "usb-dac"),
            96_000
        )
        XCTAssertEqual(
            tap.resolveEffectiveTapSampleRate(forRequestedRate: 176_400, explicitHoggedDeviceID: 42, explicitHoggedDeviceUID: "usb-dac"),
            88_200
        )

        // 3. With AMRHiResBridge installed (44.1 – 384 kHz): 176.4 / 192 / 384 kHz resolve 1:1 with zero division
        mgr.configureSimulatedBridgeForTesting(
            deviceID: 999,
            rates: [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000],
            operation: .idle
        )
        XCTAssertTrue(mgr.hasAnyHiResVirtualTransportReady(excludingHoggedDeviceID: 42))
        XCTAssertEqual(
            tap.resolveEffectiveTapSampleRate(forRequestedRate: 176_400, explicitHoggedDeviceID: 42, explicitHoggedDeviceUID: "usb-dac"),
            176_400
        )
        XCTAssertEqual(
            tap.resolveEffectiveTapSampleRate(forRequestedRate: 192_000, explicitHoggedDeviceID: 42, explicitHoggedDeviceUID: "usb-dac"),
            192_000
        )
        XCTAssertEqual(
            tap.resolveEffectiveTapSampleRate(forRequestedRate: 384_000, explicitHoggedDeviceID: 42, explicitHoggedDeviceUID: "usb-dac"),
            384_000
        )
    }

    @MainActor
    func testNoDSD512InUIAndNonDefaultUSBDACDoesNotUnlockPresets() throws {
        // 1. Local macOS CoreAudio DoP strictly caps at DSD256 (705.6/768 kHz); DSD512 is locked unless a Native-DSD UPnP DMR is active
        XCTAssertEqual(DSDRateMultiplier.allCases.map(\.rawValue), [64, 128, 256, 512])

        DLNADiscoveryManager.shared.activeRendererUID = nil
        let settings = SettingsWindow.shared
        settings.selectTabForTesting(.dsp)
        settings.refreshDSPControlsState()
        let rateTags = settings.dspRatePopUp.itemArray.map(\.tag)
        XCTAssertEqual(rateTags, [64, 128, 256, 512])
        XCTAssertFalse(settings.dspRatePopUp.itemTitles.contains(where: { $0.contains("DoP 1411.2") }))
        let dsd512MenuItem = settings.dspRatePopUp.itemArray.first(where: { $0.tag == 512 })
        XCTAssertNotNil(dsd512MenuItem)
        XCTAssertEqual(dsd512MenuItem?.isEnabled, false, "DSD512 item must be disabled when not streaming to a Native-DSD UPnP DMR")

        let mockCaps = CoreAudioDeviceManager.evaluateDSPCapabilities(
            rawTransport: kAudioDeviceTransportTypeUSB,
            name: "External USB DAC",
            uid: "usb-dac-1",
            availableRates: [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000, 705_600, 768_000, 1_411_200],
            maxBitDepth: 32,
            hasStereoOutput: true,
            hasBitTransparentInteger: true
        )
        XCTAssertEqual(mockCaps.maxDSDRate, 256, "CoreAudio DoP max DSD rate must cap at DSD256")

        let decoded512 = try JSONDecoder().decode(DSDRateMultiplier.self, from: Data("512".utf8))
        XCTAssertEqual(decoded512, .dsd512)
        // Local CoreAudio SampleRateRouter (allowDSD512 = false) clamps .dsd512 -> .dsd256
        var dsd512Cfg = EngineConfiguration()
        dsd512Cfg.mode = .sdmDoP
        dsd512Cfg.dsdRate = .dsd512
        let localRoute = SampleRateRouter.resolveRoute(
            inputSampleRateHz: 44_100,
            configuration: dsd512Cfg,
            supportedDeviceSampleRates: [44_100, 705_600]
        )
        XCTAssertEqual(localRoute.dsdMultiplier, .dsd256)
        XCTAssertEqual(localRoute.targetModulatorRateHz, 11_289_600)

        // 2. Powering on a USB DAC when MacBook Speakers is still Default Output must NOT unlock DSD/NOS presets!
        let builtInDefault = AudioOutputDevice(
            id: 10,
            uid: "BuiltInSpeakerDevice",
            name: "MacBook Pro Speakers",
            iconName: "laptopcomputer",
            currentSampleRate: 48_000,
            availableSampleRates: [44_100, 48_000, 88_200, 96_000],
            isDefault: true,
            transportType: "builtin",
            isUSB: false,
            maxBitDepth: 32,
            supportsNOS: false,
            supportsDSDDoP: false,
            maxDSDRate: 0
        )
        let unselectedUSBDAC = AudioOutputDevice(
            id: 20,
            uid: "Topping-D90-USB",
            name: "Topping D90SE",
            iconName: "hifispeaker.fill",
            currentSampleRate: 44_100,
            availableSampleRates: [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000, 705_600, 768_000],
            isDefault: false,
            transportType: "usb",
            isUSB: true,
            maxBitDepth: 32,
            supportsNOS: true,
            supportsDSDDoP: true,
            maxDSDRate: 256
        )

        let availWhileUnselected = AudioEngineController.evaluateUSBDACAvailability(
            devices: [builtInDefault, unselectedUSBDAC],
            defaultDevice: builtInDefault,
            targetDeviceUID: nil,
            activeHoggedDeviceUID: nil,
            pinnedAutoDeviceUID: nil
        )
        XCTAssertFalse(availWhileUnselected.hasEligibleUSBDAC, "Unselected USB DAC must NOT unlock DSP presets")
        XCTAssertFalse(availWhileUnselected.supportsNOS)
        XCTAssertFalse(availWhileUnselected.supportsDSDDoP)
        XCTAssertFalse(availWhileUnselected.isModeSupported(.sdmDoP))
        XCTAssertFalse(availWhileUnselected.isModeSupported(.hqNOSPCM))
        XCTAssertEqual(availWhileUnselected.unselectedConnectedDACName, "Topping D90SE")

        // 3. Once the user selects the USB DAC as Default Output, presets unlock immediately:
        var selectedUSBDAC = AudioOutputDevice(
            id: unselectedUSBDAC.id,
            uid: unselectedUSBDAC.uid,
            name: unselectedUSBDAC.name,
            iconName: unselectedUSBDAC.iconName,
            currentSampleRate: unselectedUSBDAC.currentSampleRate,
            availableSampleRates: unselectedUSBDAC.availableSampleRates,
            isDefault: true,
            transportType: unselectedUSBDAC.transportType,
            isUSB: unselectedUSBDAC.isUSB,
            maxBitDepth: unselectedUSBDAC.maxBitDepth,
            supportsNOS: unselectedUSBDAC.supportsNOS,
            supportsDSDDoP: unselectedUSBDAC.supportsDSDDoP,
            maxDSDRate: unselectedUSBDAC.maxDSDRate
        )
        let builtInNonDefault = AudioOutputDevice(
            id: builtInDefault.id,
            uid: builtInDefault.uid,
            name: builtInDefault.name,
            iconName: builtInDefault.iconName,
            currentSampleRate: builtInDefault.currentSampleRate,
            availableSampleRates: builtInDefault.availableSampleRates,
            isDefault: false,
            transportType: builtInDefault.transportType,
            isUSB: false,
            maxBitDepth: 32,
            supportsNOS: false,
            supportsDSDDoP: false,
            maxDSDRate: 0
        )
        _ = selectedUSBDAC // suppress mutability warning if unused as var
        selectedUSBDAC = AudioOutputDevice(
            id: 20, uid: "Topping-D90-USB", name: "Topping D90SE", iconName: "hifispeaker.fill",
            currentSampleRate: 44_100, availableSampleRates: unselectedUSBDAC.availableSampleRates,
            isDefault: true, transportType: "usb", isUSB: true, maxBitDepth: 32,
            supportsNOS: true, supportsDSDDoP: true, maxDSDRate: 256
        )
        let availWhenSelected = AudioEngineController.evaluateUSBDACAvailability(
            devices: [builtInNonDefault, selectedUSBDAC],
            defaultDevice: selectedUSBDAC,
            targetDeviceUID: nil,
            activeHoggedDeviceUID: nil,
            pinnedAutoDeviceUID: nil
        )
        XCTAssertTrue(availWhenSelected.hasEligibleUSBDAC)
        XCTAssertTrue(availWhenSelected.supportsNOS)
        XCTAssertTrue(availWhenSelected.supportsDSDDoP)
        XCTAssertEqual(availWhenSelected.maxDSDRate, 256)
        XCTAssertTrue(availWhenSelected.isModeSupported(.sdmDoP, dsdRate: .dsd256))
        XCTAssertFalse(availWhenSelected.isModeSupported(.sdmDoP, dsdRate: .dsd512), "Local USB DAC (DoP <= 256) must NOT unlock DSD512 preset")
        XCTAssertNil(availWhenSelected.unselectedConnectedDACName)

        // 4. While AMR holds Exclusive Hog Mode on the selected USB DAC (macOS evacuated isDefault to BuiltIn),
        // presets stay unlocked for the hogged DAC:
        let availDuringActiveHog = AudioEngineController.evaluateUSBDACAvailability(
            devices: [builtInDefault, unselectedUSBDAC],
            defaultDevice: builtInDefault,
            targetDeviceUID: nil,
            activeHoggedDeviceUID: "Topping-D90-USB",
            pinnedAutoDeviceUID: "Topping-D90-USB"
        )
        XCTAssertTrue(availDuringActiveHog.hasEligibleUSBDAC)
        XCTAssertEqual(availDuringActiveHog.eligibleDeviceName, "Topping D90SE")

        // 5. Cold launch right after an app update / interrupted quit while DefaultOutputDevice was still on the filtered virtual bridge:
        //    `defaultDevice` is nil and `activeHoggedDeviceUID` is nil, so `savedPreBridgeOutputUID` -> `pinnedAutoDeviceUID` must preserve the DAC!
        let availAfterUpdateOnVirtualBridge = AudioEngineController.evaluateUSBDACAvailability(
            devices: [builtInNonDefault, unselectedUSBDAC],
            defaultDevice: nil,
            targetDeviceUID: nil,
            activeHoggedDeviceUID: nil,
            pinnedAutoDeviceUID: "Topping-D90-USB"
        )
        XCTAssertTrue(availAfterUpdateOnVirtualBridge.hasEligibleUSBDAC)
        XCTAssertTrue(availAfterUpdateOnVirtualBridge.supportsNOS)
        XCTAssertEqual(availAfterUpdateOnVirtualBridge.eligibleDeviceName, "Topping D90SE")
    }

    func testAtomicFormatSwitchPlanCrossGridDetectionAnd32BitDDCContainerMatching() {
        // 1. Cross-grid detection between 44.1 kHz family (45.1584 MHz) and 48.0 kHz family (49.152 MHz)
        XCTAssertEqual(CoreAudioDeviceManager.baseClockGridHz(for: 88_200.0), 44_100)
        XCTAssertEqual(CoreAudioDeviceManager.baseClockGridHz(for: 48_000.0), 48_000)
        XCTAssertTrue(
            CoreAudioDeviceManager.isCrossClockGridSwitch(fromRate: 88_200.0, toRate: 48_000.0),
            "88.2 kHz (So Far Gone) -> 48.0 kHz (Prove) must be recognized as a cross-crystal-grid switch"
        )
        XCTAssertTrue(CoreAudioDeviceManager.isCrossClockGridSwitch(fromRate: 48_000.0, toRate: 44_100.0))
        XCTAssertFalse(CoreAudioDeviceManager.isCrossClockGridSwitch(fromRate: 44_100.0, toRate: 88_200.0))
        XCTAssertFalse(CoreAudioDeviceManager.isCrossClockGridSwitch(fromRate: 48_000.0, toRate: 96_000.0))

        // 2. Single atomic CoreAudio HAL format-switch plan (eliminates back-to-back NominalSampleRate + PhysicalFormat double UAC2 reset)
        XCTAssertEqual(
            CoreAudioDeviceManager.resolveFormatSwitchPlan(needsRateSwitch: false, needsBitDepthSwitch: false),
            .none
        )
        // Same bit depth (88.2 kHz 24-bit -> 48.0 kHz 24-bit): single NominalSampleRate write only!
        XCTAssertEqual(
            CoreAudioDeviceManager.resolveFormatSwitchPlan(needsRateSwitch: true, needsBitDepthSwitch: false),
            .nominalRateOnly
        )
        // Both rate & bit depth change (48.0 kHz 24-bit -> 44.1 kHz 16-bit): single atomic PhysicalFormat write first!
        XCTAssertEqual(
            CoreAudioDeviceManager.resolveFormatSwitchPlan(needsRateSwitch: true, needsBitDepthSwitch: true),
            .physicalStreamFormatAtomicFirst
        )
        XCTAssertEqual(
            CoreAudioDeviceManager.resolveFormatSwitchPlan(needsRateSwitch: false, needsBitDepthSwitch: true),
            .physicalStreamFormatAtomicFirst
        )

        // 3. 32-bit-only USB I2S DDCs (e.g. Singxer G2 / XMOS bridges exposing only [32] in AvailablePhysicalFormats)
        // must treat active 32-bit physical format as already satisfying 16-bit and 24-bit tracks without spurious resets
        XCTAssertTrue(
            CoreAudioDeviceManager.streamAlreadySatisfiesBitDepth(
                currentBits: 32,
                targetBits: 24,
                availableBitsAtSampleRate: [32]
            )
        )
        XCTAssertTrue(
            CoreAudioDeviceManager.streamAlreadySatisfiesBitDepth(
                currentBits: 32,
                targetBits: 16,
                availableBitsAtSampleRate: [32]
            )
        )
        // Standard multi-altsetting USB DAC offering [16, 24, 32] must still switch when 16-bit is requested on 24-bit stream
        XCTAssertFalse(
            CoreAudioDeviceManager.streamAlreadySatisfiesBitDepth(
                currentBits: 24,
                targetBits: 16,
                availableBitsAtSampleRate: [16, 24, 32]
            )
        )
        XCTAssertTrue(
            CoreAudioDeviceManager.streamAlreadySatisfiesBitDepth(
                currentBits: 24,
                targetBits: 24,
                availableBitsAtSampleRate: [16, 24, 32]
            )
        )
    }
}
