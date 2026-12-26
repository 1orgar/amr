//
//  RoomAcousticService+MacMicCapture.swift
//  AMRMac
//
//  Direct Zero-Allocation CoreAudio AUHAL Input Microphone Room Measurement
//  (Built-in Mac Mic, USB UMIK-1 Calibration Mic, or Apple Continuity iPhone/iPad Mic)
//  + Universal AVFoundation Audio Decoder Fallback for Voice Memos / QuickTime uploads.
//

import Accelerate
import AudioToolbox
import AVFoundation
import CoreAudio
import CoreMedia
import Foundation
import os

internal final class MacMicrophoneCaptureSession: @unchecked Sendable {
    static let maxCallbackFrames: Int = 8_192
    static let liveWindowSamples: Int = 4_096

    let deviceID: AudioDeviceID
    let deviceUID: String
    let deviceName: String
    let sampleRate: Double
    let channelCount: Int
    let applyMEMSCompensation: Bool

    var audioUnit: AudioComponentInstance?
    var progressTimer: DispatchSourceTimer?

    var sampleSpinLock = os_unfair_lock_s()
    var isRecordingArmed: Bool = false
    var isStopped: Bool = false
    let maxCaptureSamples: Int
    let monoCaptureStorage: UnsafeMutablePointer<Float>
    var capturedCount: Int = 0
    var peakAbsObserved: Float = 0.0
    var consecutiveNonZeroCallbacks: Int = 0
    var latestCallbackRMS: Float = 0.0
    var ambientRMSSum: Double = 0.0
    var ambientRMSCount: Int = 0

    let liveRingStorage: UnsafeMutablePointer<Float>
    var liveRingWriteIdx: Int = 0
    var liveRingFilled: Int = 0

    let rtChannelBuffers: [UnsafeMutablePointer<Float>]
    let rtABLByteCount: Int
    let rtABLMemory: UnsafeMutableRawPointer

    init(
        deviceID: AudioDeviceID,
        deviceUID: String,
        deviceName: String,
        sampleRate: Double,
        channelCount: Int,
        applyMEMSCompensation: Bool,
        maxDurationSeconds: Double = 12.0
    ) {
        self.deviceID = deviceID
        self.deviceUID = deviceUID
        self.deviceName = deviceName
        self.sampleRate = max(8_000.0, sampleRate)
        let ch = max(1, min(16, channelCount))
        self.channelCount = ch
        self.applyMEMSCompensation = applyMEMSCompensation

        let cap = max(96_000, Int(ceil(self.sampleRate * maxDurationSeconds)))
        self.maxCaptureSamples = cap
        self.monoCaptureStorage = .allocate(capacity: cap)
        self.monoCaptureStorage.initialize(repeating: 0.0, count: cap)

        self.liveRingStorage = .allocate(capacity: Self.liveWindowSamples)
        self.liveRingStorage.initialize(repeating: 0.0, count: Self.liveWindowSamples)

        var chBufs: [UnsafeMutablePointer<Float>] = []
        chBufs.reserveCapacity(ch)
        for _ in 0..<ch {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: Self.maxCallbackFrames)
            p.initialize(repeating: 0.0, count: Self.maxCallbackFrames)
            chBufs.append(p)
        }
        self.rtChannelBuffers = chBufs

        let ablBytes = MemoryLayout<AudioBufferList>.size + max(0, ch - 1) * MemoryLayout<AudioBuffer>.stride
        self.rtABLByteCount = ablBytes
        self.rtABLMemory = UnsafeMutableRawPointer.allocate(
            byteCount: ablBytes,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        memset(self.rtABLMemory, 0, ablBytes)
    }

    deinit {
        monoCaptureStorage.deallocate()
        liveRingStorage.deallocate()
        for ptr in rtChannelBuffers {
            ptr.deallocate()
        }
        rtABLMemory.deallocate()
    }

    func stopHardwareAndTimer() {
        os_unfair_lock_lock(&sampleSpinLock)
        if isStopped {
            os_unfair_lock_unlock(&sampleSpinLock)
            return
        }
        isStopped = true
        isRecordingArmed = false
        os_unfair_lock_unlock(&sampleSpinLock)

        progressTimer?.cancel()
        progressTimer = nil

        if let au = audioUnit {
            audioUnit = nil
            AudioOutputUnitStop(au)
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
        }
    }

