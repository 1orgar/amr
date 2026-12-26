//
//  AudioProcessTapService+StreamRingAndIOProc.swift
//  AMRMac
//
//  Real-Time CoreAudio IOProc Input Handler, Lock-Free Float32 Stream Ring Offload,
//  TPDF Dithered Quantization, Subscriber Chunk Dispatcher & Silence Fallback Generator.
//

import Foundation
import Accelerate
import CAtomicPrimitives
import CoreAudio
import os

extension AudioProcessTapService {

    // MARK: - Stream Format Verification & Zero-Allocation Linear PCM -> Float32 Conversion

    @inline(__always)
    internal static func isCanonicalNativeFloat32Stream(_ asbd: AudioStreamBasicDescription) -> Bool {
        return asbd.mFormatID == kAudioFormatLinearPCM
            && (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            && asbd.mBitsPerChannel == 32
            && (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) == 0
    }

    /// Zero-allocation RT-safe converter from arbitrary CoreAudio Linear PCM (`Int16`, `Int24` packed 3-byte,
    /// `Int24-in-32` high/low-aligned, `Int32`, `Float64`, Big-Endian `Float32`/integer, interleaved or non-interleaved)
    /// into normalized `[-1.0, +1.0]` planar `Float32`.
    /// Prevents integer-as-IEEE754-float reinterpretation blasts (`HQ NOS PCM` / `UPnP NOS` full-scale white noise)
    /// if `coreaudiod` transiently delivers non-`Float32` buffers during `CATapDescription` / `AUHAL` format negotiation.
    internal static func decodeArbitraryLinearPCMToPlanarFloat32(
        bufferList: UnsafeMutableAudioBufferListPointer,
        asbd: AudioStreamBasicDescription,
        dstLeft: UnsafeMutablePointer<Float>,
        dstRight: UnsafeMutablePointer<Float>,
        maxFrames: Int
    ) -> Int? {
        guard asbd.mFormatID == kAudioFormatLinearPCM, maxFrames > 0, !bufferList.isEmpty else {
            return nil
        }

        let flags = asbd.mFormatFlags
        let isFloat = (flags & kAudioFormatFlagIsFloat) != 0
        let isBigEndian = (flags & kAudioFormatFlagIsBigEndian) != 0
        let isAlignedHigh = (flags & kAudioFormatFlagIsAlignedHigh) != 0
        let isSignedInt = (flags & kAudioFormatFlagIsSignedInteger) != 0
        let isNonInterleaved = ((flags & kAudioFormatFlagIsNonInterleaved) != 0) || (bufferList.count >= 2)
        let bitsPerChannel = Int(asbd.mBitsPerChannel)
        guard bitsPerChannel > 0 else { return nil }

        let nominalChannelCount: Int = {
            if asbd.mChannelsPerFrame > 0 {
                return Int(asbd.mChannelsPerFrame)
            }
            if isNonInterleaved {
                return max(1, bufferList.count)
            }
            return max(1, Int(bufferList[0].mNumberChannels))
        }()

        let minSampleBytes = max(1, (bitsPerChannel + 7) / 8)
        let bytesPerSampleSlot: Int
        let interleavedFrameBytes: Int
        if isNonInterleaved {
            bytesPerSampleSlot = asbd.mBytesPerFrame > 0 ? Int(asbd.mBytesPerFrame) : minSampleBytes
            interleavedFrameBytes = bytesPerSampleSlot
        } else {
            let fb = asbd.mBytesPerFrame > 0 ? Int(asbd.mBytesPerFrame) : (nominalChannelCount * minSampleBytes)
            interleavedFrameBytes = fb
            bytesPerSampleSlot = max(1, fb / max(1, nominalChannelCount))
        }
        guard bytesPerSampleSlot >= minSampleBytes else { return nil }

        enum SampleEncoding {
            case float32(bigEndian: Bool)
            case float64(bigEndian: Bool)
            case int16(bigEndian: Bool, signed: Bool)
            case int24Packed(bigEndian: Bool, signed: Bool)
            case intIn32(bigEndian: Bool, signed: Bool, leftShiftToMSB: UInt32)
            case int8(signed: Bool)
        }

        let encoding: SampleEncoding
        if isFloat {
            if bitsPerChannel == 32 && bytesPerSampleSlot >= 4 {
                encoding = .float32(bigEndian: isBigEndian)
            } else if bitsPerChannel == 64 && bytesPerSampleSlot >= 8 {
                encoding = .float64(bigEndian: isBigEndian)
            } else {
                return nil
            }
        } else {
            switch bytesPerSampleSlot {
            case 1 where bitsPerChannel <= 8:
                encoding = .int8(signed: isSignedInt)
            case 2 where bitsPerChannel <= 16:
                encoding = .int16(bigEndian: isBigEndian, signed: isSignedInt)
            case 3 where bitsPerChannel <= 24:
                encoding = .int24Packed(bigEndian: isBigEndian, signed: isSignedInt)
            case 4 where bitsPerChannel <= 32:
                let shift: UInt32 = (bitsPerChannel >= 32 || isAlignedHigh) ? 0 : UInt32(32 - bitsPerChannel)
                encoding = .intIn32(bigEndian: isBigEndian, signed: isSignedInt, leftShiftToMSB: shift)
            default:
                return nil
            }
        }

        @inline(__always)
        func decodeOneSample(_ ptr: UnsafePointer<UInt8>) -> Float {
            switch encoding {
            case .float32(let be):
                let raw = UnsafeRawPointer(ptr).loadUnaligned(as: UInt32.self)
                let word = be ? UInt32(bigEndian: raw) : UInt32(littleEndian: raw)
                return Float(bitPattern: word)
            case .float64(let be):
                let raw = UnsafeRawPointer(ptr).loadUnaligned(as: UInt64.self)
                let word = be ? UInt64(bigEndian: raw) : UInt64(littleEndian: raw)
                return Float(Double(bitPattern: word))
            case .int16(let be, let signed):
                let raw = UnsafeRawPointer(ptr).loadUnaligned(as: UInt16.self)
                let word = be ? UInt16(bigEndian: raw) : UInt16(littleEndian: raw)
                if signed {
                    return Float(Int16(bitPattern: word)) * (1.0 / 32_768.0)
                } else {
                    return (Float(word) - 32_768.0) * (1.0 / 32_768.0)
                }
            case .int24Packed(let be, let signed):
                let u24: UInt32 = be
                    ? ((UInt32(ptr[0]) << 16) | (UInt32(ptr[1]) << 8) | UInt32(ptr[2]))
                    : (UInt32(ptr[0]) | (UInt32(ptr[1]) << 8) | (UInt32(ptr[2]) << 16))
                if signed {
                    let s32 = Int32(bitPattern: u24 << 8)
                    return Float(Double(s32) * (1.0 / 2_147_483_648.0))
                } else {
                    return (Float(u24) - 8_388_608.0) * (1.0 / 8_388_608.0)
                }
            case .intIn32(let be, let signed, let leftShift):
                let raw = UnsafeRawPointer(ptr).loadUnaligned(as: UInt32.self)
                let word = (be ? UInt32(bigEndian: raw) : UInt32(littleEndian: raw)) << leftShift
                if signed {
                    let s32 = Int32(bitPattern: word)
                    return Float(Double(s32) * (1.0 / 2_147_483_648.0))
                } else {
                    return Float((Double(word) - 2_147_483_648.0) * (1.0 / 2_147_483_648.0))
                }
            case .int8(let signed):
                let b = ptr[0]
                if signed {
                    return Float(Int8(bitPattern: b)) * (1.0 / 128.0)
                } else {
                    return (Float(b) - 128.0) * (1.0 / 128.0)
                }
            }
        }

        if isNonInterleaved {
            if bufferList.count >= 2 {
                guard let rawL = bufferList[0].mData, let rawR = bufferList[1].mData else { return nil }
                let framesL = Int(bufferList[0].mDataByteSize) / bytesPerSampleSlot
                let framesR = Int(bufferList[1].mDataByteSize) / bytesPerSampleSlot
                let frames = min(maxFrames, min(framesL, framesR))
                guard frames > 0 else { return 0 }
                let ptrL = rawL.assumingMemoryBound(to: UInt8.self)
                let ptrR = rawR.assumingMemoryBound(to: UInt8.self)
                for i in 0..<frames {
                    let off = i * bytesPerSampleSlot
                    dstLeft[i] = decodeOneSample(ptrL.advanced(by: off))
                    dstRight[i] = decodeOneSample(ptrR.advanced(by: off))
                }
                return frames
            } else {
                guard let raw0 = bufferList[0].mData else { return nil }
                let frames = min(maxFrames, Int(bufferList[0].mDataByteSize) / bytesPerSampleSlot)
                guard frames > 0 else { return 0 }
                let ptr0 = raw0.assumingMemoryBound(to: UInt8.self)
                for i in 0..<frames {
                    let s = decodeOneSample(ptr0.advanced(by: i * bytesPerSampleSlot))
                    dstLeft[i] = s
                    dstRight[i] = s
                }
                return frames
            }
        } else {
            guard let raw0 = bufferList[0].mData, interleavedFrameBytes >= bytesPerSampleSlot else { return nil }
            let frames = min(maxFrames, Int(bufferList[0].mDataByteSize) / interleavedFrameBytes)
            guard frames > 0 else { return 0 }
            let ptr0 = raw0.assumingMemoryBound(to: UInt8.self)
            let hasRight = (nominalChannelCount >= 2) && (interleavedFrameBytes >= 2 * bytesPerSampleSlot)
            for i in 0..<frames {
                let frameBase = ptr0.advanced(by: i * interleavedFrameBytes)
                let l = decodeOneSample(frameBase)
                let r = hasRight ? decodeOneSample(frameBase.advanced(by: bytesPerSampleSlot)) : l
                dstLeft[i] = l
                dstRight[i] = r
            }
            return frames
        }
    }

    // MARK: - CoreAudio Audio Processing (Zero Heap Allocations, Zero Heavy DSP in RT IOProc)

    internal func processCoreAudioInput(inInputData: UnsafePointer<AudioBufferList>) {
        let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        guard !bufferList.isEmpty else { return }

        let nowUptimeNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        os_unfair_lock_lock(&mutingGuardSpinLock)
        let hasStreamSubscribers = hasActiveSubscribersFlag
        if transientCrossGridMuteDeadlineNs != 0 && nowUptimeNs >= transientCrossGridMuteDeadlineNs {
            transientCrossGridMuteDeadlineNs = 0
        }
        if midTrackRelatchMuteDeadlineNs != 0 && nowUptimeNs >= midTrackRelatchMuteDeadlineNs {
            midTrackRelatchMuteDeadlineNs = 0
        }
        if suppressPreDecoderDeadlineNs != 0 && nowUptimeNs >= suppressPreDecoderDeadlineNs {
            suppressPreDecoderAudioUntilRelatchFlag = false
            suppressPreDecoderDeadlineNs = 0
        }
        let isMidTrackRelatchMuted = (midTrackRelatchMuteDeadlineNs != 0)
        let isZeroFillGuard = isMutingGuardZeroFill
            || (transientCrossGridMuteDeadlineNs != 0 && nowUptimeNs < transientCrossGridMuteDeadlineNs)
        let isPreDecoderSuppressed = suppressPreDecoderAudioUntilRelatchFlag
        let awaitingPostDecoderRelatch = isAwaitingPostDecoderTapRelatchFlag
        let awaitingLiveDecoderLog = relatchAwaitingLiveDecoderLogFlag
        let isClockAnchored = _isClockAnchoredActiveTap
        let hasASBD = hasActiveInputStreamASBD
        let streamASBD = activeInputStreamASBD
        os_unfair_lock_unlock(&mutingGuardSpinLock)

        if isMidTrackRelatchMuted {
            // While `AQMEIO_HAL` executes `set clock device (null)` for a cross-rate gapless prebuffer (`Prove -> Mad World` at 1:40),
            // drop torn `HALS_MultiTap` input frames before they can reach `captureRingBuffer` or `RoomAcousticService`;
            // `AudioEngineController.realtimePipelineLoop` paces `C¹`-smooth UPOLS hold tiles to keep the 150 ms output cushion full.
            if hasStreamSubscribers && !AudioEngineController.shared.isActivePipelineHook {
                let b0Bytes = Int(bufferList[0].mDataByteSize)
                let estFrames = max(64, min(4096, b0Bytes > 0 ? (b0Bytes / MemoryLayout<Float>.size) : (sampleRate / 100)))
                if streamFloatRingBuffer.writeZeros(frameCount: estFrames) > 0 {
                    streamDrainSignalSource.add(data: 1)
                }
            }
            return
        }

        var queuedStreamFrames = false
        var processedFrames = 0
        var blockPeakAbs: Float = 0.0
        var detectedFormatDriftInIOProc = false
        var shouldSignalPostDecoderRelatch = false

        var convertedPlanarFrames: Int? = nil
        if hasASBD && !Self.isCanonicalNativeFloat32Stream(streamASBD) {
            detectedFormatDriftInIOProc = true
            if let decoded = Self.decodeArbitraryLinearPCMToPlanarFloat32(
                bufferList: bufferList,
                asbd: streamASBD,
                dstLeft: rtConvertScratchL,
                dstRight: rtConvertScratchR,
                maxFrames: Self.rtConvertScratchFrames
            ) {
                guard decoded > 0 else {
                    tapControlSignalSource.or(data: Self.tapControlSignalFormatDriftDetected)
                    return
                }
                convertedPlanarFrames = decoded
            } else {
                let fallbackFrames = max(64, min(4096, sampleRate / 100))
                AudioEngineController.shared.feedZeroFramesFromTap(frames: fallbackFrames)
                if hasStreamSubscribers && streamFloatRingBuffer.writeZeros(frameCount: fallbackFrames) > 0 {
                    streamDrainSignalSource.add(data: 1)
                }
                tapControlSignalSource.or(data: Self.tapControlSignalFormatDriftDetected)
                return
            }
        }

        if convertedPlanarFrames != nil || (bufferList.count >= 2 && bufferList[0].mData != nil && bufferList[1].mData != nil) {
            let leftPtr: UnsafePointer<Float>
            let rightPtr: UnsafePointer<Float>
            let frameCount: Int
            var misalignedByteSize = false

            if let converted = convertedPlanarFrames {
                leftPtr = UnsafePointer(rtConvertScratchL)
                rightPtr = UnsafePointer(rtConvertScratchR)
                frameCount = converted
            } else {
                let b0Bytes = Int(bufferList[0].mDataByteSize)
                let b1Bytes = Int(bufferList[1].mDataByteSize)
                if (b0Bytes & 3) != 0 || (b1Bytes & 3) != 0 {
                    misalignedByteSize = true
                    detectedFormatDriftInIOProc = true
                }
                frameCount = min(b0Bytes, b1Bytes) / MemoryLayout<Float>.size
                guard frameCount > 0, let lRaw = bufferList[0].mData, let rRaw = bufferList[1].mData else { return }
                leftPtr = UnsafePointer(lRaw.assumingMemoryBound(to: Float.self))
                rightPtr = UnsafePointer(rRaw.assumingMemoryBound(to: Float.self))
            }
            processedFrames = frameCount

            var rawPeak: Float = 0.0
            let isCorruptBuffer: Bool
            if misalignedByteSize {
                isCorruptBuffer = true
            } else {
                var peakL: Float = 0.0
                var peakR: Float = 0.0
                var sumL: Float = 0.0
                var sumR: Float = 0.0
                vDSP_maxmgv(leftPtr, 1, &peakL, vDSP_Length(frameCount))
                vDSP_maxmgv(rightPtr, 1, &peakR, vDSP_Length(frameCount))
                // На ARM64 NEON `vDSP_maxmgv` (`FMAXNM`) игнорирует одиночные `NaN`, тогда как `vDSP_sve` (`FADD`)
                // детерминированно пропагирует любой `NaN` / `±Inf` за ~80 нс без ветвлений.
                vDSP_sve(leftPtr, 1, &sumL, vDSP_Length(frameCount))
                vDSP_sve(rightPtr, 1, &sumR, vDSP_Length(frameCount))
                rawPeak = max(peakL, peakR)
                isCorruptBuffer = !sumL.isFinite || !sumR.isFinite || !rawPeak.isFinite || rawPeak > 8.0
            }

            if awaitingPostDecoderRelatch && !isCorruptBuffer && rawPeak > 1.0e-7 {
                os_unfair_lock_lock(&mutingGuardSpinLock)
                hasObservedNonZeroPreRelatchInputFlag = true
                if suppressPreDecoderAudioUntilRelatchFlag && suppressPreDecoderDeadlineNs == 0 {
                    suppressPreDecoderDeadlineNs = nowUptimeNs &+ 1_800_000_000
                }
                os_unfair_lock_unlock(&mutingGuardSpinLock)
                // If waiting for `GenericDecoder` (`awaitingLiveDecoderLog == true`), keep muting pre-decoder torn frames
                // without burning the relatch early until `notifyLiveTrackDecoderConfirmed` arrives (or the 1.8s deadline expires).
                // If `GenericDecoder` ALREADY logged before `startCaptureInternal` (`awaitingLiveDecoderLog == false`, exact
                // `Judgement 44.1 kHz -> WINNER 96.0 kHz` case), signal post-resume relatch immediately while muting pre-relatch noise!
                if !awaitingLiveDecoderLog || !isPreDecoderSuppressed {
                    shouldSignalPostDecoderRelatch = true
                }
            }
            let forceSilentBlock = isZeroFillGuard || isPreDecoderSuppressed || isCorruptBuffer
            blockPeakAbs = forceSilentBlock ? 0.0 : rawPeak

            let silentRun: Int
            os_unfair_lock_lock(&silenceSpinLock)
            if blockPeakAbs > 1.0e-7 {
                consecutiveSilentTapBlocks = 0
                silentRun = 0
            } else {
                consecutiveSilentTapBlocks &+= 1
                silentRun = consecutiveSilentTapBlocks
            }
            os_unfair_lock_unlock(&silenceSpinLock)

            // Skip FFT / EBU R128 / TruePeak & WLED biquads after ~48 consecutive pure-zero blocks (~500 ms paused/stopped, allowing smooth RTA decay)
            let shouldFeedPassiveTelemetry = (silentRun <= 48) && !isCorruptBuffer && !isPreDecoderSuppressed
            if shouldFeedPassiveTelemetry {
                SpectralIntegrityAnalyzer.shared.processNonInterleavedFloatFrames(
                    left: leftPtr,
                    right: rightPtr,
                    frameCount: frameCount
                )
            }
            if forceSilentBlock {
                AudioEngineController.shared.feedZeroFramesFromTap(frames: frameCount)
            } else {
                amr_sdmp_push_planar_f32(0, UInt32(max(44_100, self.sampleRate)), leftPtr, rightPtr, Int32(frameCount))
                AudioEngineController.shared.feedPlanarFloat32FromTap(
                    left: leftPtr,
                    right: rightPtr,
                    frames: frameCount,
                    peakAbs: blockPeakAbs
                )
            }
            let currentRate = self.sampleRate
            if !forceSilentBlock {
                RoomAcousticService.shared.feedLocalPassthroughPlanarFloat32(
                    left: leftPtr,
                    right: rightPtr,
                    frames: frameCount,
                    sampleRate: currentRate
                )
            }
            if forceSilentBlock {
                WLEDDDPController.shared.notifyRealTimeTapSilence(
                    frameCount: frameCount,
                    sampleRate: currentRate
                )
            } else if shouldFeedPassiveTelemetry {
                WLEDDDPController.shared.feedRealTimePlanarFloat32(
                    left: leftPtr,
                    right: rightPtr,
                    frameCount: frameCount,
                    sampleRate: currentRate
                )
            } else {
                WLEDDDPController.shared.notifyRealTimeTapAliveWhileSilent()
            }

            if hasStreamSubscribers {
                if forceSilentBlock || RoomAcousticService.shared.isTestSignalPlaying {
                    queuedStreamFrames = streamFloatRingBuffer.writeZeros(frameCount: frameCount) > 0
                } else {
                    queuedStreamFrames = streamFloatRingBuffer.writePlanar(
                        left: leftPtr,
                        right: rightPtr,
                        frameCount: frameCount
                    ) > 0
                }
            }
        } else if let firstBuffer = bufferList.first, let rawData = firstBuffer.mData {
            // Interleaved audio (Buffer 0: L, R, ... or mono/multichannel)
            let byteCount = Int(firstBuffer.mDataByteSize)
            let srcChannels = max(1, Int(firstBuffer.mNumberChannels))
            let misalignedByteSize = (byteCount % (MemoryLayout<Float>.size * srcChannels)) != 0
            if misalignedByteSize {
                detectedFormatDriftInIOProc = true
            }
            let floatCount = byteCount / MemoryLayout<Float>.size
            let frameCount = floatCount / srcChannels
            guard frameCount > 0 else { return }

            let floatPtr = rawData.assumingMemoryBound(to: Float.self)
            processedFrames = frameCount
            let totalSamples = vDSP_Length(frameCount * srcChannels)
            var rawPeak: Float = 0.0
            let isCorruptBuffer: Bool
            if misalignedByteSize {
                isCorruptBuffer = true
            } else {
                var sumAll: Float = 0.0
                vDSP_maxmgv(floatPtr, 1, &rawPeak, totalSamples)
                vDSP_sve(floatPtr, 1, &sumAll, totalSamples)
                isCorruptBuffer = !sumAll.isFinite || !rawPeak.isFinite || rawPeak > 8.0
            }

            if awaitingPostDecoderRelatch && !isCorruptBuffer && rawPeak > 1.0e-7 {
                os_unfair_lock_lock(&mutingGuardSpinLock)
                hasObservedNonZeroPreRelatchInputFlag = true
                if suppressPreDecoderAudioUntilRelatchFlag && suppressPreDecoderDeadlineNs == 0 {
                    suppressPreDecoderDeadlineNs = nowUptimeNs &+ 1_800_000_000
                }
                os_unfair_lock_unlock(&mutingGuardSpinLock)
                // If waiting for `GenericDecoder` (`awaitingLiveDecoderLog == true`), keep muting pre-decoder torn frames
                // without burning the relatch early until `notifyLiveTrackDecoderConfirmed` arrives (or the 1.8s deadline expires).
                // If `GenericDecoder` ALREADY logged before `startCaptureInternal` (`awaitingLiveDecoderLog == false`, exact
                // `Judgement 44.1 kHz -> WINNER 96.0 kHz` case), signal post-resume relatch immediately while muting pre-relatch noise!
                if !awaitingLiveDecoderLog || !isPreDecoderSuppressed {
                    shouldSignalPostDecoderRelatch = true
                }
            }
            let forceSilentBlock = isZeroFillGuard || isPreDecoderSuppressed || isCorruptBuffer
            blockPeakAbs = forceSilentBlock ? 0.0 : rawPeak

            let silentRun: Int
            os_unfair_lock_lock(&silenceSpinLock)
            if blockPeakAbs > 1.0e-7 {
                consecutiveSilentTapBlocks = 0
                silentRun = 0
            } else {
                consecutiveSilentTapBlocks &+= 1
                silentRun = consecutiveSilentTapBlocks
            }
            os_unfair_lock_unlock(&silenceSpinLock)

            let shouldFeedPassiveTelemetry = (silentRun <= 48) && !isCorruptBuffer && !isPreDecoderSuppressed
            if shouldFeedPassiveTelemetry {
                SpectralIntegrityAnalyzer.shared.processInterleavedFloatFrames(
                    interleaved: floatPtr,
                    floatCount: frameCount * srcChannels,
                    channels: srcChannels
                )
            }
            if forceSilentBlock {
                AudioEngineController.shared.feedZeroFramesFromTap(frames: frameCount)
            } else {
                amr_sdmp_push_interleaved_f32(0, UInt32(max(44_100, self.sampleRate)), floatPtr, Int32(srcChannels), Int32(frameCount))
                AudioEngineController.shared.feedInterleavedFloat32FromTap(
                    interleaved: floatPtr,
                    frames: frameCount,
                    channels: srcChannels,
                    peakAbs: blockPeakAbs
                )
            }
            let currentRate = self.sampleRate
            if !forceSilentBlock {
                RoomAcousticService.shared.feedLocalPassthroughInterleavedFloat32(
                    interleaved: floatPtr,
                    frames: frameCount,
                    channels: srcChannels,
                    sampleRate: currentRate
                )
            }
            if forceSilentBlock {
                WLEDDDPController.shared.notifyRealTimeTapSilence(
                    frameCount: frameCount,
                    sampleRate: currentRate
                )
            } else if shouldFeedPassiveTelemetry {
                WLEDDDPController.shared.feedRealTimeInterleavedFloat32(
                    interleaved: floatPtr,
                    frameCount: frameCount,
                    channels: srcChannels,
                    sampleRate: currentRate
                )
            } else {
                WLEDDDPController.shared.notifyRealTimeTapAliveWhileSilent()
            }

            if hasStreamSubscribers {
                if forceSilentBlock || RoomAcousticService.shared.isTestSignalPlaying {
                    queuedStreamFrames = streamFloatRingBuffer.writeZeros(frameCount: frameCount) > 0
                } else {
                    queuedStreamFrames = streamFloatRingBuffer.writeInterleaved(
                        interleaved: floatPtr,
                        frameCount: frameCount,
                        channels: srcChannels
                    ) > 0
                }
            }
        } else {
            return
        }

        let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9
        var shouldSuspendMutedPassthrough = false
        var shouldRebindZeroedDSPTap = false
        var shouldNotifyNonZeroSignal = false
        let isAnalyzerPlaying = SpectralIntegrityAnalyzer.shared.isPlaying

        let awaitingTrackDecoder = BitPerfectLogMonitor.shared.isAwaitingLiveDecoderStartup
        os_unfair_lock_lock(&silenceSpinLock)
        lastAudioReceivedTimeMono = nowMono
        autoHealCount = 0
        if blockPeakAbs > 1.0e-7 {
            lastNonZeroAudioTimeMono = nowMono
            mutedZeroSignalAccumulatedSec = 0.0
            dspZeroSignalAccumulatedSec = 0.0
            zeroedDSPTapRebindCountForCurrentCycle = 0
            hasDeliveredNonZeroAudioForCurrentTapCycle = true
            shouldNotifyNonZeroSignal = true
        } else if processedFrames > 0 && !isZeroFillGuard && !isPreDecoderSuppressed {
            let blockDurSec = Double(processedFrames) / Double(max(44_100, sampleRate))
            if isTapMuted && isAnalyzerPlaying {
                mutedZeroSignalAccumulatedSec += blockDurSec
                if mutedZeroSignalAccumulatedSec >= 1.6 {
                    mutedZeroSignalAccumulatedSec = 0.0
                    shouldSuspendMutedPassthrough = true
                }
            } else {
                mutedZeroSignalAccumulatedSec = 0.0
            }
            // Never accumulate blind zero-signal rebind timeout on a stream-scoped, clock-anchored tap
            // (`isClockAnchored == true` on `AMRHiResBridge` stream 0): silence during 1.5..4s FairPlay HLS 96/192 kHz
            // segment startup or a quiet track intro (`Judgement -> しるし`) is genuine silence, and tearing down the tap
            // mid-playback unmutes Music.app (`RemoveMuter`) and hot-attaches onto an active `AQMEIO_HAL` render loop.
            let canCheckZeroedCycle = !isClockAnchored && (isTapMuted || isAnalyzerPlaying)
            let rebindThresholdSec: Double = isTapMuted ? 0.95 : 1.15
            if canCheckZeroedCycle
                && blockPeakAbs <= 1.0e-8
                && !hasDeliveredNonZeroAudioForCurrentTapCycle
                && !awaitingTrackDecoder
                && (nowMono - lastTapCaptureStartMono) <= 12.0
                && zeroedDSPTapRebindCountForCurrentCycle < 2 {
                dspZeroSignalAccumulatedSec += blockDurSec
                if dspZeroSignalAccumulatedSec >= rebindThresholdSec {
                    dspZeroSignalAccumulatedSec = 0.0
                    shouldRebindZeroedDSPTap = true
                }
            } else {
                dspZeroSignalAccumulatedSec = 0.0
            }
        } else {
            mutedZeroSignalAccumulatedSec = 0.0
            dspZeroSignalAccumulatedSec = 0.0
        }
        os_unfair_lock_unlock(&silenceSpinLock)

        var controlFlags: UInt = 0
        if shouldNotifyNonZeroSignal && RoomAcousticService.shared.isSuspendedDueToZeroedTap {
            controlFlags |= Self.tapControlSignalNonZeroDetected
        } else if shouldSuspendMutedPassthrough && RoomAcousticService.shared.isLocalPassthroughEQActive {
            controlFlags |= Self.tapControlSignalSuspendZeroedPassthrough
        }
        if shouldRebindZeroedDSPTap
            && (AudioEngineController.shared.isActivePipelineHook || DLNADiscoveryManager.shared.hasActiveRenderer || isAnalyzerPlaying) {
            controlFlags |= Self.tapControlSignalRebindZeroedDSPTap
        }
        if detectedFormatDriftInIOProc {
            controlFlags |= Self.tapControlSignalFormatDriftDetected
        }
        if shouldSignalPostDecoderRelatch {
            controlFlags |= Self.tapControlSignalPostDecoderRelatch
        }
        if controlFlags != 0 {
            tapControlSignalSource.or(data: controlFlags)
        }

        if queuedStreamFrames {
            streamDrainSignalSource.add(data: 1)
        }
    }

    // MARK: - TPDF Dither PRNG & PCM Quantization

    @inline(__always)
    internal static func nextUniformFloat(_ state: inout UInt64) -> Float {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        let mixed = state &* 0x2545_F491_4F6C_DD1D
        return Float(mixed >> 40) * (1.0 / 16_777_216.0)
    }

    @inline(__always)
    internal static func nextTPDFSample(_ state: inout UInt64) -> Float {
        let u1 = nextUniformFloat(&state)
        let u2 = nextUniformFloat(&state)
        return u1 - u2
    }

    internal static var isAnyStreamPreDSPEnabled: Bool {
        let hasRoomEQ = RoomAcousticService.shared.isCorrectionEnabled && RoomAcousticService.shared.activeProfile != nil
        let hasDRC = LateNightDRCService.shared.isEnabled
        let hasRestoration = MasteringRestorationService.shared.isAnyEnabled
        return hasRoomEQ || hasDRC || hasRestoration
    }

    @inline(__always)
    internal func quantizeScratchTileToPCMBytes(
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        tileCount: Int,
        bitDepth: Int,
        dstPtr: UnsafeMutablePointer<UInt8>,
        dstIdx: inout Int,
        enableTPDFDither: Bool = false
    ) {
        var seedL = ditherSeedL
        var seedR = ditherSeedR
        defer {
            ditherSeedL = seedL
            ditherSeedR = seedR
        }

        if bitDepth == 16 {
            if enableTPDFDither {
                for i in 0..<tileCount {
                    let leftFloat = max(-1.0, min(1.0, left[i]))
                    let rightFloat = max(-1.0, min(1.0, right[i]))
                    let dL = Self.nextTPDFSample(&seedL)
                    let dR = Self.nextTPDFSample(&seedR)

                    let leftInt32 = max(-32_768, min(32_767, Int32((leftFloat * 32_768.0 + dL).rounded())))
                    let leftBits = UInt16(bitPattern: Int16(truncatingIfNeeded: leftInt32))
                    dstPtr[dstIdx] = UInt8(truncatingIfNeeded: leftBits)
                    dstPtr[dstIdx + 1] = UInt8(truncatingIfNeeded: leftBits >> 8)
                    dstIdx += 2

                    let rightInt32 = max(-32_768, min(32_767, Int32((rightFloat * 32_768.0 + dR).rounded())))
                    let rightBits = UInt16(bitPattern: Int16(truncatingIfNeeded: rightInt32))
                    dstPtr[dstIdx] = UInt8(truncatingIfNeeded: rightBits)
                    dstPtr[dstIdx + 1] = UInt8(truncatingIfNeeded: rightBits >> 8)
                    dstIdx += 2
                }
            } else {
                for i in 0..<tileCount {
                    let leftFloat = max(-1.0, min(1.0, left[i]))
                    let rightFloat = max(-1.0, min(1.0, right[i]))
                    let leftInt32 = max(-32_768, min(32_767, Int32((leftFloat * 32_768.0).rounded())))
                    let leftBits = UInt16(bitPattern: Int16(truncatingIfNeeded: leftInt32))
                    dstPtr[dstIdx] = UInt8(truncatingIfNeeded: leftBits)
                    dstPtr[dstIdx + 1] = UInt8(truncatingIfNeeded: leftBits >> 8)
                    dstIdx += 2

                    let rightInt32 = max(-32_768, min(32_767, Int32((rightFloat * 32_768.0).rounded())))
                    let rightBits = UInt16(bitPattern: Int16(truncatingIfNeeded: rightInt32))
                    dstPtr[dstIdx] = UInt8(truncatingIfNeeded: rightBits)
                    dstPtr[dstIdx + 1] = UInt8(truncatingIfNeeded: rightBits >> 8)
                    dstIdx += 2
                }
            }
        } else {
            if enableTPDFDither {
                for i in 0..<tileCount {
                    let leftFloat = max(-1.0, min(1.0, left[i]))
                    let rightFloat = max(-1.0, min(1.0, right[i]))
                    let dL = Self.nextTPDFSample(&seedL)
                    let dR = Self.nextTPDFSample(&seedR)

                    let leftInt32 = max(-8_388_608, min(8_388_607, Int32((leftFloat * 8_388_608.0 + dL).rounded())))
                    let leftBits = UInt32(bitPattern: leftInt32)
                    dstPtr[dstIdx] = UInt8(truncatingIfNeeded: leftBits)
                    dstPtr[dstIdx + 1] = UInt8(truncatingIfNeeded: leftBits >> 8)
                    dstPtr[dstIdx + 2] = UInt8(truncatingIfNeeded: leftBits >> 16)
                    dstIdx += 3

                    let rightInt32 = max(-8_388_608, min(8_388_607, Int32((rightFloat * 8_388_608.0 + dR).rounded())))
                    let rightBits = UInt32(bitPattern: rightInt32)
                    dstPtr[dstIdx] = UInt8(truncatingIfNeeded: rightBits)
                    dstPtr[dstIdx + 1] = UInt8(truncatingIfNeeded: rightBits >> 8)
                    dstPtr[dstIdx + 2] = UInt8(truncatingIfNeeded: rightBits >> 16)
                    dstIdx += 3
                }
            } else {
                for i in 0..<tileCount {
                    let leftFloat = max(-1.0, min(1.0, left[i]))
                    let rightFloat = max(-1.0, min(1.0, right[i]))
                    let leftInt32 = max(-8_388_608, min(8_388_607, Int32((leftFloat * 8_388_608.0).rounded())))
                    let leftBits = UInt32(bitPattern: leftInt32)
                    dstPtr[dstIdx] = UInt8(truncatingIfNeeded: leftBits)
                    dstPtr[dstIdx + 1] = UInt8(truncatingIfNeeded: leftBits >> 8)
                    dstPtr[dstIdx + 2] = UInt8(truncatingIfNeeded: leftBits >> 16)
                    dstIdx += 3

                    let rightInt32 = max(-8_388_608, min(8_388_607, Int32((rightFloat * 8_388_608.0).rounded())))
                    let rightBits = UInt32(bitPattern: rightInt32)
                    dstPtr[dstIdx] = UInt8(truncatingIfNeeded: rightBits)
                    dstPtr[dstIdx + 1] = UInt8(truncatingIfNeeded: rightBits >> 8)
                    dstPtr[dstIdx + 2] = UInt8(truncatingIfNeeded: rightBits >> 16)
                    dstIdx += 3
                }
            }
        }
    }

    // MARK: - Non-RT Stream Pre-DSP & Drain Loop (Runs on `queue`)

    internal func drainStreamPCMRingBufferOnQueue() {
        let currentRate = self.sampleRate
        let currentRateDouble = Double(max(44_100, currentRate))
        let currentDepth = self.bitDepth
        let currentBPF = max(1, self.channels * (currentDepth / 8))
        let preDSPActive = Self.isAnyStreamPreDSPEnabled

        while true {
            os_unfair_lock_lock(&streamScratchSpinLock)
            let tileCount = streamFloatRingBuffer.readPlanar(
                intoLeft: streamScratchL,
                intoRight: streamScratchR,
                maxFrames: Self.streamScratchTileFrames
            )
            if tileCount <= 0 {
                os_unfair_lock_unlock(&streamScratchSpinLock)
                return
            }

            var dstIdx = 0
            if isZeroFillingForMutingGuard {
                let zeroBytes = tileCount * currentBPF
                memset(streamScratchPCMBytes, 0, zeroBytes)
                dstIdx = zeroBytes
            } else if RoomAcousticService.shared.isTestSignalPlaying {
                RoomAcousticService.shared.fillPinkNoiseStereoFloat32(
                    left: streamScratchL,
                    right: streamScratchR,
                    frameCount: tileCount
                )
                quantizeScratchTileToPCMBytes(
                    left: streamScratchL,
                    right: streamScratchR,
                    tileCount: tileCount,
                    bitDepth: currentDepth,
                    dstPtr: streamScratchPCMBytes,
                    dstIdx: &dstIdx,
                    enableTPDFDither: true
                )
            } else {
                if preDSPActive {
                    MasteringRestorationService.shared.processStreamPlanarFloat32IfEnabled(
                        left: streamScratchL,
                        right: streamScratchR,
                        frameCount: tileCount,
                        sampleRate: currentRateDouble
                    )
                    RoomAcousticService.shared.processStreamPlanarFloat32IfEnabled(
                        left: streamScratchL,
                        right: streamScratchR,
                        frameCount: tileCount,
                        sampleRate: currentRate
                    )
                    LateNightDRCService.shared.processStreamPlanarFloat32IfEnabled(
                        left: streamScratchL,
                        right: streamScratchR,
                        frameCount: tileCount,
                        sampleRate: currentRateDouble
                    )
                }
                quantizeScratchTileToPCMBytes(
                    left: streamScratchL,
                    right: streamScratchR,
                    tileCount: tileCount,
                    bitDepth: currentDepth,
                    dstPtr: streamScratchPCMBytes,
                    dstIdx: &dstIdx,
                    enableTPDFDither: preDSPActive
                )
            }

            appendStreamBytesOnQueue(streamScratchPCMBytes, count: dstIdx, chunkBytesPerFrame: currentBPF)
            os_unfair_lock_unlock(&streamScratchSpinLock)
        }
    }

    internal func appendStreamBytesOnQueue(
        _ bytesPtr: UnsafePointer<UInt8>,
        count: Int,
        chunkBytesPerFrame: Int? = nil
    ) {
        guard !self.subscribers.isEmpty else {
            if !self.chunkAccumulator.isEmpty {
                self.chunkAccumulator.removeAll()
            }
            return
        }
        let bpf = max(1, self.bytesPerFrame)
        let incomingBPF = chunkBytesPerFrame ?? bpf
        if incomingBPF != bpf || count % bpf != 0 || self.chunkAccumulator.count % bpf != 0 {
            self.chunkAccumulator.removeAll(keepingCapacity: true)
            if incomingBPF != bpf || count % bpf != 0 {
                return
            }
        }
        self.chunkAccumulator.append(bytesPtr, count: count)

        // When accumulated ~50ms of audio, dispatch to subscribers
        let targetBytes = self.targetChunkFrameCount * bpf
        var extracted = false
        while self.chunkAccumulator.count >= targetBytes {
            let chunk = self.chunkAccumulator.prefix(targetBytes)
            self.chunkAccumulator.removeFirst(targetBytes)
            extracted = true
            for callback in self.subscribers.values {
                callback(Data(chunk))
            }
        }
        if extracted {
            if self.chunkAccumulator.isEmpty {
                self.chunkAccumulator = Data()
            } else {
                self.chunkAccumulator = Data(self.chunkAccumulator)
            }
        }
    }

    internal func dispatchAudioChunk(_ data: Data, bytesPerFrame chunkBytesPerFrame: Int? = nil) {
        queue.async { [weak self] in
            guard let self = self else { return }
            data.withUnsafeBytes { rawBuf in
                if let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                    self.appendStreamBytesOnQueue(base, count: rawBuf.count, chunkBytesPerFrame: chunkBytesPerFrame)
                }
            }
        }
    }

