//
//  HALDeviceManager+FormatNegotiation.swift
//  AMRMac
//
//  CoreAudio HAL Device & Stream Discovery, Direct Non-Mixable Integer Format Negotiation,
//  UAC2 Bit-Transparent Controls, and Mixable Format Rollback/Restoration.
//

import Foundation
import CoreAudio
import AudioToolbox
import CAtomicPrimitives
import Darwin

extension HALDeviceManager {

    // MARK: - Device & Stream Discovery

    public func supportedSampleRates(deviceID: AudioDeviceID) -> [Double] {
        CoreAudioDeviceManager.shared.availableSampleRates(deviceID: deviceID)
    }

    public static func findDeviceID(byUID uid: String) -> AudioDeviceID? {
        let devices = CoreAudioDeviceManager.shared.getOutputDevices()
        return devices.first(where: { $0.uid == uid })?.id
    }

    public static func defaultOutputDeviceID() -> AudioDeviceID? {
        let id = CoreAudioDeviceManager.shared.getDefaultOutputDeviceID()
        return id != 0 ? id : nil
    }

    public static func nominalSampleRate(deviceID: AudioDeviceID) -> Double {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 44_100.0
        var size = UInt32(MemoryLayout<Float64>.size)
        _ = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate)
        return rate
    }

    public static func deviceName(deviceID: AudioDeviceID) -> String {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfName: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfName)
        guard status == noErr, let str = cfName?.takeRetainedValue() as String? else {
            return ""
        }
        return str
    }

    /// Находит `AudioDeviceID` по его `UID`, либо возвращает текущее системное устройство вывода.
    public func resolveOutputDevice(uid: String?) -> AudioDeviceID? {
        let devices = CoreAudioDeviceManager.shared.getOutputDevices()
        if let targetUID = uid, !targetUID.isEmpty {
            if let match = devices.first(where: { $0.uid == targetUID }) {
                return match.id
            }
        }
        return CoreAudioDeviceManager.shared.getDefaultOutputDeviceID()
    }

    /// Возвращает список выходных `AudioStreamID` для указанного `AudioDeviceID`.
    public func getOutputStreams(for deviceID: AudioDeviceID) -> [AudioStreamID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioStreamID>.size
        var streams = [AudioStreamID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &streams) == noErr else {
            return []
        }
        return streams
    }

    /// Опрашивает `kAudioStreamPropertyAvailablePhysicalFormats` для выходного потока ЦАПа.
    public func getAvailablePhysicalFormats(for streamID: AudioStreamID) -> [AudioStreamRangedDescription] {
        guard streamID != 0 else { return [] }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyAvailablePhysicalFormats,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(streamID, &address, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioStreamRangedDescription>.size
        var formats = [AudioStreamRangedDescription](repeating: AudioStreamRangedDescription(), count: count)
        guard AudioObjectGetPropertyData(streamID, &address, 0, nil, &size, &formats) == noErr else {
            return []
        }
        return formats
    }

    /// Опрашивает `kAudioStreamPropertyAvailableVirtualFormats` для выходного потока ЦАПа (включая Non-Mixable Direct Integer `0x4c`).
    public func getAvailableVirtualFormats(for streamID: AudioStreamID) -> [AudioStreamRangedDescription] {
        guard streamID != 0 else { return [] }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyAvailableVirtualFormats,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(streamID, &address, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioStreamRangedDescription>.size
        var formats = [AudioStreamRangedDescription](repeating: AudioStreamRangedDescription(), count: count)
        guard AudioObjectGetPropertyData(streamID, &address, 0, nil, &size, &formats) == noErr else {
            return []
        }
        return formats
    }

    public func currentStreamFormat(for streamID: AudioStreamID, selector: AudioObjectPropertySelector) -> AudioStreamBasicDescription? {
        guard streamID != 0 else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(streamID, &address, 0, nil, &size, &asbd) == noErr else {
            return nil
        }
        return asbd
    }

    public static func isBuiltInDevice(_ deviceID: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport) == noErr else {
            return false
        }
        return transport == kAudioDeviceTransportTypeBuiltIn
    }

    public static func isUSBDevice(_ deviceID: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport) == noErr else {
            return false
        }
        return transport == kAudioDeviceTransportTypeUSB
    }

    public static func isThunderboltDevice(_ deviceID: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport) == noErr else {
            return false
        }
        return transport == kAudioDeviceTransportTypeThunderbolt
    }

    /// Проверяет, что устройство является внешним высокоскоростным ЦАП по шине USB или Thunderbolt
    /// (исключая встроенные динамики, Bluetooth, AirPlay и внутренний агрегат `AMR Tap Aggregate`).
    public static func isEligibleExternalDACDevice(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0 else { return false }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport) == noErr else {
            return false
        }
        guard transport == kAudioDeviceTransportTypeUSB || transport == kAudioDeviceTransportTypeThunderbolt else {
            return false
        }
        let name = deviceName(deviceID: deviceID)
        return !name.contains("AMR Tap Aggregate")
    }

    public static func mapASBDToHALStreamFormat(_ asbd: AudioStreamBasicDescription) -> (format: HALPhysicalStreamFormat, bitDepth: Int, isInteger: Bool) {
        if (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0 {
            return (.float32LE, Int(asbd.mBitsPerChannel), false)
        }
        if (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0 {
            if asbd.mBitsPerChannel == 32 {
                return (.signedInt32LE, 32, true)
            }
            if asbd.mBitsPerChannel == 24 {
                if asbd.mBytesPerFrame == 6 {
                    return (.signedInt24PackedLE, 24, true)
                }
                let isHighOrPacked = (asbd.mFormatFlags & kAudioFormatFlagIsAlignedHigh) != 0
                    || (asbd.mFormatFlags & kAudioFormatFlagIsPacked) != 0
                return (isHighOrPacked ? .signedInt32LE : .signedInt24LowAligned32LE, 24, true)
            }
            return (.signedInt32LE, Int(asbd.mBitsPerChannel), true)
        }
        return (.float32LE, Int(asbd.mBitsPerChannel), false)
    }

    /// Определяет максимальный поддерживаемый множитель DoP (`DoP256 -> DoP128 -> DoP64`) для заданной сетки.
    public func negotiateBestDoPRate(
        deviceID: AudioDeviceID,
        grid: BaseClockGrid,
        preferredMax: DSDRateMultiplier = .dsd256
    ) -> (dsdRate: DSDRateMultiplier, containerRateHz: Int)? {
        let supportedRates = CoreAudioDeviceManager.shared.availableSampleRates(deviceID: deviceID)
        let candidates: [DSDRateMultiplier] = [.dsd256, .dsd128, .dsd64].filter {
            $0.rawValue <= preferredMax.rawValue
        }

        for dsd in candidates {
            let containerHz = (grid == .grid44k1 ? 44_100 : 48_000) * (dsd.rawValue / 16)
            if supportedRates.isEmpty || supportedRates.contains(where: { abs(Int(round($0)) - containerHz) <= 1 }) {
                return (dsd, containerHz)
            }
        }
        return nil
    }

    // MARK: - Physical & Virtual Format Negotiation

    /// Выбирает и устанавливает физический и виртуальный формат (`PhysicalFormat` + `VirtualFormat` Direct Non-Mixable Integer `0x4c`) с ожиданием реле клока.
    public func configurePhysicalFormat(
        deviceID: AudioDeviceID,
        targetSampleRateHz: Int,
        preferNonMixable: Bool = true
    ) -> (streamID: AudioStreamID, format: HALPhysicalStreamFormat, bitDepth: Int, isInteger: Bool) {
        let res = configurePhysicalFormatWithWireDepth(
            deviceID: deviceID,
            targetSampleRateHz: targetSampleRateHz,
            preferNonMixable: preferNonMixable
        )
        return (res.streamID, res.format, res.bitDepth, res.isInteger)
    }

    internal func configurePhysicalFormatWithWireDepth(
        deviceID: AudioDeviceID,
        targetSampleRateHz: Int,
        preferNonMixable: Bool = true,
        skipIntermediateStaging: Bool = false
    ) -> (streamID: AudioStreamID, format: HALPhysicalStreamFormat, bitDepth: Int, physicalWireBitDepth: Int, isInteger: Bool) {
        let streams = getOutputStreams(for: deviceID)
        let primaryStream = streams.first ?? 0
        let targetRate = Float64(targetSampleRateHz)

        let rateMatches: (AudioStreamRangedDescription) -> Bool = { desc in
            let minR = desc.mSampleRateRange.mMinimum
            let maxR = desc.mSampleRateRange.mMaximum
            return targetRate >= (minR - 1.0) && targetRate <= (maxR + 1.0)
        }

        let isSignedIntFormat: (AudioStreamBasicDescription, UInt32) -> Bool = { f, bits in
            let isInt = (f.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0 && (f.mFormatFlags & kAudioFormatFlagIsFloat) == 0
            return f.mFormatID == kAudioFormatLinearPCM && isInt && f.mBitsPerChannel == bits && f.mChannelsPerFrame >= 2
        }

        let isNonMixable: (AudioStreamBasicDescription) -> Bool = { f in
            (f.mFormatFlags & kAudioFormatFlagIsNonMixable) != 0
        }

        let selectBestPhysASBD: ([AudioStreamRangedDescription]) -> AudioStreamBasicDescription? = { availablePhys in
            if preferNonMixable, let nm32 = availablePhys.first(where: { isSignedIntFormat($0.mFormat, 32) && isNonMixable($0.mFormat) && rateMatches($0) }) {
                var asbd = nm32.mFormat; asbd.mSampleRate = targetRate; return asbd
            }
            if preferNonMixable, let nm24 = availablePhys.first(where: { isSignedIntFormat($0.mFormat, 24) && isNonMixable($0.mFormat) && rateMatches($0) }) {
                var asbd = nm24.mFormat; asbd.mSampleRate = targetRate; return asbd
            }
            if let int32Desc = availablePhys.first(where: { isSignedIntFormat($0.mFormat, 32) && rateMatches($0) }) {
                var asbd = int32Desc.mFormat; asbd.mSampleRate = targetRate; return asbd
            }
            if let int24Desc = availablePhys.first(where: { isSignedIntFormat($0.mFormat, 24) && rateMatches($0) }) {
                var asbd = int24Desc.mFormat; asbd.mSampleRate = targetRate; return asbd
            }
            if let fallbackDesc = availablePhys.first(where: rateMatches) {
                var asbd = fallbackDesc.mFormat; asbd.mSampleRate = targetRate; return asbd
            }
            return nil
        }

        var rateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let rateSize = UInt32(MemoryLayout<Float64>.size)

        guard primaryStream != 0 else {
            var desiredRate = targetRate
            _ = AudioObjectSetPropertyData(deviceID, &rateAddr, 0, nil, rateSize, &desiredRate)
            return (0, .float32LE, 32, 24, false)
        }

        let asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var physAddr = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyPhysicalFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        // 1. Двухступенчатое / атомарное переключение PhysicalFormat:
        //    При переходе из микшируемого / 24-битного режима (`Bit-Perfect`, UAC2 `AltSetting 2`, `bSubslotSize = 3`, `6 B/frame`)
        //    в высокочастотный `Non-Mixable 32-bit Integer` (`HQ NOS PCM` / `DoP` `>= 176.4 кГц`, UAC2 `AltSetting 1`, `bSubslotSize = 4`, `8 B/frame`)
        //    сначала без смены кварца переключаем `AltSetting` / разрядность на текущей частоте (`96 кГц 0x14 -> 96 кГц 0x4c`),
        //    исключая байтовый сдвиг слова (`6 mod 8 = +2/-2 байта`) в FIFO `usb_buffer -> decouple` на XMOS XU208/XU316 + AK4493S.
        let availablePhys = getAvailablePhysicalFormats(for: primaryStream)
        var chosenPhysASBD = selectBestPhysASBD(availablePhys)
        var physSetSucceeded = false

        if var targetPhysASBD = chosenPhysASBD {
            let curPhys = currentStreamFormat(for: primaryStream, selector: kAudioStreamPropertyPhysicalFormat)
            let alreadyMatchesPhys = curPhys.map {
                abs($0.mSampleRate - targetPhysASBD.mSampleRate) <= 0.5
                    && $0.mFormatFlags == targetPhysASBD.mFormatFlags
                    && $0.mBitsPerChannel == targetPhysASBD.mBitsPerChannel
                    && $0.mBytesPerFrame == targetPhysASBD.mBytesPerFrame
            } ?? false

            if !alreadyMatchesPhys,
               !skipIntermediateStaging,
               var stagePhysASBD = Self.selectIntermediateSameRateFormatStageASBD(
                   currentPhysicalASBD: curPhys,
                   targetPhysicalASBD: targetPhysASBD,
                   availablePhysicalFormats: availablePhys,
                   preferNonMixable: preferNonMixable
               ) {
                if AudioObjectSetPropertyData(primaryStream, &physAddr, 0, nil, asbdSize, &stagePhysASBD) == noErr {
                    for _ in 0..<25 {
                        if let p = currentStreamFormat(for: primaryStream, selector: kAudioStreamPropertyPhysicalFormat),
                           p.mBitsPerChannel == stagePhysASBD.mBitsPerChannel,
                           p.mFormatFlags == stagePhysASBD.mFormatFlags {
                            break
                        }
                        usleep(8_000)
                    }
                    usleep(15_000)
                    NSLog(
                        "[HALDeviceManager] 🪜 Staged UAC2 subslot alignment on stream %u at %.0f Hz (%u-bit 0x%x -> %u-bit 0x%x) before %.0f Hz clock switch",
                        primaryStream,
                        stagePhysASBD.mSampleRate,
                        curPhys?.mBitsPerChannel ?? 0,
                        curPhys?.mFormatFlags ?? 0,
                        stagePhysASBD.mBitsPerChannel,
                        stagePhysASBD.mFormatFlags,
                        targetPhysASBD.mSampleRate
                    )
                }
            }

            if alreadyMatchesPhys {
                physSetSucceeded = true
            } else if AudioObjectSetPropertyData(primaryStream, &physAddr, 0, nil, asbdSize, &targetPhysASBD) == noErr {
                for _ in 0..<60 {
                    let p = currentStreamFormat(for: primaryStream, selector: kAudioStreamPropertyPhysicalFormat)
                    let v = currentStreamFormat(for: primaryStream, selector: kAudioStreamPropertyVirtualFormat)
                    let pReady = p.map { abs($0.mSampleRate - targetRate) <= 1.0 && $0.mFormatFlags == targetPhysASBD.mFormatFlags } ?? false
                    let vReady = v.map {
                        abs($0.mSampleRate - targetRate) <= 1.0
                            && (!preferNonMixable || !isNonMixable(targetPhysASBD) || isNonMixable($0))
                    } ?? false
                    if pReady && vReady {
                        physSetSucceeded = true
                        break
                    }
                    usleep(10_000)
                }
                if abs(Self.nominalSampleRate(deviceID: deviceID) - targetRate) <= 1.0 {
                    physSetSucceeded = true
                }
            }
        }

        // 2. Резервный путь для встроенных/виртуальных устройств, требующих предварительной смены NominalSampleRate
        if !physSetSucceeded && abs(Self.nominalSampleRate(deviceID: deviceID) - targetRate) > 0.5 {
            var desiredRate = targetRate
            if AudioObjectSetPropertyData(deviceID, &rateAddr, 0, nil, rateSize, &desiredRate) == noErr {
                for _ in 0..<60 {
                    if abs(Self.nominalSampleRate(deviceID: deviceID) - targetRate) <= 1.0 { break }
                    usleep(10_000)
                }
            }
            chosenPhysASBD = selectBestPhysASBD(getAvailablePhysicalFormats(for: primaryStream))
            if var retryPhys = chosenPhysASBD {
                if AudioObjectSetPropertyData(primaryStream, &physAddr, 0, nil, asbdSize, &retryPhys) == noErr {
                    for _ in 0..<40 {
                        if let p = currentStreamFormat(for: primaryStream, selector: kAudioStreamPropertyPhysicalFormat),
                           abs(p.mSampleRate - targetRate) <= 1.0 {
                            break
                        }
                        usleep(10_000)
                    }
                }
            }
        }

        // 3. Проверка и при необходимости доводка VirtualFormat в Non-Mixable Integer (0x4c / 0x54)
        if preferNonMixable {
            let availableVirt = getAvailableVirtualFormats(for: primaryStream)
            let chosenVirtDesc = availableVirt.first(where: { isSignedIntFormat($0.mFormat, 32) && isNonMixable($0.mFormat) && rateMatches($0) })
                ?? availableVirt.first(where: { isSignedIntFormat($0.mFormat, 24) && isNonMixable($0.mFormat) && rateMatches($0) })
                ?? availableVirt.first(where: { isSignedIntFormat($0.mFormat, 32) && rateMatches($0) })
                ?? availableVirt.first(where: { isSignedIntFormat($0.mFormat, 24) && rateMatches($0) })

            if let virtDesc = chosenVirtDesc {
                var targetVirtASBD = virtDesc.mFormat
                targetVirtASBD.mSampleRate = targetRate
                var virtAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioStreamPropertyVirtualFormat,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                let curVirt = currentStreamFormat(for: primaryStream, selector: kAudioStreamPropertyVirtualFormat)
                let alreadyMatchesVirt = curVirt.map {
                    abs($0.mSampleRate - targetVirtASBD.mSampleRate) <= 0.5
                        && $0.mFormatFlags == targetVirtASBD.mFormatFlags
                        && $0.mBitsPerChannel == targetVirtASBD.mBitsPerChannel
                        && $0.mBytesPerFrame == targetVirtASBD.mBytesPerFrame
                } ?? false

                if !alreadyMatchesVirt {
                    var isVirtSettable: DarwinBoolean = false
                    if AudioObjectIsPropertySettable(primaryStream, &virtAddr, &isVirtSettable) == noErr, isVirtSettable.boolValue {
                        if AudioObjectSetPropertyData(primaryStream, &virtAddr, 0, nil, asbdSize, &targetVirtASBD) == noErr {
                            for _ in 0..<40 {
                                if let v = currentStreamFormat(for: primaryStream, selector: kAudioStreamPropertyVirtualFormat),
                                   abs(v.mSampleRate - targetRate) <= 1.0,
                                   v.mFormatFlags == targetVirtASBD.mFormatFlags {
                                    break
                                }
                                usleep(10_000)
                            }
                        }
                    }
                }
            }
        }

        // 4. Согласование оптимального размера аппаратного буфера (BufferFrameSize)
        configureHardwareBufferFrameSize(deviceID: deviceID, sampleRateHz: targetSampleRateHz)

        // 5. Считываем фактический активный VirtualFormat потока, в котором CoreAudio будет вызывать RealtimeIOProc
        if let activeVirt = currentStreamFormat(for: primaryStream, selector: kAudioStreamPropertyVirtualFormat) {
            let mapped = Self.mapASBDToHALStreamFormat(activeVirt)
            let activePhys = currentStreamFormat(for: primaryStream, selector: kAudioStreamPropertyPhysicalFormat)
            let physWireBits: Int = {
                if let pb = activePhys?.mBitsPerChannel, pb >= 16 {
                    return Int(pb)
                }
                return mapped.bitDepth
            }()
            NSLog(
                "[HALDeviceManager] 🎛 Stream %u negotiated: rate=%.0fHz, virtFlags=0x%x (%u-bit, %uB/f), physFlags=0x%x (%u-bit), ioFormat=%u, integer=%d",
                primaryStream,
                activeVirt.mSampleRate,
                activeVirt.mFormatFlags,
                activeVirt.mBitsPerChannel,
                activeVirt.mBytesPerFrame,
                activePhys?.mFormatFlags ?? 0,
                activePhys?.mBitsPerChannel ?? 0,
                mapped.format.rawValue,
                mapped.isInteger ? 1 : 0
            )
            return (primaryStream, mapped.format, mapped.bitDepth, physWireBits, mapped.isInteger)
        }

        if let activePhys = currentStreamFormat(for: primaryStream, selector: kAudioStreamPropertyPhysicalFormat) {
            let mapped = Self.mapASBDToHALStreamFormat(activePhys)
            return (primaryStream, mapped.format, mapped.bitDepth, mapped.bitDepth, mapped.isInteger)
        }

        return (primaryStream, .float32LE, 32, 24, false)
    }

    internal static func selectIntermediateSameRateFormatStageASBD(
        currentPhysicalASBD: AudioStreamBasicDescription?,
        targetPhysicalASBD: AudioStreamBasicDescription,
        availablePhysicalFormats: [AudioStreamRangedDescription],
        preferNonMixable: Bool
    ) -> AudioStreamBasicDescription? {
        guard preferNonMixable,
              let curPhys = currentPhysicalASBD,
              curPhys.mSampleRate >= 44_100.0,
              targetPhysicalASBD.mSampleRate >= 176_400.0,
              abs(curPhys.mSampleRate - targetPhysicalASBD.mSampleRate) > 1.0 else {
            return nil
        }

        let packingOrFlagsDiffer = (curPhys.mBitsPerChannel != targetPhysicalASBD.mBitsPerChannel)
            || (curPhys.mFormatFlags != targetPhysicalASBD.mFormatFlags)
            || (curPhys.mBytesPerFrame != targetPhysicalASBD.mBytesPerFrame)
        guard packingOrFlagsDiffer else {
            return nil
        }

        let curRate = curPhys.mSampleRate
        guard let matchingSameRateDesc = availablePhysicalFormats.first(where: { desc in
            let f = desc.mFormat
            let rateSupported = curRate >= (desc.mSampleRateRange.mMinimum - 1.0)
                && curRate <= (desc.mSampleRateRange.mMaximum + 1.0)
            return rateSupported
                && f.mFormatID == targetPhysicalASBD.mFormatID
                && f.mFormatFlags == targetPhysicalASBD.mFormatFlags
                && f.mBitsPerChannel == targetPhysicalASBD.mBitsPerChannel
                && f.mBytesPerFrame == targetPhysicalASBD.mBytesPerFrame
                && f.mChannelsPerFrame == targetPhysicalASBD.mChannelsPerFrame
        }) else {
            return nil
        }

        var stageASBD = matchingSameRateDesc.mFormat
        stageASBD.mSampleRate = curRate
        return stageASBD
    }

    /// Выбирает альтернативный `Non-Mixable` `AltSetting` (например `24-bit Non-Mixable 0x54`, `AltSetting 2`)
    /// строго на **целевой** частоте (`targetPhysicalASBD.mSampleRate`, например `768.0 / 705.6 кГц`, без промежуточного
    /// шага через `44.1 / 48.0 кГц`), с откатом к максимальной частоте того же семейства кварца только если дескриптор
    /// `AltSetting 2` ограничен сверху ниже `targetPhysicalASBD.mSampleRate`.
    /// На одноинтерфейсных `32-bit`-only DDC (`Singxer SU-2`) возвращает `nil`.
    internal static func selectHighRateCrossClockResetStageASBD(
        currentPhysicalASBD: AudioStreamBasicDescription?,
        targetPhysicalASBD: AudioStreamBasicDescription,
        availablePhysicalFormats: [AudioStreamRangedDescription],
        preferNonMixable: Bool
    ) -> AudioStreamBasicDescription? {
        guard preferNonMixable,
              let curPhys = currentPhysicalASBD,
              curPhys.mSampleRate >= 176_400.0,
              targetPhysicalASBD.mSampleRate >= 176_400.0,
              abs(curPhys.mSampleRate - targetPhysicalASBD.mSampleRate) > 1.0 else {
            return nil
        }
        let stages = selectUSBBaseRatePrimerStageASBDs(
            targetSampleRateHz: Int(targetPhysicalASBD.mSampleRate.rounded()),
            currentPhysicalASBD: curPhys,
            priorWasDoP: false,
            availablePhysicalFormats: availablePhysicalFormats,
            preferNonMixable: preferNonMixable
        )
        return stages.first
    }

    internal static func is48kClockFamily(_ rateHz: Int) -> Bool {
        guard rateHz > 0 else { return false }
        return (rateHz % 48_000 == 0) && (rateHz % 44_100 != 0)
    }

    /// Определяет, требуется ли перед запуском высокочастотного (`>= 176.4 кГц`) потока на USB Audio Class 2.0 ЦАП
    /// выполнить одноступенчатый активный нулевой IO-праймер в альтернативном `AltSetting` (`24-bit 0x54`, `AltSetting 2`)
    /// непосредственно на **целевой** частоте (`768.0 / 705.6 кГц`, без промежуточного сброса на `44.1 / 48.0 кГц`).
    ///
    /// На macOS 26 (`usbaudiod` / `AUASDCore`):
    /// - `AudioDeviceStop` (`performStopIO`) не отправляет `SET_INTERFACE(1, 0)` и завершается с `0xe00002f0`;
    /// - `AudioObjectSetPropertyData(PhysicalFormat)` отправляет только `CS_SAM_FREQ_CONTROL`, а USB `SET_INTERFACE(1, alt)`
    ///   вызывается исключительно внутри `performStartIO` (`AudioDeviceStart`) и ТОЛЬКО если `bAlternateSetting` отличается
    ///   от активного `bAlternateSetting`!
    /// - На ЦАП с синхронной `64fs` тактовой шиной без внутреннего ASRC/PLL (`XMOS XU208/XU316 + AKM AK4493S` на `768 000 Гц`,
    ///   где `BCLK = 49.152 МГц = MCLK` `1:1`) старт `768 кГц` без `SET_INTERFACE(1, 1)` именно на `768 кГц` оставляет делители
    ///   I²S и ΔΣ/DEM-счётчики AK4493S несинхронизированными (музыка + широкополосный фоновый белый шум).
    /// - Одноступенчатый праймер на `targetSampleRateHz` в `AltSetting 2 (24-bit 0x54)`:
    ///   1) сразу переключает кварц ЦАП напрямую на `768.0 / 705.6 кГц` (экран ЦАП показывает прямой переход без `44.1 / 48.0`);
    ///   2) переводит USB-интерфейс в `AltSetting 2` с прокачкой `~36 мс` `0x00000000`;
    ///   3) гарантирует, что финальный `AudioDeviceStart` (`targetSampleRateHz, 32-bit 0x4c, AltSetting 1`) выполняется за `~21 мс`
    ///      (`0 мс` повторного `prepareClock`) со 100% вызовом USB `SET_INTERFACE(1, 1)` **на уже стабилизированной частоте `768.0 / 705.6 кГц`**!
    internal static func shouldRunUSBBaseRateIOPrimer(
        isUSBDevice: Bool,
        targetSampleRateHz: Int,
        targetIsDoP: Bool,
        preferNonMixable: Bool,
        hasPendingDoPToPCMPrimer: Bool,
        priorStoppedRateHz: Int,
        priorStoppedWasDoP: Bool,
        currentPhysicalASBD: AudioStreamBasicDescription?
    ) -> Bool {
        guard isUSBDevice, targetSampleRateHz >= 176_400 else {
            return false
        }
        if hasPendingDoPToPCMPrimer || (priorStoppedWasDoP && !targetIsDoP) {
            return true
        }
        if preferNonMixable {
            return true
        }
        let currentPhysRateHz = Int((currentPhysicalASBD?.mSampleRate ?? 0.0).rounded())
        let effectivePriorRateHz = (priorStoppedRateHz > 0) ? priorStoppedRateHz : currentPhysRateHz
        return effectivePriorRateHz > 0 && is48kClockFamily(effectivePriorRateHz) != is48kClockFamily(targetSampleRateHz)
    }

    /// Выбирает формат альтернативного `AltSetting` (`24-bit 0x54`, `AltSetting 2`) на **целевой** частоте (`768.0 / 705.6 кГц`)
    /// для принудительного вызова USB `SET_INTERFACE(1, 1)` при последующем старте основного `32-bit 0x4c` (`AltSetting 1`) потока.
    internal static func selectDoPToPCMBaseRatePrimerASBD(
        targetSampleRateHz: Int,
        availablePhysicalFormats: [AudioStreamRangedDescription],
        preferNonMixable: Bool
    ) -> AudioStreamBasicDescription? {
        return selectUSBBaseRatePrimerStageASBDs(
            targetSampleRateHz: targetSampleRateHz,
            currentPhysicalASBD: nil,
            priorWasDoP: true,
            availablePhysicalFormats: availablePhysicalFormats,
            preferNonMixable: preferNonMixable
        ).first
    }

    /// Строит ровно 1 активную нулевую IO-ступень в **отличающемся `AltSetting`** (`24-bit 0x54`, `AltSetting 2`)
    /// непосредственно на **целевой** частоте (`targetSampleRateHz`, например `768 000 Гц` или `705 600 Гц`):
    /// - Для двухрежимных UAC2 ЦАП (`Topping E30 II Lite`, `SMSL`, `Gustard`: `AltSetting 1 = 32-bit 0x4c`, `AltSetting 2 = 24-bit 0x54`, оба `44.1..768 кГц`):
    ///   возвращает `[targetSampleRateHz, 24-bit 0x54]` (`1` ступень на целевой частоте — БЕЗ захода на `44.1 / 48.0 кГц` и БЕЗ завершения праймера в `32-bit 0x4c`!),
    ///   чтобы финальный `startOutput(targetSampleRateHz, 32-bit 0x4c)` совершил переход `AltSetting 2 -> AltSetting 1` и гарантированно отправил
    ///   USB `SET_INTERFACE(1, 1)` именно на `targetSampleRateHz` при уже захваченном и стабилизированном генераторе `49.152 / 45.1584 МГц`.
    /// - Если у ЦАП дескриптор `AltSetting 2` (`24-bit`) ограничен меньшей частотой (например `<= 384 / 192 кГц`), выбирает максимальную
    ///   доступную частоту **той же тактовой сетки** в `AltSetting 2` (`24-bit`).
    /// - Для одноинтерфейсных `32-bit`-only DDC (`Singxer SU-2`, `SMSL PO100 PRO`), не имеющих второго `AltSetting`, возвращает `[]`
    ///   (прямой одношаговый старт `targetSampleRateHz` без лишнего перезапуска).
    internal static func selectUSBBaseRatePrimerStageASBDs(
        targetSampleRateHz: Int,
        currentPhysicalASBD: AudioStreamBasicDescription?,
        priorWasDoP: Bool,
        availablePhysicalFormats: [AudioStreamRangedDescription],
        preferNonMixable: Bool
    ) -> [AudioStreamBasicDescription] {
        guard targetSampleRateHz >= 176_400 else { return [] }
        let targetRate = Float64(targetSampleRateHz)

        let rateMatches: (AudioStreamRangedDescription, Float64) -> Bool = { desc, rate in
            rate >= (desc.mSampleRateRange.mMinimum - 1.0) && rate <= (desc.mSampleRateRange.mMaximum + 1.0)
        }
        let isSignedIntPCM: (AudioStreamBasicDescription) -> Bool = { f in
            let isInt = (f.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
                && (f.mFormatFlags & kAudioFormatFlagIsFloat) == 0
            return f.mFormatID == kAudioFormatLinearPCM && isInt && f.mChannelsPerFrame >= 2
        }
        let isNonMixable: (AudioStreamBasicDescription) -> Bool = { f in
            (f.mFormatFlags & kAudioFormatFlagIsNonMixable) != 0
        }

        // Определяем целевой PhysicalFormat, который выберет `configurePhysicalFormatWithWireDepth` на `targetSampleRateHz`
        let targetPhysCandidate: AudioStreamBasicDescription? = {
            if preferNonMixable, let nm32 = availablePhysicalFormats.first(where: { isSignedIntPCM($0.mFormat) && $0.mFormat.mBitsPerChannel == 32 && isNonMixable($0.mFormat) && rateMatches($0, targetRate) }) {
                var a = nm32.mFormat; a.mSampleRate = targetRate; return a
            }
            if preferNonMixable, let nm24 = availablePhysicalFormats.first(where: { isSignedIntPCM($0.mFormat) && $0.mFormat.mBitsPerChannel == 24 && isNonMixable($0.mFormat) && rateMatches($0, targetRate) }) {
                var a = nm24.mFormat; a.mSampleRate = targetRate; return a
            }
            if let int32 = availablePhysicalFormats.first(where: { isSignedIntPCM($0.mFormat) && $0.mFormat.mBitsPerChannel == 32 && rateMatches($0, targetRate) }) {
                var a = int32.mFormat; a.mSampleRate = targetRate; return a
            }
            if let int24 = availablePhysicalFormats.first(where: { isSignedIntPCM($0.mFormat) && $0.mFormat.mBitsPerChannel == 24 && rateMatches($0, targetRate) }) {
                var a = int24.mFormat; a.mSampleRate = targetRate; return a
            }
            return nil
        }()
        guard let targetPhys = targetPhysCandidate else { return [] }

        let nonMixableMask = kAudioFormatFlagIsNonMixable
        let isDistinctUSBAltSetting: (AudioStreamBasicDescription) -> Bool = { f in
            guard isSignedIntPCM(f),
                  f.mBitsPerChannel >= 16,
                  f.mChannelsPerFrame == targetPhys.mChannelsPerFrame else {
                return false
            }
            let fWireFlags = f.mFormatFlags & ~nonMixableMask
            let tWireFlags = targetPhys.mFormatFlags & ~nonMixableMask
            return f.mBitsPerChannel != targetPhys.mBitsPerChannel
                || f.mBytesPerFrame != targetPhys.mBytesPerFrame
                || fWireFlags != tWireFlags
        }

        // Формируем список частот-кандидатов строго внутри целевого кварцевого семейства:
        // №1 — САМА целевая частота (`768 000` / `705 600 Гц`), чтобы экран ЦАП переключался сразу на целевую частоту без промежуточных ступеней!
        // Далее — убывающий резерв той же сетки только для старых ЦАП, где `AltSetting 2` (`24-bit`) ограничен `< targetSampleRateHz`.
        let sameFamilyFallbackRates: [Int] = is48kClockFamily(targetSampleRateHz)
            ? [384_000, 192_000, 96_000, 48_000]
            : [352_800, 176_400, 88_200, 44_100]
        var candidateRates: [Float64] = [targetRate]
        for r in sameFamilyFallbackRates where r < targetSampleRateHz {
            candidateRates.append(Float64(r))
        }

        for candidateRate in candidateRates {
            let altMatches = availablePhysicalFormats.filter { desc in
                rateMatches(desc, candidateRate) && isDistinctUSBAltSetting(desc.mFormat)
            }
            guard !altMatches.isEmpty else { continue }

            if preferNonMixable {
                if let nm24 = altMatches.first(where: { isNonMixable($0.mFormat) && $0.mFormat.mBitsPerChannel == 24 }) {
                    var a = nm24.mFormat; a.mSampleRate = candidateRate; return [a]
                }
                if let nmAlt = altMatches.first(where: { isNonMixable($0.mFormat) }) {
                    var a = nmAlt.mFormat; a.mSampleRate = candidateRate; return [a]
                }
            }
            if let mix24 = altMatches.first(where: { $0.mFormat.mBitsPerChannel == 24 }) {
                var a = mix24.mFormat; a.mSampleRate = candidateRate; return [a]
            }
            if let anyAlt = altMatches.first {
                var a = anyAlt.mFormat; a.mSampleRate = candidateRate; return [a]
            }
        }

        return []
    }

    @discardableResult
    internal func performUSBDoPToPCMBaseRateIOPrimerLocked(
        deviceID: AudioDeviceID,
        targetSampleRateHz: Int,
        preferNonMixable: Bool,
        priorWasDoP: Bool = false,
        ioProc: AudioDeviceIOProc
    ) -> Bool {
        let primaryStream = getOutputStreams(for: deviceID).first ?? 0
        guard primaryStream != 0 else { return false }
        let availPhys = getAvailablePhysicalFormats(for: primaryStream)
        let initialPhys = currentStreamFormat(for: primaryStream, selector: kAudioStreamPropertyPhysicalFormat)
        let stages = Self.selectUSBBaseRatePrimerStageASBDs(
            targetSampleRateHz: targetSampleRateHz,
            currentPhysicalASBD: initialPhys,
            priorWasDoP: priorWasDoP,
            availablePhysicalFormats: availPhys,
            preferNonMixable: preferNonMixable
        )
        guard !stages.isEmpty else { return false }

        var physAddr = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyPhysicalFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)

        let tickPtr = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
        tickPtr.initialize(to: 0)
        defer {
            tickPtr.deinitialize(count: 1)
            tickPtr.deallocate()
        }

        var completedAnyStage = false
        for (stageIdx, rawStageASBD) in stages.enumerated() {
            var primerASBD = rawStageASBD
            guard AudioObjectSetPropertyData(primaryStream, &physAddr, 0, nil, asbdSize, &primerASBD) == noErr else {
                continue
            }
            for _ in 0..<30 {
                let p = currentStreamFormat(for: primaryStream, selector: kAudioStreamPropertyPhysicalFormat)
                let v = currentStreamFormat(for: primaryStream, selector: kAudioStreamPropertyVirtualFormat)
                let pOk = p.map {
                    abs($0.mSampleRate - primerASBD.mSampleRate) <= 1.0
                        && $0.mBitsPerChannel == primerASBD.mBitsPerChannel
                        && $0.mFormatFlags == primerASBD.mFormatFlags
                } ?? false
                let vOk = v.map { abs($0.mSampleRate - primerASBD.mSampleRate) <= 1.0 } ?? false
                if pOk && vOk { break }
                usleep(6_000)
            }
            configureHardwareBufferFrameSize(deviceID: deviceID, sampleRateHz: Int(primerASBD.mSampleRate.rounded()))

            amr_atomic_store_u64_relaxed(tickPtr, 0)
            var primerProcID: AudioDeviceIOProcID?
            guard AudioDeviceCreateIOProcID(deviceID, ioProc, tickPtr, &primerProcID) == noErr,
                  let procID = primerProcID else {
                continue
            }
            var startStatus = AudioDeviceStart(deviceID, procID)
            if startStatus == 35 {
                usleep(80_000)
                startStatus = AudioDeviceStart(deviceID, procID)
            }
            guard startStatus == noErr else {
                AudioDeviceDestroyIOProcID(deviceID, procID)
                continue
            }

            let minWaitUs = 42_000
            let minTicks: UInt64 = 6
            let maxWaitUs = 180_000

            var waitedUs: Int = 0
            while waitedUs < maxWaitUs {
                usleep(3_000)
                waitedUs += 3_000
                let ticks = amr_atomic_load_u64_relaxed(tickPtr)
                if waitedUs >= minWaitUs && ticks >= minTicks {
                    break
                }
                if waitedUs >= 96_000 && ticks == 0 {
                    break
                }
            }
            let deliveredTicks = amr_atomic_load_u64_relaxed(tickPtr)
            AudioDeviceStop(deviceID, procID)
            AudioDeviceDestroyIOProcID(deviceID, procID)

            for _ in 0..<12 {
                if !Self.isDeviceCurrentlyRunningSomewhere(deviceID) {
                    break
                }
                usleep(6_000)
            }
            // На macOS 26 `performStopIO` (`0xe00002f0`) оставляет в XHCI кольце до `8 × 8 = 64 мс` предзапланированных
            // изохронных транзакций `AltSetting 2 (24-bit 0x54, 6 B/frame)` — ждём >= 75 мс на высоких частотах (>= 352.8 кГц),
            // чтобы 100% пакетов `AltSetting 2` ушли из USB-контроллера до переключения в `AltSetting 1 (32-bit 0x4c)`.
            usleep(targetSampleRateHz >= 352_800 ? 75_000 : 55_000)
            completedAnyStage = true
            NSLog(
                "[HALDeviceManager] 🧼 Completed USB UAC2 target-rate AltSetting IO primer stage %d/%d on device %u (stream %u): %.0f Hz (%u-bit 0x%x, %llu zero-PCM callbacks) before %d Hz SET_INTERFACE start",
                stageIdx + 1,
                stages.count,
                deviceID,
                primaryStream,
                primerASBD.mSampleRate,
                primerASBD.mBitsPerChannel,
                primerASBD.mFormatFlags,
                deliveredTicks,
                targetSampleRateHz
            )
        }
        return completedAnyStage
    }

    internal static func computeOptimalHardwareBufferFrameSize(
        sampleRateHz: Int,
        minFrames: Double,
        maxFrames: Double
    ) -> UInt32 {
        let preferredFrames: Int
        if sampleRateHz >= 705_600 {
            preferredFrames = 4096
        } else if sampleRateHz >= 176_400 {
            preferredFrames = 2048
        } else if sampleRateHz >= 88_200 {
            preferredFrames = 1024
        } else {
            preferredFrames = 512
        }
        let upperCap: Double = (sampleRateHz >= 705_600) ? 8192.0 : 4096.0
        let safeRangeMin = max(1.0, minFrames)
        let safeRangeMax = max(safeRangeMin, maxFrames)
        let minSafe = min(max(safeRangeMin, 256.0), safeRangeMax)
        let maxSafe = max(minSafe, min(safeRangeMax, upperCap))
        return UInt32(min(max(Double(preferredFrames), minSafe), maxSafe))
    }

    internal func configureHardwareBufferFrameSize(deviceID: AudioDeviceID, sampleRateHz: Int) {
        guard deviceID != 0 else { return }
        var rangeAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSizeRange,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var range = AudioValueRange(mMinimum: 64, mMaximum: 4096)
        var rangeSize = UInt32(MemoryLayout<AudioValueRange>.size)
        _ = AudioObjectGetPropertyData(deviceID, &rangeAddr, 0, nil, &rangeSize, &range)

        let clamped = Self.computeOptimalHardwareBufferFrameSize(
            sampleRateHz: sampleRateHz,
            minFrames: range.mMinimum,
            maxFrames: range.mMaximum
        )

        var bufAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var curFrames: UInt32 = 0
        var u32Size = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectGetPropertyData(deviceID, &bufAddr, 0, nil, &u32Size, &curFrames) == noErr, curFrames == clamped {
            return
        }
        var targetFrames = clamped
        _ = AudioObjectSetPropertyData(deviceID, &bufAddr, 0, nil, u32Size, &targetFrames)
    }

    // MARK: - Bit-Transparent DoP Controls & Mixable Format Restoration

    /// Гарантирует отсутствие аппаратного Mute и цифрового ослабления громкости (0.0 dB = 1.0) в UAC2 Feature Unit внешнего ЦАП/DDC в эксклюзивных режимах DoP и HQ NOS PCM (Hog Mode).
    internal func ensureBitTransparentHardwareControlsForDoPLocked(deviceID: AudioDeviceID) {
        guard deviceID != 0, !Self.isBuiltInDevice(deviceID) else { return }

        let elements: [UInt32] = [kAudioObjectPropertyElementMain, 1, 2]
        let u32Size = UInt32(MemoryLayout<UInt32>.size)
        let f32Size = UInt32(MemoryLayout<Float32>.size)

        for elem in elements {
            var muteAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: elem
            )
            var settableMute: DarwinBoolean = false
            if AudioObjectHasProperty(deviceID, &muteAddr),
               AudioObjectIsPropertySettable(deviceID, &muteAddr, &settableMute) == noErr,
               settableMute.boolValue {
                var muted: UInt32 = 0
                var sz = u32Size
                if AudioObjectGetPropertyData(deviceID, &muteAddr, 0, nil, &sz, &muted) == noErr, muted != 0 {
                    var unmute: UInt32 = 0
                    _ = AudioObjectSetPropertyData(deviceID, &muteAddr, 0, nil, u32Size, &unmute)
                }
            }

            var volAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: elem
            )
            var settableVol: DarwinBoolean = false
            if AudioObjectHasProperty(deviceID, &volAddr),
               AudioObjectIsPropertySettable(deviceID, &volAddr, &settableVol) == noErr,
               settableVol.boolValue {
                var curVol: Float32 = 1.0
                var sz = f32Size
                if AudioObjectGetPropertyData(deviceID, &volAddr, 0, nil, &sz, &curVol) == noErr, curVol < 0.999 {
                    if !savedOutputVolumes.contains(where: { $0.element == elem }) {
                        savedOutputVolumes.append((element: elem, scalar: curVol))
                    }
                    var unity: Float32 = 1.0
                    _ = AudioObjectSetPropertyData(deviceID, &volAddr, 0, nil, f32Size, &unity)
                    NSLog("[HALDeviceManager] 🔊 Set UAC2 hardware volume element %u to 1.0 (was %.3f) for bit-transparent Exclusive Hog/DoP output", elem, curVol)
                }
            }
        }
    }

    internal static func resolveSafeMixableRestoreRateHz(
        deviceID: AudioDeviceID,
        currentNominalRateHz: Float64,
        savedOriginalRateHz: Float64?,
        restoreOriginalSampleRate: Bool,
        preferredRestoreSampleRateHz: Double?
    ) -> Float64 {
        let supportedRates = CoreAudioDeviceManager.shared.availableSampleRates(deviceID: deviceID)
        let standardMixableRates = supportedRates.filter { $0 >= 44_100.0 && $0 <= 192_000.0 }
        let snapToMixable: (Double) -> Float64 = { candidate in
            let clamped = min(192_000.0, max(44_100.0, candidate))
            if let exact = standardMixableRates.first(where: { abs($0 - clamped) <= 1.0 }) {
                return Float64(exact)
            }
            if !standardMixableRates.isEmpty {
                let is48k = (Int(clamped.rounded()) % 48_000 == 0)
                let sameFamily = standardMixableRates.filter {
                    is48k ? (Int($0.rounded()) % 48_000 == 0) : (Int($0.rounded()) % 44_100 == 0)
                }
                if let bestFamily = sameFamily.min(by: { abs($0 - clamped) < abs($1 - clamped) }) {
                    return Float64(bestFamily)
                }
                if let nearest = standardMixableRates.min(by: { abs($0 - clamped) < abs($1 - clamped) }) {
                    return Float64(nearest)
                }
            }
            return Float64(clamped)
        }

        if let pref = preferredRestoreSampleRateHz, pref >= 44_100.0 {
            return snapToMixable(pref)
        }
        if restoreOriginalSampleRate, let orig = savedOriginalRateHz, orig >= 44_100.0, orig <= 192_000.0 {
            return snapToMixable(orig)
        }
        if let orig = savedOriginalRateHz, orig >= 44_100.0, orig <= 192_000.0, currentNominalRateHz > 192_000.0 {
            return snapToMixable(orig)
        }
        if currentNominalRateHz >= 44_100.0 && currentNominalRateHz <= 192_000.0 {
            return currentNominalRateHz
        }
        // Never leave a released USB UAC2 DAC stranded at 352.8..768 kHz DoP / HQ NOS carrier rates:
        // macOS Music.app AUHAL AudioConverter cannot resample standard PCM streams into 705.6/768 kHz.
        let is48kCarrier = (Int(currentNominalRateHz.rounded()) % 48_000 == 0)
        return snapToMixable(is48kCarrier ? 48_000.0 : 44_100.0)
    }

    internal static func selectMixableRestorePhysicalASBD(
        availablePhys: [AudioStreamRangedDescription],
        targetRestoreRate: Float64,
        preferredBitDepth: Int?,
        restoreOriginalSampleRate: Bool,
        savedOriginalPhysicalFormat: AudioStreamBasicDescription?
    ) -> AudioStreamBasicDescription? {
        if restoreOriginalSampleRate,
           let origPhys = savedOriginalPhysicalFormat,
           (origPhys.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0,
           abs(origPhys.mSampleRate - targetRestoreRate) <= 1.0,
           (preferredBitDepth == nil || Int(origPhys.mBitsPerChannel) == preferredBitDepth) {
            return origPhys
        }

        let mixableAtRate = availablePhys.filter { desc in
            let f = desc.mFormat
            let mixable = (f.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0
            let rateOk = targetRestoreRate >= (desc.mSampleRateRange.mMinimum - 1.0)
                && targetRestoreRate <= (desc.mSampleRateRange.mMaximum + 1.0)
            return f.mFormatID == kAudioFormatLinearPCM && mixable && rateOk
        }
        guard !mixableAtRate.isEmpty else { return nil }

        if let pref = preferredBitDepth, pref >= 16 {
            let wantBits = UInt32(pref)
            if let exact = mixableAtRate.first(where: { $0.mFormat.mBitsPerChannel == wantBits }) {
                var restorePhys = exact.mFormat
                restorePhys.mSampleRate = targetRestoreRate
                return restorePhys
            }
            if let minWider = mixableAtRate
                .filter({ $0.mFormat.mBitsPerChannel >= wantBits })
                .min(by: { $0.mFormat.mBitsPerChannel < $1.mFormat.mBitsPerChannel }) {
                var restorePhys = minWider.mFormat
                restorePhys.mSampleRate = targetRestoreRate
                return restorePhys
            }
        }

        if let mix24Plus = mixableAtRate.first(where: { $0.mFormat.mBitsPerChannel >= 24 }) {
            var restorePhys = mix24Plus.mFormat
            restorePhys.mSampleRate = targetRestoreRate
            return restorePhys
        }
        if let mixAny = mixableAtRate.first {
            var restorePhys = mixAny.mFormat
            restorePhys.mSampleRate = targetRestoreRate
            return restorePhys
        }
        return nil
    }

    internal func restoreMixableFormatAndControlsBeforeReleaseLocked(
        deviceID: AudioDeviceID,
        streamID: AudioStreamID,
        restoreOriginalSampleRate: Bool = false,
        preferredRestoreSampleRateHz: Double? = nil,
        preferredRestoreBitDepth: Int? = nil
    ) {
        guard deviceID != 0 else { return }

        // Восстанавливаем исходную аппаратную громкость, если меняли её для DoP
        if !savedOutputVolumes.isEmpty {
            let f32Size = UInt32(MemoryLayout<Float32>.size)
            for item in savedOutputVolumes {
                var volAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyVolumeScalar,
                    mScope: kAudioDevicePropertyScopeOutput,
                    mElement: item.element
                )
                var prev = item.scalar
                _ = AudioObjectSetPropertyData(deviceID, &volAddr, 0, nil, f32Size, &prev)
            }
            savedOutputVolumes.removeAll()
        }

        let effectiveStreamID = (streamID != 0) ? streamID : (getOutputStreams(for: deviceID).first ?? 0)
        let curNominal = Self.nominalSampleRate(deviceID: deviceID)
        let targetRestoreRate = Self.resolveSafeMixableRestoreRateHz(
            deviceID: deviceID,
            currentNominalRateHz: curNominal,
            savedOriginalRateHz: savedOriginalSampleRate,
            restoreOriginalSampleRate: restoreOriginalSampleRate,
            preferredRestoreSampleRateHz: preferredRestoreSampleRateHz
        )

        var rateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let rateSize = UInt32(MemoryLayout<Float64>.size)

        guard effectiveStreamID != 0 else {
            if abs(curNominal - targetRestoreRate) > 0.5 {
                var rateVal = targetRestoreRate
                if AudioObjectSetPropertyData(deviceID, &rateAddr, 0, nil, rateSize, &rateVal) == noErr {
                    for _ in 0..<35 {
                        if abs(Self.nominalSampleRate(deviceID: deviceID) - targetRestoreRate) <= 1.0 { break }
                        usleep(10_000)
                    }
                }
            }
            return
        }

        let asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var physAddr = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyPhysicalFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var virtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyVirtualFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let selectMixablePhysASBD: ([AudioStreamRangedDescription]) -> AudioStreamBasicDescription? = { availPhys in
            Self.selectMixableRestorePhysicalASBD(
                availablePhys: availPhys,
                targetRestoreRate: targetRestoreRate,
                preferredBitDepth: preferredRestoreBitDepth,
                restoreOriginalSampleRate: restoreOriginalSampleRate,
                savedOriginalPhysicalFormat: self.savedOriginalPhysicalFormat
            )
        }

        // 1. Строго сериализованный выход из Non-Mixable Integer (0x4c) сразу в целевую частоту и разрядность трека
        // (например 96.0 kHz / 24-bit Mixable 0x14), исключающий вторичный UAC2 SET_INTERFACE reset после отпускания Hog Mode!
        var physCommitted = false
        if var targetPhys = selectMixablePhysASBD(getAvailablePhysicalFormats(for: effectiveStreamID)) {
            let curPhys = currentStreamFormat(for: effectiveStreamID, selector: kAudioStreamPropertyPhysicalFormat)
            let alreadyMixableAtRateAndDepth = curPhys.map {
                ($0.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0
                    && abs($0.mSampleRate - targetRestoreRate) <= 1.0
                    && $0.mBitsPerChannel == targetPhys.mBitsPerChannel
                    && $0.mFormatFlags == targetPhys.mFormatFlags
            } ?? false
            if alreadyMixableAtRateAndDepth {
                physCommitted = true
            } else if AudioObjectSetPropertyData(effectiveStreamID, &physAddr, 0, nil, asbdSize, &targetPhys) == noErr {
                for _ in 0..<45 {
                    let p = currentStreamFormat(for: effectiveStreamID, selector: kAudioStreamPropertyPhysicalFormat)
                    let v = currentStreamFormat(for: effectiveStreamID, selector: kAudioStreamPropertyVirtualFormat)
                    let pOk = p.map {
                        ($0.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0
                            && abs($0.mSampleRate - targetRestoreRate) <= 1.0
                            && $0.mBitsPerChannel == targetPhys.mBitsPerChannel
                    } ?? false
                    let vOk = v.map {
                        ($0.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0
                            && abs($0.mSampleRate - targetRestoreRate) <= 1.0
                    } ?? false
                    if pOk && vOk {
                        physCommitted = true
                        break
                    }
                    usleep(10_000)
                }
            }
        }

        // 2. Если драйвер требует явного сброса NominalSampleRate перед выходом из высокочастотного контейнера 705.6/768 кГц
        if !physCommitted && abs(Self.nominalSampleRate(deviceID: deviceID) - targetRestoreRate) > 1.0 {
            var rateVal = targetRestoreRate
            if AudioObjectSetPropertyData(deviceID, &rateAddr, 0, nil, rateSize, &rateVal) == noErr {
                for _ in 0..<35 {
                    if abs(Self.nominalSampleRate(deviceID: deviceID) - targetRestoreRate) <= 1.0 { break }
                    usleep(10_000)
                }
            }
            if var retryPhys = selectMixablePhysASBD(getAvailablePhysicalFormats(for: effectiveStreamID)) {
                let curPhys = currentStreamFormat(for: effectiveStreamID, selector: kAudioStreamPropertyPhysicalFormat)
                let needsRetrySet = curPhys.map {
                    ($0.mFormatFlags & kAudioFormatFlagIsNonMixable) != 0
                        || abs($0.mSampleRate - targetRestoreRate) > 1.0
                        || $0.mBitsPerChannel != retryPhys.mBitsPerChannel
                } ?? true
                if needsRetrySet,
                   AudioObjectSetPropertyData(effectiveStreamID, &physAddr, 0, nil, asbdSize, &retryPhys) == noErr {
                    for _ in 0..<35 {
                        if let p = currentStreamFormat(for: effectiveStreamID, selector: kAudioStreamPropertyPhysicalFormat),
                           (p.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0,
                           abs(p.mSampleRate - targetRestoreRate) <= 1.0 {
                            break
                        }
                        usleep(10_000)
                    }
                }
            }
        }

        // 3. Доводим VirtualFormat в микшируемый Float32 ТОЛЬКО если AppleUSBAudioEngine ещё не переключил его автоматически
        let postPhysVirt = currentStreamFormat(for: effectiveStreamID, selector: kAudioStreamPropertyVirtualFormat)
        let virtAlreadyMixableFloat = postPhysVirt.map {
            ($0.mFormatFlags & kAudioFormatFlagIsFloat) != 0
                && ($0.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0
                && abs($0.mSampleRate - targetRestoreRate) <= 1.0
        } ?? false

        if !virtAlreadyMixableFloat {
            let candidateVirt: AudioStreamBasicDescription? = {
                if restoreOriginalSampleRate,
                   let origVirt = savedOriginalVirtualFormat,
                   (origVirt.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0,
                   abs(origVirt.mSampleRate - targetRestoreRate) <= 1.0 {
                    return origVirt
                }
                let availVirt = getAvailableVirtualFormats(for: effectiveStreamID)
                if let mixableFloatVirt = availVirt.first(where: { desc in
                    let f = desc.mFormat
                    let isFloatMixable = (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0
                        && (f.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0
                    let rateOk = targetRestoreRate >= (desc.mSampleRateRange.mMinimum - 1.0)
                        && targetRestoreRate <= (desc.mSampleRateRange.mMaximum + 1.0)
                    return f.mFormatID == kAudioFormatLinearPCM && isFloatMixable && rateOk
                }) {
                    var v = mixableFloatVirt.mFormat
                    v.mSampleRate = targetRestoreRate
                    return v
                }
                return nil
            }()

            if var restoreVirt = candidateVirt {
                var isVirtSettable: DarwinBoolean = false
                if AudioObjectIsPropertySettable(effectiveStreamID, &virtAddr, &isVirtSettable) == noErr,
                   isVirtSettable.boolValue,
                   AudioObjectSetPropertyData(effectiveStreamID, &virtAddr, 0, nil, asbdSize, &restoreVirt) == noErr {
                    for _ in 0..<35 {
                        if let v = currentStreamFormat(for: effectiveStreamID, selector: kAudioStreamPropertyVirtualFormat),
                           (v.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0,
                           abs(v.mSampleRate - targetRestoreRate) <= 1.0 {
                            break
                        }
                        usleep(10_000)
                    }
                }
            }
        }

        // 4. Возвращаем нормальный размер аппаратного буфера (512/1024 вместо 4096 от 705.6/768 кГц)
        configureHardwareBufferFrameSize(deviceID: deviceID, sampleRateHz: Int(targetRestoreRate.rounded()))

        // 5. Гарантируем, что аппаратный UAC2 Feature Unit Mute снят (`0`) после выхода из Non-Mixable / DoP
        if !Self.isBuiltInDevice(deviceID) {
            let u32Size = UInt32(MemoryLayout<UInt32>.size)
            for elem: UInt32 in [kAudioObjectPropertyElementMain, 1, 2] {
                var muteAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyMute,
                    mScope: kAudioDevicePropertyScopeOutput,
                    mElement: elem
                )
                var settableMute: DarwinBoolean = false
                if AudioObjectHasProperty(deviceID, &muteAddr),
                   AudioObjectIsPropertySettable(deviceID, &muteAddr, &settableMute) == noErr,
                   settableMute.boolValue {
                    var muted: UInt32 = 0
                    var sz = u32Size
                    if AudioObjectGetPropertyData(deviceID, &muteAddr, 0, nil, &sz, &muted) == noErr, muted != 0 {
                        var unmute: UInt32 = 0
                        _ = AudioObjectSetPropertyData(deviceID, &muteAddr, 0, nil, u32Size, &unmute)
                    }
                }
            }
        }

        let finalVirt = currentStreamFormat(for: effectiveStreamID, selector: kAudioStreamPropertyVirtualFormat)
        let finalPhys = currentStreamFormat(for: effectiveStreamID, selector: kAudioStreamPropertyPhysicalFormat)
        NSLog(
            "[HALDeviceManager] 🔄 Restored mixable stream %u on device %u: %.1f kHz (%u-bit, virtFlags=0x%x, physFlags=0x%x)",
            effectiveStreamID,
            deviceID,
            (finalVirt?.mSampleRate ?? Self.nominalSampleRate(deviceID: deviceID)) / 1000.0,
            finalPhys?.mBitsPerChannel ?? 0,
            finalVirt?.mFormatFlags ?? 0,
            finalPhys?.mFormatFlags ?? 0
        )
    }
}