    func copyLatestLiveWindow() -> [Float]? {
        var out = [Float](repeating: 0.0, count: Self.liveWindowSamples)
        os_unfair_lock_lock(&sampleSpinLock)
        guard liveRingFilled >= Self.liveWindowSamples else {
            os_unfair_lock_unlock(&sampleSpinLock)
            return nil
        }
        let start = liveRingWriteIdx
        let firstPart = Self.liveWindowSamples - start
        out.withUnsafeMutableBufferPointer { dst in
            guard let base = dst.baseAddress else { return }
            if firstPart > 0 {
                memcpy(base, liveRingStorage.advanced(by: start), firstPart * MemoryLayout<Float>.stride)
            }
            if start > 0 {
                memcpy(base.advanced(by: firstPart), liveRingStorage, start * MemoryLayout<Float>.stride)
            }
        }
        os_unfair_lock_unlock(&sampleSpinLock)
        return out
    }

    func copyCapturedMonoSamples() -> (samples: [Float], peakAbs: Float) {
        os_unfair_lock_lock(&sampleSpinLock)
        let count = min(capturedCount, maxCaptureSamples)
        let peak = peakAbsObserved
        var out = [Float](repeating: 0.0, count: count)
        if count > 0 {
            out.withUnsafeMutableBufferPointer { dst in
                if let base = dst.baseAddress {
                    memcpy(base, monoCaptureStorage, count * MemoryLayout<Float>.stride)
                }
            }
        }
        os_unfair_lock_unlock(&sampleSpinLock)
        return (out, peak)
    }
}

private func macMicInputRenderCallback(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    let session = Unmanaged<MacMicrophoneCaptureSession>.fromOpaque(inRefCon).takeUnretainedValue()
    let frames = Int(inNumberFrames)
    guard frames > 0 && frames <= MacMicrophoneCaptureSession.maxCallbackFrames,
          let au = session.audioUnit else {
        return noErr
    }

    let ablPtr = session.rtABLMemory.assumingMemoryBound(to: AudioBufferList.self)
    ablPtr.pointee.mNumberBuffers = UInt32(session.channelCount)
    let bufList = UnsafeMutableAudioBufferListPointer(ablPtr)
    let byteSize = UInt32(frames * MemoryLayout<Float>.stride)
    for ch in 0..<session.channelCount {
        bufList[ch] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: byteSize,
            mData: UnsafeMutableRawPointer(session.rtChannelBuffers[ch])
        )
    }

    let status = AudioUnitRender(au, ioActionFlags, inTimeStamp, 1, inNumberFrames, ablPtr)
    guard status == noErr else { return status }

    let ch0 = session.rtChannelBuffers[0]
    let hasCh1 = session.channelCount >= 2
    let ch1 = hasCh1 ? session.rtChannelBuffers[1] : ch0

    os_unfair_lock_lock(&session.sampleSpinLock)
    if !session.isStopped {
        let arm = session.isRecordingArmed
        var writeIdx = session.capturedCount
        let maxCap = session.maxCaptureSamples
        var ringIdx = session.liveRingWriteIdx
        var ringFilled = session.liveRingFilled
        let ringMask = MacMicrophoneCaptureSession.liveWindowSamples - 1
        var localPeak = session.peakAbsObserved
        var cbPeak: Float = 0.0
        var cbSumSq: Float = 0.0

        for i in 0..<frames {
            let mono = hasCh1 ? (0.5 * (ch0[i] + ch1[i])) : ch0[i]
            let absVal = abs(mono)
            if absVal > localPeak { localPeak = absVal }
            if absVal > cbPeak { cbPeak = absVal }
            cbSumSq += mono * mono

            session.liveRingStorage[ringIdx] = mono
            ringIdx = (ringIdx + 1) & ringMask
            if ringFilled < MacMicrophoneCaptureSession.liveWindowSamples {
                ringFilled += 1
            }

            if arm && writeIdx < maxCap {
                session.monoCaptureStorage[writeIdx] = mono
                writeIdx += 1
            }
        }

        let cbRMS = sqrt(cbSumSq / Float(max(1, frames)))
        session.latestCallbackRMS = cbRMS
        if cbPeak > 1.0e-5 {
            session.consecutiveNonZeroCallbacks += 1
            if !arm && session.ambientRMSCount < 64 {
                session.ambientRMSSum += Double(cbRMS)
                session.ambientRMSCount += 1
            }
        } else {
            session.consecutiveNonZeroCallbacks = 0
        }

        session.peakAbsObserved = localPeak
        session.liveRingWriteIdx = ringIdx
        session.liveRingFilled = ringFilled
        session.capturedCount = writeIdx
    }
    os_unfair_lock_unlock(&session.sampleSpinLock)
    return noErr
}

extension RoomAcousticService {