    // MARK: - Silence Fallback Generator & Passive Tap Idle Auto-Suspend

    internal func startSilenceGenerator() {
        stopSilenceGenerator()
        silenceTickCount = 0
        let needsFast50ms = !subscribers.isEmpty || RoomAcousticService.shared.isTestSignalPlaying
        silenceTimerIsFast50ms = needsFast50ms
        let intervalSec: Double = needsFast50ms ? 0.05 : 0.50
        let leeway: DispatchTimeInterval = needsFast50ms ? .milliseconds(5) : .milliseconds(50)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + intervalSec, repeating: intervalSec, leeway: leeway)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            let wantFastNow = !self.subscribers.isEmpty || RoomAcousticService.shared.isTestSignalPlaying
            if wantFastNow != self.silenceTimerIsFast50ms {
                self.startSilenceGenerator()
                return
            }
            let nowMono = Double(DispatchTime.now().uptimeNanoseconds) * 1.0e-9
            os_unfair_lock_lock(&self.silenceSpinLock)
            let timeSinceLastAudio = nowMono - self.lastAudioReceivedTimeMono
            let timeSinceNonZeroAudio = nowMono - self.lastNonZeroAudioTimeMono
            os_unfair_lock_unlock(&self.silenceSpinLock)

            self.silenceTickCount += 1
            let isFast = self.silenceTimerIsFast50ms
            let idleCheckMod = isFast ? 20 : 2
            let retryAttachMod = isFast ? 10 : 1
            let autoHealMod = isFast ? 80 : 8
            let isAnalyzerPlaying = SpectralIntegrityAnalyzer.shared.isPlaying
            let hasActiveNonPassiveConsumer = !self.subscribers.isEmpty
                || self.isWLEDTapConsumerActive
                || DLNADiscoveryManager.shared.hasActiveRenderer
                || AudioEngineController.shared.isActivePipelineHook
                || RoomAcousticService.shared.isLocalPassthroughEQActive
                || RoomAcousticService.shared.isTestSignalPlaying
            let hasConsumers = hasActiveNonPassiveConsumer || self.isPassiveAnalysisActive

