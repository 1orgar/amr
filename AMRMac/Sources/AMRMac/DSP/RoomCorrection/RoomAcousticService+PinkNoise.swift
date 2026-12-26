//
//  RoomAcousticService+PinkNoise.swift
//  AMRMac
//
//  Calibrated Reference Pink Noise Generator (-14 dBFS) & Local DefaultOutput Unit
//

import AudioToolbox
import CoreAudio
import Darwin
import Foundation
import os

extension RoomAcousticService {

    // MARK: - Reference Pink Noise Generator

    public func startTestSignal(durationSeconds: TimeInterval = 18.0, initiatingClientID: UUID? = nil) {
        os_unfair_lock_lock(&pinkSpinLock)
        let wasAlreadyPlayingNoise = _isTestSignalPlaying
        _isTestSignalPlaying = true
        pinkStateL = PinkNoiseGeneratorState(rngState: 0x9E37_79B9_7F4A_7C15)
        pinkStateR = PinkNoiseGeneratorState(rngState: 0xBF58_476D_1CE4_E5B9)
        os_unfair_lock_unlock(&pinkSpinLock)

        let sessionGen: UInt64 = lock.withLock {
            activeTestSignalClientID = initiatingClientID
            testSignalSessionGeneration &+= 1
            if !wasAlreadyPlayingNoise {
                pausedMusicForTestSignal = false
            }
            return testSignalSessionGeneration
        }

        scheduleAutoStopTimer(after: max(5.0, min(60.0, durationSeconds)))

        guard !isIsolatedInstance else { return }

        if !PlaybackRouter.shared.isTestingEnvironment {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.pauseActiveMusicForTestSignalIfNeeded(sessionGeneration: sessionGen)
            }
        }

        if DLNADiscoveryManager.shared.hasActiveRenderer {
            // Ensure live stream (PCM / SDM-Link / UPnP Native DSD / HQ NOS) flushes old buffered music and immediately streams calibrated Pink Noise
            let pinkTitle = AMRLocalization.tr("AMR — Reference Pink Noise (Room EQ)", "AMR — Тестовый розовый шум (АЧХ)")
            if let activeDLNA = DLNADiscoveryManager.shared.getActiveRenderer(), activeDLNA.isSDMLink {
                AudioProcessTapService.shared.startCapture()
                let tapFmt = AudioProcessTapService.shared.currentFormatSync()
                SDMLinkTransportManager.shared.startOrReconfigurePlayback(
                    renderer: activeDLNA,
                    inputSampleRateHz: max(44_100, tapFmt.sampleRate),
                    inputBitDepth: tapFmt.bitDepth,
                    streamTitle: pinkTitle,
                    isGaplessTrackContinuation: false,
                    flushForSeek: true,
                    forceReconfig: true
                )
            } else {
                DLNADiscoveryManager.shared.closeLiveStreamConnectionsForFormatSwitch()
                AudioProcessTapService.shared.startCapture()
                let (streamURL, imageURL, fullTitle, metadata) = DLNADiscoveryManager.shared.resolveStreamAndImageURLs(
                    overrideTitle: pinkTitle
                )
                if let activeDLNA = DLNADiscoveryManager.shared.getActiveRenderer(),
                   activeDLNA.supportsNetworkDSPEngine,
                   AudioEngineController.shared.currentConfigurationSnapshot().mode != .bitPerfectPassthrough {
                    let tapRate = max(44_100, AudioProcessTapService.shared.currentFormatSync().sampleRate)
                    AudioEngineController.shared.requestDiscontinuityFlush()
                    Task {
                        await AudioEngineController.shared.ensureNetworkPipelineReady(inputSampleRateHz: tapRate)
                    }
                }
                DLNADiscoveryManager.shared.setAVTransportURI(
                    uri: streamURL,
                    metadata: metadata,
                    imageURL: imageURL,
                    title: fullTitle
                ) { success, _ in
                    if success {
                        DLNADiscoveryManager.shared.sendTransportPlayOnly()
                    }
                }
            }
        } else if AudioEngineController.shared.isActivePipelineHook {
            // AudioEngineController's realtimePipelineLoop automatically pulls pink noise when isTestSignalPlaying == true
        } else {
            startLocalNoiseOutputUnit()
        }