    // MARK: - CoreAudio Input Microphone Discovery

    public struct InputMicrophoneDescriptor: Sendable {
        public let deviceID: AudioDeviceID
        public let uid: String
        public let name: String
        public let sampleRate: Double
        public let channels: Int
        public let isDefault: Bool
        public let isContinuityIOS: Bool

        public var dictionary: [String: Any] {
            [
                "uid": uid,
                "name": name,
                "sample_rate": Int(sampleRate.rounded()),
                "channels": channels,
                "is_default": isDefault,
                "is_continuity_ios": isContinuityIOS
            ]
        }
    }

    internal static func isContinuityIOSMicrophone(name: String, uid: String) -> Bool {
        let lowerName = name.lowercased()
        let lowerUID = uid.lowercased()
        return lowerName.contains("iphone")
            || lowerName.contains("ipad")
            || lowerUID.contains("continuity")
            || lowerName.contains("continuity")
    }

    public func listCoreAudioInputMicrophones() -> [InputMicrophoneDescriptor] {
        var defaultInputID: AudioDeviceID = 0
        var defSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defAddr, 0, nil, &defSize, &defaultInputID)

        var devsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &devsAddr, 0, nil, &dataSize) == noErr,
              dataSize >= UInt32(MemoryLayout<AudioDeviceID>.size) else {
            return []
        }

        let devCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: devCount)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &devsAddr, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return []
        }

        var result: [InputMicrophoneDescriptor] = []
        for devID in deviceIDs where devID != 0 {
            let channels = Self.queryInputChannelCount(deviceID: devID)
            guard channels > 0 else { continue }
            guard let uid = Self.queryAudioDeviceString(deviceID: devID, selector: kAudioDevicePropertyDeviceUID),
                  !uid.isEmpty else { continue }
            let name = Self.queryAudioDeviceString(deviceID: devID, selector: kAudioObjectPropertyName) ?? uid

            if uid == AMRHiResBridgeManager.bridgeDeviceUID
                || uid.contains("AMR-Tap-Aggregate")
                || name.contains("AMR Tap Aggregate")
                || uid.contains("CADefaultDeviceAggregate") {
                continue
            }

            let isContinuity = Self.isContinuityIOSMicrophone(name: name, uid: uid)
            let rate = Self.queryInputNominalSampleRate(deviceID: devID)
            result.append(
                InputMicrophoneDescriptor(
                    deviceID: devID,
                    uid: uid,
                    name: name,
                    sampleRate: rate,
                    channels: channels,
                    isDefault: devID == defaultInputID,
                    isContinuityIOS: isContinuity
                )
            )
        }

        result.sort { lhs, rhs in
            if lhs.isContinuityIOS != rhs.isContinuityIOS { return lhs.isContinuityIOS }
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return result
    }

    public func availableInputMicrophones() -> [[String: Any]] {
        guard !isIsolatedInstance else { return [] }
        return listCoreAudioInputMicrophones().map(\.dictionary)
    }

    private static func queryInputChannelCount(deviceID: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var propSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &propSize) == noErr,
              propSize >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(propSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &propSize, raw) == noErr else {
            return 0
        }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        var total = 0
        for buf in abl {
            total += Int(buf.mNumberChannels)
        }
        return total
    }

    private static func queryAudioDeviceString(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let value = cfStr?.takeUnretainedValue() else { return nil }
        return value as String
    }

    private static func queryInputNominalSampleRate(deviceID: AudioDeviceID) -> Double {
        for scope in [kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeGlobal] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
            var rate: Float64 = 0.0
            var size = UInt32(MemoryLayout<Float64>.size)
            if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate) == noErr, rate >= 8_000.0 {
                return rate
            }
        }
        return 48_000.0
    }

    // MARK: - Live Server-Side Microphone Measurement (Works over Plain LAN HTTP PWA!)

    public func cancelServerMicrophoneMeasurement(stopNoiseToo: Bool = true) {
        let existing: MacMicrophoneCaptureSession? = lock.withLock {
            let cur = activeMacMicSession
            activeMacMicSession = nil
            latestServerMeasurementProgress = nil
            return cur
        }
        existing?.stopHardwareAndTimer()
        if stopNoiseToo && existing != nil {
            stopTestSignal()
        }
    }

    public func startServerMicrophoneMeasurement(
        microphoneUID: String?,
        profileName: String?,
        initiatingClientID: UUID?,
        onProgress: @escaping @Sendable (_ progressPct: Int, _ statusText: String, _ liveCurveDB: [Double]?, _ micName: String) -> Void,
        onCompletion: @escaping @Sendable (Result<RoomAcousticProfile, Error>) -> Void
    ) {
        cancelServerMicrophoneMeasurement(stopNoiseToo: false)

        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        switch authStatus {
        case .authorized:
            macMicMeasureQueue.async { [weak self] in
                self?.beginAuthorizedServerMicrophoneMeasurement(
                    microphoneUID: microphoneUID,
                    profileName: profileName,
                    initiatingClientID: initiatingClientID,
                    onProgress: onProgress,
                    onCompletion: onCompletion
                )
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                guard let self else { return }
                if granted {
                    self.macMicMeasureQueue.async { [weak self] in
                        self?.beginAuthorizedServerMicrophoneMeasurement(
                            microphoneUID: microphoneUID,
                            profileName: profileName,
                            initiatingClientID: initiatingClientID,
                            onProgress: onProgress,
                            onCompletion: onCompletion
                        )
                    }
                } else {
                    let err = NSError(
                        domain: "RoomAcousticService",
                        code: 403,
                        userInfo: [NSLocalizedDescriptionKey: AMRLocalization.tr(
                            "Microphone access denied on Mac. Enable Audio & Music Remote in System Settings → Privacy & Security → Microphone.",
                            "Доступ к микрофону на Mac запрещён. Разрешите Audio & Music Remote в «Системных настройках → Конфиденциальность → Микрофон»."
                        )]
                    )
                    onCompletion(.failure(err))
                }
            }
        case .denied, .restricted:
            fallthrough
        @unknown default:
            let err = NSError(
                domain: "RoomAcousticService",
                code: 403,
                userInfo: [NSLocalizedDescriptionKey: AMRLocalization.tr(
                    "Microphone access denied on Mac. Enable Audio & Music Remote in System Settings → Privacy & Security → Microphone.",
                    "Доступ к микрофону на Mac запрещён. Разрешите Audio & Music Remote в «Системных настройках → Конфиденциальность → Микрофон»."
                )]
            )
            onCompletion(.failure(err))
        }
    }

    private func beginAuthorizedServerMicrophoneMeasurement(
        microphoneUID: String?,
        profileName: String?,
        initiatingClientID: UUID?,
        onProgress: @escaping @Sendable (_ progressPct: Int, _ statusText: String, _ liveCurveDB: [Double]?, _ micName: String) -> Void,
        onCompletion: @escaping @Sendable (Result<RoomAcousticProfile, Error>) -> Void
    ) {
        let mics = listCoreAudioInputMicrophones()
        let trimmedUID = microphoneUID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let chosenMic: InputMicrophoneDescriptor? = {
            if !trimmedUID.isEmpty, trimmedUID != "default",
               let exact = mics.first(where: { $0.uid == trimmedUID }) {
                return exact
            }
            return mics.first(where: \.isContinuityIOS) ?? mics.first(where: \.isDefault) ?? mics.first
        }()

        guard let mic = chosenMic else {
            let err = NSError(
                domain: "RoomAcousticService",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: AMRLocalization.tr(
                    "No microphone found on Mac. Turn on Pink Noise, record 5s in iOS Voice Memos, and tap Upload File.",
                    "На Mac не найден подключённый микрофон — включите «Розовый шум», запишите 5 сек в «Диктофоне» iPhone и нажмите «Файл»."
                )]
            )
            onCompletion(.failure(err))
            return
        }

        let lowerMic = mic.name.lowercased()
        let isCalibrationOrStudioMic = lowerMic.contains("umik")
            || lowerMic.contains("imm-6")
            || lowerMic.contains("measurement")
            || lowerMic.contains("earthworks")
            || lowerMic.contains("ecm8000")
        let applyMEMS = !isCalibrationOrStudioMic

        let session = MacMicrophoneCaptureSession(
            deviceID: mic.deviceID,
            deviceUID: mic.uid,
            deviceName: mic.name,
            sampleRate: mic.sampleRate,
            channelCount: mic.channels,
            applyMEMSCompensation: applyMEMS,
            maxDurationSeconds: 24.0
        )

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            onCompletion(.failure(NSError(
                domain: "RoomAcousticService",
                code: 500,
                userInfo: [NSLocalizedDescriptionKey: AMRLocalization.tr("CoreAudio HAL input component unavailable", "Компонент входа CoreAudio HAL недоступен")]
            )))
            return
        }

        var au: AudioComponentInstance?
        let instStatus = AudioComponentInstanceNew(comp, &au)
        guard instStatus == noErr, let unit = au else {
            onCompletion(.failure(NSError(
                domain: "RoomAcousticService",
                code: Int(instStatus),
                userInfo: [NSLocalizedDescriptionKey: AMRLocalization.tr("Failed to open microphone AudioUnit", "Не удалось открыть AudioUnit микрофона")]
            )))
            return
        }
        session.audioUnit = unit

        var enableInput: UInt32 = 1
        var disableOutput: UInt32 = 0
        var devID = mic.deviceID
        let s1 = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enableInput, UInt32(MemoryLayout<UInt32>.size))
        let s2 = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disableOutput, UInt32(MemoryLayout<UInt32>.size))
        let s3 = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &devID, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard s1 == noErr && s2 == noErr && s3 == noErr else {
            session.stopHardwareAndTimer()
            onCompletion(.failure(NSError(
                domain: "RoomAcousticService",
                code: Int(s3 != noErr ? s3 : s1),
                userInfo: [NSLocalizedDescriptionKey: AMRLocalization.tr(
                    "Failed to bind microphone '\(mic.name)'",
                    "Не удалось подключиться к микрофону «\(mic.name)»"
                )]
            )))
            return
        }

        var hwFormat = AudioStreamBasicDescription()
        var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var actualRate = mic.sampleRate
        if AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hwFormat, &fmtSize) == noErr,
           hwFormat.mSampleRate >= 8_000.0 {
            actualRate = hwFormat.mSampleRate
        }

        var clientASBD = AudioStreamBasicDescription(
            mSampleRate: actualRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(session.channelCount),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let sFmt = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output,
            1,
            &clientASBD,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )

        var cbStruct = AURenderCallbackStruct(
            inputProc: macMicInputRenderCallback,
            inputProcRefCon: Unmanaged.passUnretained(session).toOpaque()
        )
        let sCb = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_SetInputCallback,
            kAudioUnitScope_Global,
            0,
            &cbStruct,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )

        let sInit = AudioUnitInitialize(unit)
        let sStart = (sFmt == noErr && sCb == noErr && sInit == noErr) ? AudioOutputUnitStart(unit) : (sFmt != noErr ? sFmt : sInit)
        guard sStart == noErr else {
            session.stopHardwareAndTimer()
            onCompletion(.failure(NSError(
                domain: "RoomAcousticService",
                code: Int(sStart),
                userInfo: [NSLocalizedDescriptionKey: AMRLocalization.tr(
                    "Could not start capture from '\(mic.name)' (OSStatus \(sStart))",
                    "Не удалось запустить запись с микрофона «\(mic.name)» (код \(sStart))"
                )]
            )))
            return
        }

        lock.withLock {
            activeMacMicSession = session
            lastServerMeasurementError = nil
            latestServerMeasurementProgress = [
                "is_measuring": true,
                "progress": 4,
                "mic_name": mic.name
            ]
        }

        let isNet = DLNADiscoveryManager.shared.hasActiveRenderer
        // Phase 1: Continuity iOS microphones can take 3.5-8.0s to complete AWDL audio negotiation and stop outputting initial zeros.
        let requiredNonZeroCallbacks = mic.isContinuityIOS ? 8 : 4
        let maxHardwareWaitSec: Double = mic.isContinuityIOS ? 9.50 : 2.50
        // Phase 2: Minimum & maximum acoustic arrival warmup after Pink Noise starts.
        let minWarmupSec: Double = isNet ? 2.20 : (mic.isContinuityIOS ? 1.25 : 0.90)
        let maxWarmupSec: Double = isNet ? 5.00 : (mic.isContinuityIOS ? 3.80 : 2.60)
        let rt60SettleSec: Double = 0.35
        // Phase 3: Full steady-state Pink Noise capture window.
        let captureSec: Double = 6.00
        let minExpectedSamples = Int(actualRate * 5.65)

        let unitStartedMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9
        var noiseStartedMono: Double? = nil
        var acousticLockedMono: Double? = nil
        var captureArmedMono: Double? = nil
        var baselineAmbientRMS: Float = 1.0e-4
        var acousticEnergyTicks: Int = 0

        let reportProgress: (_ pct: Int, _ text: String, _ liveCurve: [Double]?) -> Void = { [weak self] pct, text, liveCurve in
            if let self {
                var snap: [String: Any] = [
                    "is_measuring": true,
                    "progress": pct,
                    "status_text": text,
                    "mic_name": mic.name
                ]
                if let liveCurve {
                    snap["live_bands_db"] = liveCurve
                }
                self.lock.withLock {
                    if self.activeMacMicSession != nil {
                        self.latestServerMeasurementProgress = snap
                    }
                }
            }
            onProgress(pct, text, liveCurve, mic.name)
        }

        reportProgress(
            4,
            AMRLocalization.tr(
                "Connecting microphone (\(mic.name))...",
                "Подключение и прогрев микрофона «\(mic.name)»..."
            ),
            nil
        )

        let timer = DispatchSource.makeTimerSource(queue: macMicMeasureQueue)
        timer.schedule(deadline: .now() + 0.12, repeating: 0.12)
        timer.setEventHandler { [weak self, weak session] in
            guard let self, let session else { return }
            let stillActive = self.lock.withLock { self.activeMacMicSession === session }
            guard stillActive else { return }

            let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9

            // PHASE 1: Wait until microphone (especially Continuity iOS over AWDL) delivers continuous non-zero ADC frames.
            // Pink Noise is STILL OFF during this phase so zero milliseconds of Pink Noise are lost!
            if noiseStartedMono == nil {
                let (nonZeroStreak, ambSum, ambCnt): (Int, Double, Int) = {
                    os_unfair_lock_lock(&session.sampleSpinLock)
                    let s = session.consecutiveNonZeroCallbacks
                    let sum = session.ambientRMSSum
                    let cnt = session.ambientRMSCount
                    os_unfair_lock_unlock(&session.sampleSpinLock)
                    return (s, sum, cnt)
                }()
                let waitElapsed = max(0.0, nowMono - unitStartedMono)
                if nonZeroStreak >= requiredNonZeroCallbacks || waitElapsed >= maxHardwareWaitSec {
                    baselineAmbientRMS = (ambCnt > 0) ? max(1.0e-5, Float(ambSum / Double(ambCnt))) : 1.0e-4
                    noiseStartedMono = nowMono
                    // Always pass `initiatingClientID: nil`: when Continuity Mic shows its iOS banner and pauses Safari's
                    // WebSocket, Mac MUST keep Pink Noise and AUHAL capture running uninterrupted to completion!
                    self.startTestSignal(durationSeconds: 30.0, initiatingClientID: nil)
                    NSLog(
                        "[RoomAcousticService] 🎙️ Microphone '%@' ready after %.2fs (streak=%d, ambientRMS=%.6f) — starting Pink Noise",
                        mic.name,
                        waitElapsed,
                        nonZeroStreak,
                        baselineAmbientRMS
                    )
                    reportProgress(
                        12,
                        AMRLocalization.tr(
                            "Starting Pink Noise & waiting for room response (\(mic.name))...",
                            "Запуск розового шума и ожидание акустического отклика (\(mic.name))..."
                        ),
                        nil
                    )
                } else {
                    let waitPct = min(11, 4 + Int((waitElapsed / max(0.5, maxHardwareWaitSec)) * 7.0))
                    reportProgress(
                        waitPct,
                        AMRLocalization.tr(
                            "Waiting for remote microphone stream (\(mic.name))...",
                            "Инициализация аудиопотока микрофона «\(mic.name)»..."
                        ),
                        nil
                    )
                }
                return
            }

            // PHASE 2: Wait for Pink Noise acoustic arrival at the listening position + 350 ms RT60 reverberation settle
            if captureArmedMono == nil {
                let liveRMS: Float = {
                    os_unfair_lock_lock(&session.sampleSpinLock)
                    let r = session.latestCallbackRMS
                    os_unfair_lock_unlock(&session.sampleSpinLock)
                    return r
                }()
                let sinceNoise = max(0.0, nowMono - (noiseStartedMono ?? nowMono))
                let threshold = max(baselineAmbientRMS * 1.80, 1.5e-4)
                if liveRMS >= threshold {
                    acousticEnergyTicks += 1
                } else if acousticEnergyTicks > 0 {
                    acousticEnergyTicks -= 1
                }

                if acousticLockedMono == nil && acousticEnergyTicks >= 3 && sinceNoise >= minWarmupSec {
                    acousticLockedMono = nowMono
                }

                let rt60Ready = (acousticLockedMono != nil) && ((nowMono - (acousticLockedMono ?? nowMono)) >= rt60SettleSec)
                if rt60Ready || sinceNoise >= maxWarmupSec {
                    os_unfair_lock_lock(&session.sampleSpinLock)
                    session.capturedCount = 0
                    session.peakAbsObserved = 0.0
                    session.isRecordingArmed = true
                    os_unfair_lock_unlock(&session.sampleSpinLock)
                    captureArmedMono = nowMono
                    NSLog(
                        "[RoomAcousticService] 🔒 Acoustic field locked on '%@' after %.2fs (liveRMS=%.5f) — recording %.1fs full PCM",
                        mic.name,
                        sinceNoise,
                        liveRMS,
                        captureSec
                    )
                } else {
                    let warmPct = min(20, 12 + Int((sinceNoise / max(0.5, maxWarmupSec)) * 8.0))
                    reportProgress(
                        warmPct,
                        AMRLocalization.tr(
                            "Stabilizing Pink Noise field in room (\(mic.name))...",
                            "Стабилизация звукового поля розового шума в комнате (\(mic.name))..."
                        ),
                        nil
                    )
                    return
                }
            }

            // PHASE 3: Record full 6.00s steady-state PCM waveform while Pink Noise runs continuously
            let capElapsed = max(0.0, nowMono - (captureArmedMono ?? nowMono))
            let curSamples: Int = {
                os_unfair_lock_lock(&session.sampleSpinLock)
                let c = session.capturedCount
                os_unfair_lock_unlock(&session.sampleSpinLock)
                return c
            }()

            let frac = min(1.0, capElapsed / captureSec)
            let pct = min(98, max(20, Int((20.0 + frac * 78.0).rounded())))
            let rem = max(0.0, captureSec - capElapsed)
            let liveCurve = session.copyLatestLiveWindow().flatMap {
                Self.computeLivePreviewRelativeCurveDB(
                    window4096: $0,
                    sampleRate: actualRate,
                    applyMEMSCompensation: applyMEMS
                )
            }
            let msg = AMRLocalization.tr(
                "Measuring room via \(mic.name) (\(String(format: "%.1f", rem))s)...",
                "Замер АЧХ через «\(mic.name)» (\(String(format: "%.1f", rem)) с)..."
            )
            reportProgress(pct, msg, liveCurve)

            let hasEnoughSamplesOrSlackExpired = (capElapsed >= captureSec && curSamples >= minExpectedSamples)
                || (capElapsed >= captureSec + 1.25)

            if hasEnoughSamplesOrSlackExpired {
                self.lock.withLock {
                    if self.activeMacMicSession === session {
                        self.activeMacMicSession = nil
                    }
                    self.latestServerMeasurementProgress = nil
                }
                let captured = session.copyCapturedMonoSamples()
                // Stop Continuity/AUHAL hardware FIRST so iOS immediately dismisses the Continuity Microphone overlay!
                session.stopHardwareAndTimer()
                self.stopTestSignal()

                do {
                    let profile = try self.analyzePCMMonoSamples(
                        captured.samples,
                        sampleRate: actualRate,
                        profileName: profileName,
                        deviceName: mic.name,
                        applyMEMSMicCompensation: applyMEMS,
                        autoSaveAndEnable: true
                    )
                    self.lock.withLock {
                        self.lastServerMeasurementCompletedAt = Date().timeIntervalSince1970
                        self.lastServerMeasurementError = nil
                    }
                    NSLog("[RoomAcousticService] ✅ Completed live room measurement via '%@' (%d samples @ %.0f Hz, peak=%.4f)", mic.name, captured.samples.count, actualRate, captured.peakAbs)
                    onCompletion(.success(profile))
                } catch {
                    self.lock.withLock {
                        self.lastServerMeasurementError = (message: error.localizedDescription, at: Date().timeIntervalSince1970)
                    }
                    NSLog("[RoomAcousticService] ❌ Live room measurement via '%@' failed: %@", mic.name, error.localizedDescription)
                    onCompletion(.failure(error))
                }
            }
        }
        session.progressTimer = timer
        timer.resume()
    }

    internal static func computeLivePreviewRelativeCurveDB(
        window4096: [Float],
        sampleRate: Double,
        applyMEMSCompensation: Bool
    ) -> [Double]? {
        let fftN = 4_096
        let halfN = fftN / 2
        guard window4096.count >= fftN,
              let fftSetup = vDSP_create_fftsetup(12, FFTRadix(kFFTRadix2)) else {
            return nil
        }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        var rms: Float = 0.0
        window4096.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                vDSP_rmsqv(base, 1, &rms, vDSP_Length(fftN))
            }
        }
        guard rms > 1.0e-6 else { return nil }

        var hann = [Float](repeating: 0.0, count: fftN)
        vDSP_hann_window(&hann, vDSP_Length(fftN), Int32(vDSP_HANN_NORM))
        var windowed = [Float](repeating: 0.0, count: fftN)
        window4096.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                vDSP_vmul(base, 1, hann, 1, &windowed, 1, vDSP_Length(fftN))
            }
        }

        var realPart = [Float](repeating: 0.0, count: halfN)
        var imagPart = [Float](repeating: 0.0, count: halfN)
        var magSq = [Float](repeating: 0.0, count: halfN)
        realPart.withUnsafeMutableBufferPointer { rBuf in
            imagPart.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                windowed.withUnsafeBytes { rawBytes in
                    let cPtr = rawBytes.bindMemory(to: DSPComplex.self)
                    vDSP_ctoz(cPtr.baseAddress!, 2, &split, 1, vDSP_Length(halfN))
                }
                vDSP_fft_zrip(fftSetup, &split, 1, 12, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &magSq, 1, vDSP_Length(halfN))
            }
        }
        magSq[0] = 0.0

        let binHz = sampleRate / Double(fftN)
        let sixthOct = pow(2.0, 1.0 / 6.0)
        var instantDB = [Double](repeating: 0.0, count: isoThirdOctaveBandsHz.count)
        for (bIdx, fc) in isoThirdOctaveBandsHz.enumerated() {
            let fLow = fc / sixthOct
            let fHigh = fc * sixthOct
            let kLow = max(1, Int(floor(fLow / binHz)))
            let kHigh = min(halfN - 1, Int(ceil(fHigh / binHz)))
            if kLow <= kHigh {
                var sumPower = 0.0
                var count = 0
                for k in kLow...kHigh {
                    sumPower += Double(magSq[k])
                    count += 1
                }
                let avgPwr = count > 0 ? (sumPower / Double(count)) : 1.0e-18
                let expectedBins = max(0.5, (fHigh - fLow) / binHz)
                let pinkWeighted = avgPwr * expectedBins
                var db = 10.0 * log10(max(1.0e-18, pinkWeighted))
                if applyMEMSCompensation && fc < 55.0 {
                    db += min(5.5, 1.8 * log2(55.0 / max(20.0, fc)))
                }
                instantDB[bIdx] = db
            }
        }

        // Reference midrange (250 Hz .. 2 kHz -> indices 11...20) to 0 dB
        var midSum = 0.0
        var midCnt = 0
        for idx in 11...min(20, instantDB.count - 1) {
            midSum += instantDB[idx]
            midCnt += 1
        }
        let midRef = midCnt > 0 ? (midSum / Double(midCnt)) : 0.0
        return instantDB.map { max(-16.0, min(16.0, $0 - midRef)) }
    }

    // MARK: - Universal AVFoundation Audio Decoder Fallback (.m4a / .caf / .wav / .mov / .mp4)

    internal static func decodeMonoFloat32ViaAVAssetReader(
        url: URL,
        targetSampleRate: Double,
        maxSamples: Int
    ) -> [Float]? {
        let asset = AVURLAsset(url: url)
        let sem = DispatchSemaphore(value: 0)
        final class TrackBox: @unchecked Sendable {
            var tracks: [AVAssetTrack] = []
        }
        let box = TrackBox()
        Task {
            if let loaded = try? await asset.loadTracks(withMediaType: .audio) {
                box.tracks = loaded
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 4.0)
        guard !box.tracks.isEmpty,
              let reader = try? AVAssetReader(asset: asset) else {
            return nil
        }

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let mixOutput = AVAssetReaderAudioMixOutput(audioTracks: box.tracks, audioSettings: outputSettings)
        mixOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(mixOutput) else { return nil }
        reader.add(mixOutput)
        guard reader.startReading() else { return nil }

        var samples: [Float] = []
        samples.reserveCapacity(min(maxSamples, 240_000))

        while reader.status == .reading && samples.count < maxSamples {
            guard let sampleBuf = mixOutput.copyNextSampleBuffer() else { break }
            guard let blockBuf = CMSampleBufferGetDataBuffer(sampleBuf) else { continue }
            let byteLen = CMBlockBufferGetDataLength(blockBuf)
            let floatCount = min(maxSamples - samples.count, byteLen / MemoryLayout<Float>.size)
            guard floatCount > 0 else { continue }

            var temp = [Float](repeating: 0.0, count: floatCount)
            let copyStatus = temp.withUnsafeMutableBytes { rawDst -> OSStatus in
                guard let dstBase = rawDst.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(blockBuf, atOffset: 0, dataLength: floatCount * MemoryLayout<Float>.size, destination: dstBase)
            }
            if copyStatus == kCMBlockBufferNoErr {
                samples.append(contentsOf: temp)
            }
        }
        if reader.status == .reading {
            reader.cancelReading()
        }
        return samples.isEmpty ? nil : samples
    }
}
