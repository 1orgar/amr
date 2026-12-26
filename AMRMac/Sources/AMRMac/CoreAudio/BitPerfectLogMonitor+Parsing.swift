//
//  BitPerfectLogMonitor+Parsing.swift
//  AMRMac
//
//  NDJSON Unified Log Stream Buffering, Regex Parsers & Sample Rate Normalization
//

import AppKit
import Foundation

extension BitPerfectLogMonitor {

    // MARK: - Stream Processing

    internal func drainBuffer() {
        let totalCount = buffer.count
        while bufferReadOffset < totalCount {
            guard let nlIndex = buffer[bufferReadOffset..<totalCount].firstIndex(of: 0x0A) else {
                break
            }
            if nlIndex > bufferReadOffset {
                var lineEnd = nlIndex
                if buffer[lineEnd - 1] == 0x0D {
                    lineEnd -= 1
                }
                if lineEnd > bufferReadOffset {
                    let lineSlice = buffer[bufferReadOffset..<lineEnd]
                    if let line = String(data: lineSlice, encoding: .utf8), !line.isEmpty {
                        handleLine(line)
                    }
                }
            }
            bufferReadOffset = nlIndex + 1
        }

        if bufferReadOffset == buffer.count {
            if !buffer.isEmpty {
                buffer.removeAll(keepingCapacity: buffer.count <= 65536)
            }
            bufferReadOffset = 0
        } else if bufferReadOffset >= 8192 {
            buffer.removeSubrange(0..<bufferReadOffset)
            bufferReadOffset = 0
        }
    }