            // Idle auto-suspend (~45s) for purely passive analysis tap while Music.app is paused/stopped
            if self.silenceTickCount % idleCheckMod == 0 {
                if !hasActiveNonPassiveConsumer && self.isPassiveAnalysisActive && !isAnalyzerPlaying && timeSinceNonZeroAudio >= 2.0 {
                    if let pausedSince = self.passivePausedSinceMono {
                        if (nowMono - pausedSince) >= Self.passiveIdleSuspendTimeoutSec {
                            NSLog("[AudioProcessTapService] 💤 Passive analysis tap idle for %.0fs while paused/stopped — suspending CATapDescription & Aggregate Device.", nowMono - pausedSince)
                            self.isPassiveTapIdleSuspended = true
                            self.passivePausedSinceMono = nil
                            self.stopCaptureInternal()
                            return
                        }
                    } else {
                        self.passivePausedSinceMono = nowMono
                    }
                } else {
                    self.passivePausedSinceMono = nil
                }
            }

            // Every ~0.5 second, if real tap is not yet active and we have subscribers, passive analysis, WLED, or DSP Engine,
            // retry attaching the real Process Tap to Music.app (skipping while AudioEngineController is reconfiguring HAL/Hog routing!)
            let hwReconfigInFlight = !self.isTestingEnv && AudioEngineController.shared.isHardwareReconfigurationInFlight
            os_unfair_lock_lock(&self.mutingGuardSpinLock)
            let awaitingRelatchTick = self.isAwaitingPostDecoderTapRelatchFlag
            os_unfair_lock_unlock(&self.mutingGuardSpinLock)
            if awaitingRelatchTick && !hwReconfigInFlight && self.isRealTapActive && Self.isMusicAppRunningAudioOutput() {
                self.handlePostDecoderTapRelatchSignalOnQueue()
            }
            if !hwReconfigInFlight && self.silenceTickCount % retryAttachMod == 0 && !self.isRealTapActive && hasConsumers && !(self.isPassiveTapIdleSuspended && !hasActiveNonPassiveConsumer && !isAnalyzerPlaying) {
                self.startCaptureInternal()
            } else if !hwReconfigInFlight && self.silenceTickCount % autoHealMod == 0 && self.isRealTapActive && hasConsumers && timeSinceLastAudio > 4.5 && (isAnalyzerPlaying || (self.isWLEDTapConsumerActive && Self.isMusicAppRunningAudioOutput())) {
                os_unfair_lock_lock(&self.silenceSpinLock)
                let attempts = self.autoHealCount
                if attempts < 1 {
                    self.autoHealCount = attempts + 1
                }
                os_unfair_lock_unlock(&self.silenceSpinLock)
                if attempts < 1 {
                    NSLog("[AudioProcessTapService] 🔄 No CoreAudio frames received for >4.5s while playing; auto-healing Process Tap (attempt 1/1)...")
                    self.stopCaptureInternal()
                    self.startCaptureInternal()
                }
            }