        NSLog("[RoomAcousticService] 🔊 Started calibrated reference Pink Noise (-14 dBFS)")
    }

    public func stopTestSignal() {
        cancelServerMicrophoneMeasurement(stopNoiseToo: false)
        let wasPlaying: Bool = {
            os_unfair_lock_lock(&pinkSpinLock)
            let prev = _isTestSignalPlaying
            _isTestSignalPlaying = false
            os_unfair_lock_unlock(&pinkSpinLock)
            return prev
        }()

        let (timerToCancel, shouldResumeMusic): (DispatchSourceTimer?, Bool) = lock.withLock {
            activeTestSignalClientID = nil
            activePWAPCMStreams.removeAll()
            testSignalTimerGeneration &+= 1
            testSignalSessionGeneration &+= 1
            let resume = pausedMusicForTestSignal
            pausedMusicForTestSignal = false
            let existing = testSignalAutoStopTimer
            testSignalAutoStopTimer = nil
            return (existing, resume)
        }
        timerToCancel?.cancel()
        stopLocalNoiseOutputUnit()

        if wasPlaying {
            os_unfair_lock_lock(&localEQRingLock)
            if localEQRingUnitActiveFlag {
                let sr = max(44_100.0, localEQSampleRate)
                localEQFadeInCurrent = 0.0
                localEQFadeInStep = Float(1.0 / max(64.0, sr * 0.012))
            }
            os_unfair_lock_unlock(&localEQRingLock)

            if !isIsolatedInstance {
                if AudioEngineController.shared.isActivePipelineHook {
                    AudioEngineController.shared.requestDiscontinuityFlush()
                }
                if !PlaybackRouter.shared.isTestingEnvironment {
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        self?.restoreTransportAfterTestSignalStop(shouldResumeMusic: shouldResumeMusic)
                    }
                }
            }
            NSLog("[RoomAcousticService] 🔇 Stopped calibrated reference Pink Noise (resumeMusic=%d)", shouldResumeMusic ? 1 : 0)
        }
    }

    internal func pauseActiveMusicForTestSignalIfNeeded(sessionGeneration: UInt64) {
        guard isTestSignalPlaying else { return }
        let stillValid = lock.withLock { testSignalSessionGeneration == sessionGeneration }
        guard stillValid else { return }
        guard let app = MusicAppProvider.shared.getMusicApp(), app.playerState == .playing else { return }
        let markedForResume: Bool = lock.withLock {
            guard testSignalSessionGeneration == sessionGeneration else { return false }
            pausedMusicForTestSignal = true
            return true
        }
        guard markedForResume, isTestSignalPlaying else { return }
        _ = PlaybackTransportController.shared.pause()
        if !isIsolatedInstance {
            WebSocketServer.shared.broadcastStatus(includeQueue: false)
        }
    }

    internal func restoreTransportAfterTestSignalStop(shouldResumeMusic: Bool) {
        if shouldResumeMusic {
            _ = PlaybackTransportController.shared.play()
            if DLNADiscoveryManager.shared.hasActiveRenderer {
                DLNADiscoveryManager.shared.play(forceStreamRefresh: true)
            }
            if !isIsolatedInstance {
                WebSocketServer.shared.broadcastStatus(includeQueue: false)
            }
        } else if DLNADiscoveryManager.shared.hasActiveRenderer {
            if !MusicBridge.shared.getPlayerStatus().isPlaying {
                DLNADiscoveryManager.shared.stopPlayback()
            }
        }
    }

    public func stopTestSignalIfInitiatedBy(clientID: UUID) {
        let matchesInitiator: Bool = lock.withLock {
            // Never abort Pink Noise if a server-side microphone / Continuity iOS measurement is active!
            guard activeMacMicSession == nil else { return false }
            return activeTestSignalClientID == clientID
        }
        guard matchesInitiator else { return }
        stopTestSignal()
        if !isIsolatedInstance {
            WebSocketServer.shared.broadcastEvent(
                name: "room_acoustic_settings",
                data: RoomAcousticService.shared.statusDictionary()
            )
        }
    }

    internal func scheduleAutoStopTimer(after seconds: TimeInterval) {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        let (oldTimer, generation): (DispatchSourceTimer?, UInt64) = lock.withLock {
            let prev = testSignalAutoStopTimer
            testSignalTimerGeneration &+= 1
            testSignalAutoStopTimer = timer
            return (prev, testSignalTimerGeneration)
        }
        oldTimer?.cancel()

        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let isCurrentGen = self.lock.withLock { self.testSignalTimerGeneration == generation }
            guard isCurrentGen else { return }
            self.stopTestSignal()
            if !self.isIsolatedInstance {
                WebSocketServer.shared.broadcastEvent(
                    name: "room_acoustic_settings",
                    data: RoomAcousticService.shared.statusDictionary()
                )
            }
        }
        timer.resume()
    }

    /// Fills planar Float32 stereo buffers with calibrated correlated/semi-correlated Pink Noise (RT-safe).
    public func fillPinkNoiseStereoFloat32(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }
        os_unfair_lock_lock(&pinkSpinLock)
        for i in 0..<frameCount {
            // 85% mono-correlated + 15% stereo decorrelated avoids sharp acoustic comb-cancellation off-axis
            let mono = pinkStateL.nextPinkSample(amplitude: 0.20)
            let side = pinkStateR.nextPinkSample(amplitude: 0.04)
            left[i] = max(-0.9, min(0.9, mono + side))
            right[i] = max(-0.9, min(0.9, mono - side))
        }
        os_unfair_lock_unlock(&pinkSpinLock)
    }

    public func makePinkNoiseWAVChunk(sampleRate: Int, bitDepth: Int, frameCount: Int) -> Data {
        guard frameCount > 0 else { return Data() }
        let bytesPerFrame = 2 * ((bitDepth == 16) ? 2 : 3)
        var out = Data(count: frameCount * bytesPerFrame)
        out.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            os_unfair_lock_lock(&pinkSpinLock)
            var idx = 0
            for _ in 0..<frameCount {
                let mono = pinkStateL.nextPinkSample(amplitude: 0.20)
                let side = pinkStateR.nextPinkSample(amplitude: 0.04)
                let l = max(-0.9, min(0.9, mono + side))
                let r = max(-0.9, min(0.9, mono - side))
                if bitDepth == 16 {
                    let li = Int16(round(l * 32767.0))
                    let ri = Int16(round(r * 32767.0))
                    ptr[idx] = UInt8(li & 0xFF)
                    ptr[idx + 1] = UInt8((li >> 8) & 0xFF)
                    ptr[idx + 2] = UInt8(ri & 0xFF)
                    ptr[idx + 3] = UInt8((ri >> 8) & 0xFF)
                    idx += 4
                } else {
                    let li = Int32(round(l * 8388607.0))
                    let ri = Int32(round(r * 8388607.0))
                    ptr[idx] = UInt8(li & 0xFF)
                    ptr[idx + 1] = UInt8((li >> 8) & 0xFF)
                    ptr[idx + 2] = UInt8((li >> 16) & 0xFF)
                    ptr[idx + 3] = UInt8(ri & 0xFF)
                    ptr[idx + 4] = UInt8((ri >> 8) & 0xFF)
                    ptr[idx + 5] = UInt8((ri >> 16) & 0xFF)
                    idx += 6
                }
            }
            os_unfair_lock_unlock(&pinkSpinLock)
        }
        return out
    }

    internal func startLocalNoiseOutputUnit() {
        let targetRate = max(44_100.0, resolveActiveLocalOutputFormat().sampleRate)

        localEQUnitLifecycleLock.lock()
        defer { localEQUnitLifecycleLock.unlock() }

        stopLocalNoiseOutputUnitLocked()
        guard isTestSignalPlaying else { return }

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_DefaultOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else { return }
        var unit: AudioComponentInstance?
        guard AudioComponentInstanceNew(comp, &unit) == noErr, let au = unit else { return }

        var streamDesc = AudioStreamBasicDescription(
            mSampleRate: targetRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let fmtStatus = AudioUnitSetProperty(
            au,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            0,
            &streamDesc,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard fmtStatus == noErr else {
            AudioComponentInstanceDispose(au)
            return
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        var cb = AURenderCallbackStruct(
            inputProc: { inRefCon, _, _, _, inNumberFrames, ioData -> OSStatus in
                guard let ioData else { return noErr }
                let abl = UnsafeMutableAudioBufferListPointer(ioData)
                let frames = Int(inNumberFrames)
                let neededBytes = frames * MemoryLayout<Float>.size
                guard frames > 0,
                      abl.count >= 2,
                      Int(abl[0].mDataByteSize) >= neededBytes,
                      Int(abl[1].mDataByteSize) >= neededBytes,
                      let lRaw = abl[0].mData,
                      let rRaw = abl[1].mData else {
                    for idx in 0..<abl.count {
                        if let ptr = abl[idx].mData, abl[idx].mDataByteSize > 0 {
                            memset(ptr, 0, Int(abl[idx].mDataByteSize))
                        }
                    }
                    return noErr
                }
                let service = Unmanaged<RoomAcousticService>.fromOpaque(inRefCon).takeUnretainedValue()
                let lPtr = lRaw.assumingMemoryBound(to: Float.self)
                let rPtr = rRaw.assumingMemoryBound(to: Float.self)
                if service.isTestSignalPlaying {
                    service.fillPinkNoiseStereoFloat32(left: lPtr, right: rPtr, frameCount: frames)
                    if Int(abl[0].mDataByteSize) > neededBytes {
                        memset(lRaw.advanced(by: neededBytes), 0, Int(abl[0].mDataByteSize) - neededBytes)
                    }
                    if Int(abl[1].mDataByteSize) > neededBytes {
                        memset(rRaw.advanced(by: neededBytes), 0, Int(abl[1].mDataByteSize) - neededBytes)
                    }
                } else {
                    memset(lRaw, 0, Int(abl[0].mDataByteSize))
                    memset(rRaw, 0, Int(abl[1].mDataByteSize))
                }
                if abl.count > 2 {
                    for idx in 2..<abl.count {
                        if let ptr = abl[idx].mData, abl[idx].mDataByteSize > 0 {
                            memset(ptr, 0, Int(abl[idx].mDataByteSize))
                        }
                    }
                }
                return noErr
            },
            inputProcRefCon: selfPtr
        )
        let cbStatus = AudioUnitSetProperty(
            au,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &cb,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard cbStatus == noErr else {
            AudioComponentInstanceDispose(au)
            return
        }

        if isTestSignalPlaying, AudioUnitInitialize(au) == noErr, AudioOutputUnitStart(au) == noErr {
            lock.lock()
            localNoiseAudioUnit = au
            lock.unlock()
        } else {
            AudioComponentInstanceDispose(au)
        }
    }

    internal func stopLocalNoiseOutputUnit() {
        localEQUnitLifecycleLock.lock()
        defer { localEQUnitLifecycleLock.unlock() }
        stopLocalNoiseOutputUnitLocked()
    }

    internal func stopLocalNoiseOutputUnitLocked() {
        lock.lock()
        let au = localNoiseAudioUnit
        localNoiseAudioUnit = nil
        lock.unlock()
        if let au {
            AudioOutputUnitStop(au)
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
        }
    }
}