    internal func handleLine(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        if line.first == "{",
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let message = (json["eventMessage"] as? String)
                ?? (json["message"] as? String)
                ?? (json["formattedMessage"] as? String)

            if let msg = message {
                parseMessage(msg)
            }
        } else {
            parseMessage(line)
        }
    }

    internal func parseMessage(_ message: String) {
        if message.hasPrefix("Filtering the log data using") {
            return
        }
        let fullRange = NSRange(message.startIndex..<message.endIndex, in: message)

        // 0a. MediaPlaybackCore Smart Transition / Overlap immediate start event (fires ~1-5s before DistributedNotification!)
        if Self.smartTransitionBeginPattern.firstMatch(in: message, options: [], range: fullRange) != nil {
            var outgoingTitle: String? = nil
            var incomingTitle: String? = nil
            var incomingStartPos: Double? = nil
            if let itemsMatch = Self.smartTransitionItemsPattern.firstMatch(in: message, options: [], range: fullRange),
               itemsMatch.numberOfRanges >= 5 {
                if let outRange = Range(itemsMatch.range(at: 1), in: message) {
                    let trimmed = message[outRange].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { outgoingTitle = trimmed }
                }
                if let inRange = Range(itemsMatch.range(at: 3), in: message) {
                    let trimmed = message[inRange].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { incomingTitle = trimmed }
                }
                if let posRange = Range(itemsMatch.range(at: 4), in: message),
                   let parsedPos = Double(message[posRange]) {
                    incomingStartPos = parsedPos
                }
            }
            NSLog("[BitPerfectLogMonitor] ⚡️ Music.app transition begin event detected (incoming=%@): %@", incomingTitle ?? "-", message)
            let cb = self.onSmartTransitionBegan
            cb?()
            if !PlaybackRouter.shared.isTestingEnvironment {
                QueueManager.shared.handleImmediateSmartTransitionBegan(
                    outgoingTitle: outgoingTitle,
                    incomingTitle: incomingTitle,
                    incomingStartPos: incomingStartPos
                )
            }
            return
        }

        // 0b. MediaPlaybackCore pre-calculated Smart Transition / Dead-Air Removal start timestamp (logged 10+s in advance)
        if let match = Self.smartTransitionSchedulePattern.firstMatch(in: message, options: [], range: fullRange),
           match.numberOfRanges > 1,
           let secRange = Range(match.range(at: 1), in: message),
           let startSec = Double(message[secRange]) {
            if startSec > 4.0 {
                let changed = PlaybackStateStore.shared.withLock { () -> Bool in
                    let prev = PlaybackStateStore.shared.scheduledSmartTransitionStart
                    if let p = prev, abs(p - startSec) < 0.05 {
                        return false
                    }
                    PlaybackStateStore.shared.scheduledSmartTransitionStart = startSec
                    return true
                }
                if changed {
                    NSLog("[BitPerfectLogMonitor] 🎯 Music.app scheduled Smart Transition / Dead-Air cutoff at %.3fs", startSec)
                }
                if self.isEnabled {
                    self.syncMusicAppSmartTransitions(forBitPerfectEnabled: true, minimumEnforceInterval: 5.0)
                }
                let cb = self.onSmartTransitionScheduleDetected
                cb?(startSec)
                if !PlaybackRouter.shared.isTestingEnvironment {
                    QueueManager.shared.handleSmartTransitionScheduleDetected(startSeconds: startSec)
                }
            }
            return
        }

        let lower = message.lowercased()

        // 1. Strict negative filter: immediately drop feedback loops, hardware rates, pre-buffering
        for ignored in Self.ignoredSubstrings {
            if lower.contains(ignored) {
                return
            }
        }

        // 1b. Dolby Atmos / Spatial Audio Downmix Detection (`ec-3`, `qec3`, `ac-4`, `qac4`, `hlsspatial`, or >=3ch input):
        // Never treat lossy E-AC-3 JOC 48 kHz binaural/stereo downmixes as true ALAC Lossless or cache them in `trackFormatCache`.
        if let match = Self.spatialAtmosDecoderPattern.firstMatch(in: message, options: [], range: fullRange),
           match.numberOfRanges > 1 {
            let rateGroup = (1..<match.numberOfRanges).compactMap { idx -> Double? in
                guard let r = Range(match.range(at: idx), in: message) else { return nil }
                return Double(message[r])
            }.first
            if let rawRate = rateGroup, let rate = normalizeRate(rawRate) {
                let isFigReport = lower.contains("fpfs_reportaudioplaybackthroughfiglog")
                let rpSerial = Self.extractRPQueueSerial(from: message, range: fullRange) ?? inheritedRPSerial(forRate: rate)
                let isMidTrackLossyPrebuffer = !isFigReport && isFormatLockedForCurrentTrack && !isRearmedForSameTrackReplay && (
                    (currentIsLossless && !currentIsSpatialAtmos && isAuthoritativelyLocked) ||
                    (!currentIsLossless && Date().timeIntervalSince(lockTimestamp) >= 5.0)
                )
                if isMidTrackLossyPrebuffer {
                    recordLossyNextTrackPrebufferIfApplicable(
                        rate: rate,
                        isSpatialAtmos: true,
                        rpSerial: rpSerial,
                        reason: "SpatialAtmosDecoder: \(message)"
                    )
                    return
                }
                sawHLSAdaptiveStreamForCurrentTrack = true
                sawColdLossyStartForCurrentTrack = true
                currentIsSpatialAtmos = true
                if self.isStereoMasterEnforcementEnabled {
                    self.syncMusicAppStereoMasterPreferences(enabled: true, minimumEnforceInterval: 5.0)
                }
                sampleRateDetected(
                    rate,
                    bitDepth: 16,
                    isAuthoritative: false,
                    isLossless: false,
                    source: isFigReport ? .figPlaybackReport : .hlsWrapperOrGeneric,
                    rpSerial: rpSerial,
                    reason: "SpatialAtmosDecoder: \(message)"
                )
                return
            }
        }

        // 2. Authoritative ALAC Decoder log (rate + bit depth)
        if let match = Self.alacDecoderPattern.firstMatch(in: message, options: [], range: fullRange),
           match.numberOfRanges > 2,
           let rateRange = Range(match.range(at: 1), in: message),
           let depthRange = Range(match.range(at: 2), in: message),
           let rawRate = Double(message[rateRange]),
           let rate = normalizeRate(rawRate),
           let rawDepth = Int(message[depthRange]) {
            wasLastAuthoritativeStreamLossless = true
            let depth = rawDepth > 0 ? rawDepth : (rate >= 48000.0 ? 24 : 16)
            let rpSerial = inheritedRPSerial(forRate: rate)
            let decoderPtr = Self.extractDecoderInstancePointer(from: message, range: fullRange)
            sampleRateDetected(
                rate,
                bitDepth: depth,
                isAuthoritative: true,
                isLossless: true,
                source: .alacDecoder,
                rpSerial: rpSerial,
                decoderInstancePointer: decoderPtr,
                reason: "ALACDecoder: \(message)"
            )
            return
        }

        // 3. FigPlaybackReport (rate + bit depth — active audible playback telemetry, never next-track prebuffer)
        if let match = Self.figPlaybackReportPattern.firstMatch(in: message, options: [], range: fullRange),
           match.numberOfRanges > 2,
           let rateRange = Range(match.range(at: 1), in: message),
           let depthRange = Range(match.range(at: 2), in: message),
           let rawRate = Double(message[rateRange]),
           let rate = normalizeRate(rawRate),
           let rawDepth = Int(message[depthRange]) {
            let isAAC = lower.contains("qaac") || lower.contains("aac") || lower.contains(".mp3")
            if isAAC {
                let curRate = currentDetectedSampleRate ?? 0.0
                if isFormatLockedForCurrentTrack && currentIsLossless && isAuthoritativelyLocked && abs(rate - curRate) <= 100.0 {
                    let hasLossyQueueOrHLSContext = (pendingHLSFallbackCandidate?.isLossless == false)
                        || (sawHLSAdaptiveStreamForCurrentTrack && Date().timeIntervalSince(lockTimestamp) >= 1.0)
                    if !hasLossyQueueOrHLSContext {
                        return
                    }
                }
                sawHLSAdaptiveStreamForCurrentTrack = true
                currentIsSpatialAtmos = false
                sawColdLossyStartForCurrentTrack = true
                sampleRateDetected(
                    rate,
                    bitDepth: 16,
                    isAuthoritative: false,
                    isLossless: false,
                    source: .figPlaybackReport,
                    reason: "FigPlaybackReport(AAC): \(message)"
                )
                return
            }
            if lower.contains("qlac") {
                sawHLSAdaptiveStreamForCurrentTrack = true
            }
            wasLastAuthoritativeStreamLossless = true
            // Ignore preliminary 0-bit FigStreamPlayer reports only when already locked on lossless at the SAME sample rate;
            // allow cross-rate 0-bit lossless reports (`qlac` ASBD often logs `[BitDepth 0]`) so active audible upgrades/fallbacks are confirmed!
            if rawDepth <= 0 {
                let curRate = currentDetectedSampleRate ?? 0.0
                if isFormatLockedForCurrentTrack && currentIsLossless && abs(rate - curRate) <= 100.0 {
                    return
                }
                let candidateDepth: Int? = pendingHLSUpgradeCandidate.flatMap { cand in
                    (abs(cand.sampleRate - rate) <= 100.0 && Date().timeIntervalSince(cand.timestamp) < 30.0) ? cand.bitDepth : nil
                } ?? pendingHLSFallbackCandidate.flatMap { fb in
                    (fb.isLossless && abs(fb.sampleRate - rate) <= 100.0 && Date().timeIntervalSince(fb.timestamp) < 30.0) ? fb.bitDepth : nil
                }
                let inferredDepth = candidateDepth ?? ((rate >= 48000.0) ? 24 : 16)
                sampleRateDetected(
                    rate,
                    bitDepth: inferredDepth,
                    isAuthoritative: false,
                    isLossless: true,
                    source: .figPlaybackReport,
                    reason: "FigPlaybackReport(0-bit): \(message)"
                )
                return
            }
            if rawDepth == 16 && isFormatLockedForCurrentTrack && currentDetectedBitDepth == 24 && abs(rate - (currentDetectedSampleRate ?? 0.0)) <= 100.0 {
                return
            }
            sampleRateDetected(
                rate,
                bitDepth: rawDepth,
                isAuthoritative: true,
                isLossless: true,
                source: .figPlaybackReport,
                reason: "FigPlaybackReport: \(message)"
            )
            return
        }

        // 4. CoreMedia AudioQueue build (ALAC / qlac / LPCM / AAC / qaac)
        if let match = Self.audioQueueBuildPattern.firstMatch(in: message, options: [], range: fullRange),
           match.numberOfRanges > 1,
           let rateRange = Range(match.range(at: 1), in: message),
           let rawRate = Double(message[rateRange]),
           let rate = normalizeRate(rawRate) {
            let isAAC = lower.contains("'aac") || lower.contains("format:aac") || lower.contains("qaac")
            let rpSerial = Self.extractRPQueueSerial(from: message, range: fullRange)
            let buildNow = Date()
            if let rp = rpSerial {
                recordAudioQueueBuildTimestamp(rpSerial: rp, timestamp: buildNow)
            }
            lastBuiltAudioQueueInfo = (
                sampleRate: rate,
                isLossless: !isAAC,
                rpSerial: rpSerial,
                timestamp: buildNow
            )
            if lower.contains("qlac") || lower.contains("qaac") || isAAC {
                sawHLSAdaptiveStreamForCurrentTrack = true
            }
            if isAAC {
                let isMidTrackLossyPrebuffer = isFormatLockedForCurrentTrack && !isRearmedForSameTrackReplay && (
                    (currentIsLossless && isAuthoritativelyLocked) ||
                    (!currentIsLossless && Date().timeIntervalSince(lockTimestamp) >= 5.0)
                )
                if isMidTrackLossyPrebuffer {
                    recordLossyNextTrackPrebufferIfApplicable(
                        rate: rate,
                        isSpatialAtmos: false,
                        rpSerial: rpSerial,
                        reason: "subaq_buildCAAudioQueue: \(message)"
                    )
                    return
                }
                currentIsSpatialAtmos = false
                sawColdLossyStartForCurrentTrack = true
            } else {
                wasLastAuthoritativeStreamLossless = true
            }
            let depth = isAAC ? 16 : ((rate >= 48000.0) ? 24 : 16)
            sampleRateDetected(
                rate,
                bitDepth: depth,
                isAuthoritative: false,
                isLossless: !isAAC,
                source: .audioQueueBuild,
                rpSerial: rpSerial,
                reason: "subaq_buildCAAudioQueue: \(message)"
            )
            return
        }

        // 5. CoreMedia AudioQueue startup sync (active FigAudioQueue audible render start)
        if let match = Self.audioQueueSyncPattern.firstMatch(in: message, options: [], range: fullRange),
           match.numberOfRanges > 1,
           let rateRange = Range(match.range(at: 1), in: message),
           let rawRate = Double(message[rateRange]),
           let rate = normalizeRate(rawRate) {
            if let hostTime = Self.extractAudioQueueHostTime(from: message, range: fullRange), hostTime == 0 {
                // `mFlags 0x1, mHostTime 0` is a pre-clocked timing shim read before hardware output starts;
                // wait ~50ms for the real clocked `mFlags 0x7, mHostTime > 0` sync!
                return
            }
            let rpSerial = Self.extractRPQueueSerial(from: message, range: fullRange)
            let sampleTimeSec = Self.extractAudioQueueSampleTimeSeconds(from: message, range: fullRange)
            let depth = (rate >= 48000.0) ? 24 : 16
            let matchesLossyFallback = pendingHLSFallbackCandidate.map { fb in
                !fb.isLossless && abs(fb.sampleRate - rate) <= 100.0 && Date().timeIntervalSince(fb.timestamp) < 25.0 &&
                (rpSerial == nil || fb.rpSerial == nil || rpSerial! >= fb.rpSerial!)
            } ?? false
            let syncIsLossless = !matchesLossyFallback && (
                wasLastAuthoritativeStreamLossless || currentIsLossless || (pendingHLSUpgradeCandidate != nil)
            )
            sampleRateDetected(
                rate,
                bitDepth: syncIsLossless ? depth : 16,
                isAuthoritative: false,
                isLossless: syncIsLossless,
                source: .audioQueueStartupSync,
                rpSerial: rpSerial,
                sampleTimeSeconds: sampleTimeSec,
                reason: "subaq_performStartupSync: \(message)"
            )
            return
        }

        // 6. Generic decoder (AAC, qaac, MP3, ALAC, qlac)
        if let match = Self.genericDecoderPattern.firstMatch(in: message, options: [], range: fullRange),
           match.numberOfRanges > 1,
           let rateRange = Range(match.range(at: 1), in: message),
           let rawRate = Double(message[rateRange]),
           let rate = normalizeRate(rawRate) {
            let isLossy = lower.contains("aac") || lower.contains("mp3")
            let rpSerial = inheritedRPSerial(forRate: rate)
            if lower.contains("qlac") || lower.contains("qaac") || isLossy {
                sawHLSAdaptiveStreamForCurrentTrack = true
            }
            if isLossy {
                let isMidTrackLossyPrebuffer = isFormatLockedForCurrentTrack && !isRearmedForSameTrackReplay && (
                    (currentIsLossless && isAuthoritativelyLocked) ||
                    (!currentIsLossless && Date().timeIntervalSince(lockTimestamp) >= 5.0)
                )
                if isMidTrackLossyPrebuffer {
                    recordLossyNextTrackPrebufferIfApplicable(
                        rate: rate,
                        isSpatialAtmos: false,
                        rpSerial: rpSerial,
                        reason: "GenericDecoder: \(message)"
                    )
                    return
                }
                currentIsSpatialAtmos = false
                sawColdLossyStartForCurrentTrack = true
            } else {
                wasLastAuthoritativeStreamLossless = true
            }
            let explicitALACDepth: Int? = {
                guard !isLossy,
                      match.numberOfRanges > 2,
                      match.range(at: 2).location != NSNotFound,
                      let flagRange = Range(match.range(at: 2), in: message),
                      let flagVal = UInt32(message[flagRange], radix: 16) else {
                    return nil
                }
                // CoreAudioTypes.h kAppleLosslessFormatFlag_*BitSourceData: 1=16-bit, 2=20-bit, 3=24-bit, 4=32-bit
                switch flagVal {
                case 1: return 16
                case 2: return 20
                case 3: return 24
                case 4: return 32
                default: return nil
                }
            }()
            let depth = isLossy ? 16 : (explicitALACDepth ?? ((rate >= 48000.0) ? 24 : 16))
            let decoderPtr = Self.extractDecoderInstancePointer(from: message, range: fullRange)
            sampleRateDetected(
                rate,
                bitDepth: depth,
                isAuthoritative: !isLossy,
                isLossless: !isLossy,
                source: .hlsWrapperOrGeneric,
                rpSerial: rpSerial,
                decoderInstancePointer: decoderPtr,
                reason: "GenericDecoder: \(message)"
            )
            return
        }
    }

    private func inheritedRPSerial(forRate rate: Double) -> Int? {
        guard let built = lastBuiltAudioQueueInfo,
              Date().timeIntervalSince(built.timestamp) < 1.2,
              abs(built.sampleRate - rate) <= 100.0 else {
            return nil
        }
        return built.rpSerial
    }

    private static func extractRPQueueSerial(from message: String, range: NSRange) -> Int? {
        guard let m = rpQueueSerialPattern.firstMatch(in: message, options: [], range: range),
              m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: message) else {
            return nil
        }
        return Int(message[r])
    }

    private static func extractDecoderInstancePointer(from message: String, range: NSRange) -> String? {
        guard let m = decoderInstancePointerPattern.firstMatch(in: message, options: [], range: range),
              m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: message) else {
            return nil
        }
        return String(message[r]).lowercased()
    }

    private static func extractAudioQueueSampleTimeSeconds(from message: String, range: NSRange) -> Double? {
        guard let m = audioQueueSampleTimeSecondsPattern.firstMatch(in: message, options: [], range: range),
              m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: message) else {
            return nil
        }
        return Double(message[r])
    }

    private static func extractAudioQueueHostTime(from message: String, range: NSRange) -> UInt64? {
        guard let m = audioQueueHostTimePattern.firstMatch(in: message, options: [], range: range),
              m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: message) else {
            return nil
        }
        return UInt64(message[r])
    }

    private func recordLossyNextTrackPrebufferIfApplicable(rate: Double, isSpatialAtmos: Bool, rpSerial: Int? = nil, reason: String) {
        let now = Date()
        let (isPaused, sinceSeek, isNearEnd) = PlaybackStateStore.shared.withLock { () -> (Bool, TimeInterval, Bool) in
            let seekAge = Date().timeIntervalSince(PlaybackStateStore.shared.lastSeekCommandTime)
            var nearEnd = false
            if let cached = PlaybackStateStore.shared.lastPlayerStatusCache {
                let dur = cached.status.duration
                let pos = max(PlaybackStateStore.shared.lastKnownPosition, cached.status.position)
                nearEnd = dur > 0 && (dur - pos) < 15.0 && pos > 4.0
            }
            return (PlaybackStateStore.shared.isUserPaused, seekAge, nearEnd)
        }
        // Stage as a mid-track HLS ABR fallback candidate (promoted ONLY if `subaq_performStartupSync` or `FigPlaybackReport`
        // confirms active audible playback on this lower/lossy queue before the track ends!).
        if !isPaused && !isNearEnd && now.timeIntervalSince(lockTimestamp) > 0.35 {
            pendingHLSFallbackCandidate = (
                sampleRate: rate,
                bitDepth: 16,
                isLossless: false,
                isSpatialAtmos: isSpatialAtmos,
                rpSerial: rpSerial,
                timestamp: now,
                reason: reason
            )
        }
        guard now.timeIntervalSince(lockTimestamp) >= 5.0 else { return }
        guard !isPaused, sinceSeek >= 4.5 else { return }
        pendingNextTrackFormat = nil
        pendingNextTrackLossyPrebuffer = (
            sampleRate: rate,
            isSpatialAtmos: isSpatialAtmos,
            timestamp: now,
            reason: reason
        )
        if let curRate = currentDetectedSampleRate, abs(rate - curRate) > 100.0 {
            notifyMidTrackCrossRatePrebufferIfNeeded(nextRate: rate, currentRate: curRate)
        }
    }

    // Negative filter: drop hardware updates, pre-buffering, and non-playback logs
    internal static let ignoredSubstrings: [String] = [
        "mdevicesamplerate",
        "adapttodevice",
        "default-output",
        "auhal",
        "memixerchannel",
        "aqme",
        "output stream",
        "updateformat",
        "updatestreamformat",
        "output render format",
        "devicelatency",
        "audio device latency",
        "priming duration",
        "raw duration",
        "pts",
        "itemoverlap",
        "figplayeroverlap",
        "speedramp",
        "timebase",
        "alternatefilter",
        "mediaformatinfo",
        "activeformat:",
        "qc+3"
    ]

    // MARK: - Regex Parsers for Active Playback

    // Authoritative ALAC Decoder: gives both exact sample rate and bit depth of actively decoded stream
    internal static let alacDecoderPattern = try! NSRegularExpression(
        pattern: #"(?i)ACAppleLosslessDecoder.*Input format:\s*\d+\s*ch,\s*([0-9]+(?:\.[0-9]+)?)\s*Hz,\s*alac(?:\s*\([^)]*\))?\s*from\s*([0-9]+)-bit"#,
        options: []
    )

    // Authoritative FigStreamPlayer active playback report: gives sample rate and bit depth
    internal static let figPlaybackReportPattern = try! NSRegularExpression(
        pattern: #"(?i)fpfs_ReportAudioPlaybackThroughFigLog:.*\[SampleRate\s*([0-9]+)\].*\[BitDepth\s*([0-9]+)\]"#,
        options: []
    )

    // Authoritative AudioQueue creation when active audio pipeline is constructed (`Creating AudioQueue with format:` / `Created new AudioQueue for format:` / `(format:`)
    internal static let audioQueueBuildPattern = try! NSRegularExpression(
        pattern: #"(?i)subaq_buildCAAudioQueue:.*(?:Creating|Created new) AudioQueue.*?\bformat:'(?:qlac|qaac|alac|lpcm|aac\s*)',.*?\bsampleRate:([0-9]+)"#,
        options: []
    )

    // Authoritative AudioQueue startup sync when samples begin playback
    internal static let audioQueueSyncPattern = try! NSRegularExpression(
        pattern: #"(?i)faq->srcASBD->mSampleRate\s*([0-9]+)"#,
        options: []
    )

    // Monotonic CoreMedia FigAudioQueue render-pipeline serial (`RP/LA.159`, `RP/MT.77`, `RP/XY.473`)
    internal static let rpQueueSerialPattern = try! NSRegularExpression(
        pattern: #"\bRP/[A-Z0-9_]+\.([0-9]+)\b"#,
        options: []
    )

    // C++ CoreAudio decoder wrapper instance pointer (`(0x8e1864ba0) Input format:`)
    internal static let decoderInstancePointerPattern = try! NSRegularExpression(
        pattern: #"\((0x[0-9a-fA-F]{6,18})\)\s+Input format:"#,
        options: []
    )

    // Active AudioQueue audible playback offset (`mSampleTime 673723 (14.036 seconds)`)
    internal static let audioQueueSampleTimeSecondsPattern = try! NSRegularExpression(
        pattern: #"\bmSampleTime\s+[+-]?[0-9]+\s+\(([+-]?[0-9]+(?:\.[0-9]+)?)\s+seconds\)"#,
        options: []
    )

    // Hardware Mach host time on `subaq_performStartupSync` (`mHostTime 0` == unclocked `mFlags 0x1`)
    internal static let audioQueueHostTimePattern = try! NSRegularExpression(
        pattern: #"\bmHostTime\s+([0-9]+)\b"#,
        options: []
    )

    // Dolby Atmos / Spatial Audio object & multichannel streams (E-AC-3 JOC, AC-4, HLSSpatial, >=3 channels)
    internal static let spatialAtmosDecoderPattern = try! NSRegularExpression(
        pattern: #"(?i)(?:Input format:\s*\d+\s*ch,\s*([0-9]+(?:\.[0-9]+)?)\s*Hz,\s*'?(?:qec3|ec-3|qac4|ac-4|ac-3)'?|Input format:\s*(?:[3-9]|\d{2})\s*ch,\s*([0-9]+(?:\.[0-9]+)?)\s*Hz|fpfs_ReportAudioPlaybackThroughFigLog:.*?(?:qec3|ec-3|qac4|ac-4|ac-3|hlsspatial).*?\[SampleRate\s*([0-9]+)\]|subaq_buildCAAudioQueue:.*(?:Creating|Created new) AudioQueue with format:'(?:qec3|ec-3|qac4|ac-4|ac-3)\s*',.*sampleRate:([0-9]+))"#,
        options: []
    )

    // Authoritative generic decoder for lossy / HLS ALAC formats (AAC, qaac, MP3, ALAC, qlac + optional hex format flags)
    internal static let genericDecoderPattern = try! NSRegularExpression(
        pattern: #"(?i)Input format:\s*\d+\s*ch,\s*([0-9]+(?:\.[0-9]+)?)\s*Hz,\s*(?:'?(?:aac|qaac|mp3|alac|qlac)'?)(?:\s*\(0x([0-9a-f]+)\))?"#,
        options: []
    )

    // MediaPlaybackCore pre-calculated Smart Transition / Dead-Air Removal start time (seconds)
    internal static let smartTransitionSchedulePattern = try! NSRegularExpression(
        pattern: #"(?:Observe transition start|overlapStartSourceTime):\s*([0-9]+(?:\.[0-9]+)?)"#,
        options: []
    )

    // MediaPlaybackCore immediate Smart Transition / Overlapped playback start signal
    internal static let smartTransitionBeginPattern = try! NSRegularExpression(
        pattern: #"(?:smartTransitionWillBegin|overlappedPlaybackWillBegin)"#,
        options: []
    )

    // Extracts `<ITMPAVItem: ...> (id) Outgoing Title [166.51s] -> <ITMPAVItem: ...> (id) Incoming Title [0.01s]`
    internal static let smartTransitionItemsPattern = try! NSRegularExpression(
        pattern: #"(?:smartTransitionWillBegin|overlappedPlaybackWillBegin)\s*-\s*<ITMPAVItem:[^>]+>\s*\([^)]+\)\s*(.+?)\s*\[([0-9]+(?:\.[0-9]+)?)s\]\s*->\s*<ITMPAVItem:[^>]+>\s*\([^)]+\)\s*(.+?)\s*\[([0-9]+(?:\.[0-9]+)?)s\]"#,
        options: []
    )

    public func normalizeRate(_ val: Double) -> Double? {
        guard val > 0 else { return nil }
        var hz = val
        if val < 1000.0 {
            hz = val * 1000.0
        }

        // Snap to nearest standard rate if within 300 Hz
        if let nearest = Self.standardRates.min(by: { abs($0 - hz) < abs($1 - hz) }), abs(nearest - hz) <= 300.0 {
            return nearest
        }
        return hz
    }

    // MARK: - Child `/usr/bin/log` Orphan Prevention (SIGTERM & Crash Recovery)

    private static var logStreamPIDFileURL: URL {
        AMRDataDirectory.logs.appendingPathComponent(".logstream.pid")
    }

    internal func writeLogStreamPIDFile(_ pid: pid_t) {
        guard pid > 1 else { return }
        let url = Self.logStreamPIDFileURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let fd = Darwin.open(
            url.path,
            O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC,
            S_IRUSR | S_IWUSR
        )
        guard fd >= 0 else { return }
        _ = "\(pid)\n".withCString { ptr in
            Darwin.write(fd, ptr, strlen(ptr))
        }
        Darwin.close(fd)
    }

    internal func clearLogStreamPIDFile() {
        try? FileManager.default.removeItem(at: Self.logStreamPIDFileURL)
    }

    internal func reapPreviousLogStreamPIDFile() {
        let url = Self.logStreamPIDFileURL
        guard let raw = try? String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let oldPID = Int32(raw),
              oldPID > 1,
              oldPID != getpid() else {
            clearLogStreamPIDFile()
            return
        }
        clearLogStreamPIDFile()

        // Verify via `proc_pidpath` that `oldPID` is genuinely `/usr/bin/log` before signaling
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let ret = proc_pidpath(oldPID, &pathBuf, UInt32(pathBuf.count))
        if ret > 0 {
            let execPath = String(cString: pathBuf)
            if execPath == "/usr/bin/log" {
                kill(oldPID, SIGTERM)
                queue.asyncAfter(deadline: .now() + 0.15) {
                    var checkBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
                    if proc_pidpath(oldPID, &checkBuf, UInt32(checkBuf.count)) > 0,
                       String(cString: checkBuf) == "/usr/bin/log" {
                        kill(oldPID, SIGKILL)
                    }
                }
            }
        }
    }

    internal func installSignalCleanupIfNeeded() {
        guard sigtermSource == nil else { return }
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let handleExitSignal: @Sendable () -> Void = { [weak self] in
            if let proc = self?.process, proc.isRunning {
                let pid = proc.processIdentifier
                proc.terminate()
                kill(pid, SIGKILL)
            }
            self?.clearLogStreamPIDFile()
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 1.2) {
                Darwin._exit(0)
            }
            DispatchQueue.main.async {
                NSApplication.shared.terminate(nil)
            }
        }

        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        termSrc.setEventHandler(handler: handleExitSignal)
        termSrc.resume()
        sigtermSource = termSrc

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
        intSrc.setEventHandler(handler: handleExitSignal)
        intSrc.resume()
        sigintSource = intSrc
    }
}