            // If no real CoreAudio frames received for > 200ms while actively playing (e.g. track switch gap),
            // inject 50ms of silence frames (or calibrated Pink Noise if Room Measurement is active!) so connected streamers don't buffer-underrun.
            // Do NOT flood paused network streamers (BluOS/DLNA) with 288 KB/s of zero-PCM frames while paused!
            let isPaused = PlaybackStateStore.shared.withLock({ PlaybackStateStore.shared.isUserPaused })
                || DLNADiscoveryManager.shared.isRendererPausedOrStopped
            if timeSinceLastAudio > 0.20 && !self.subscribers.isEmpty && (!isPaused || RoomAcousticService.shared.isTestSignalPlaying) {
                let silenceFrameCount = self.sampleRate / 20 // 50ms
                let outData: Data
                if RoomAcousticService.shared.isTestSignalPlaying {
                    outData = RoomAcousticService.shared.makePinkNoiseWAVChunk(
                        sampleRate: self.sampleRate,
                        bitDepth: self.bitDepth,
                        frameCount: silenceFrameCount
                    )
                } else {
                    let silenceBytes = silenceFrameCount * self.bytesPerFrame
                    outData = Data(repeating: 0, count: silenceBytes)
                }
                for callback in self.subscribers.values {
                    callback(outData)
                }
            }
        }
        timer.resume()
        self.silenceTimer = timer
    }

    internal func stopSilenceGenerator() {
        silenceTimer?.cancel()
        silenceTimer = nil
    }
}
