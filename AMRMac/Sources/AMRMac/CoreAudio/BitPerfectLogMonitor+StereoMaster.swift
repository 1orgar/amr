//
//  BitPerfectLogMonitor+StereoMaster.swift
//  AMRMac
//
//  Stereo Master Enforcement: keeps Music.app configured for pure stereo
//  Hi-Res Lossless (24-bit/192 kHz) with Dolby Atmos disabled ("Off") AND
//  internal Music.app software DSP stages bypassed (Sound Check `optimizeSongVolume`,
//  10-band Graphic Equalizer `eqEnabled`, Sound Enhancer `soundEnhancerEnabled`),
//  preventing hidden E-AC-3 -> 48 kHz Spatial Audio downmixes and Float32 gain/EQ
//  alteration before CoreAudio, with full reversible preference backup.
//

import Foundation
import ScriptingBridge

public struct StereoMasterPreferencesAccessor: Sendable {
    public let readDolbyAtmos: @Sendable () -> Int?
    public let writeDolbyAtmos: @Sendable (Int?) -> Void
    public let readLosslessEnabled: @Sendable () -> Bool?
    public let writeLosslessEnabled: @Sendable (Bool?) -> Void
    public let readStreamQuality: @Sendable () -> Int?
    public let writeStreamQuality: @Sendable (Int?) -> Void
    public let readDownloadQuality: @Sendable () -> Int?
    public let writeDownloadQuality: @Sendable (Int?) -> Void
    public let readSoundCheckEnabled: @Sendable () -> Bool?
    public let writeSoundCheckEnabled: @Sendable (Bool?) -> Void
    public let readSoundEnhancerEnabled: @Sendable () -> Bool?
    public let writeSoundEnhancerEnabled: @Sendable (Bool?) -> Void
    public let readEQEnabled: @Sendable () -> Bool?
    public let writeEQEnabled: @Sendable (Bool?) -> Void

    public init(
        readDolbyAtmos: @escaping @Sendable () -> Int?,
        writeDolbyAtmos: @escaping @Sendable (Int?) -> Void,
        readLosslessEnabled: @escaping @Sendable () -> Bool?,
        writeLosslessEnabled: @escaping @Sendable (Bool?) -> Void,
        readStreamQuality: @escaping @Sendable () -> Int?,
        writeStreamQuality: @escaping @Sendable (Int?) -> Void,
        readDownloadQuality: @escaping @Sendable () -> Int? = { nil },
        writeDownloadQuality: @escaping @Sendable (Int?) -> Void = { _ in },
        readSoundCheckEnabled: @escaping @Sendable () -> Bool? = { nil },
        writeSoundCheckEnabled: @escaping @Sendable (Bool?) -> Void = { _ in },
        readSoundEnhancerEnabled: @escaping @Sendable () -> Bool? = { nil },
        writeSoundEnhancerEnabled: @escaping @Sendable (Bool?) -> Void = { _ in },
        readEQEnabled: @escaping @Sendable () -> Bool? = { nil },
        writeEQEnabled: @escaping @Sendable (Bool?) -> Void = { _ in }
    ) {
        self.readDolbyAtmos = readDolbyAtmos
        self.writeDolbyAtmos = writeDolbyAtmos
        self.readLosslessEnabled = readLosslessEnabled
        self.writeLosslessEnabled = writeLosslessEnabled
        self.readStreamQuality = readStreamQuality
        self.writeStreamQuality = writeStreamQuality
        self.readDownloadQuality = readDownloadQuality
        self.writeDownloadQuality = writeDownloadQuality
        self.readSoundCheckEnabled = readSoundCheckEnabled
        self.writeSoundCheckEnabled = writeSoundCheckEnabled
        self.readSoundEnhancerEnabled = readSoundEnhancerEnabled
        self.writeSoundEnhancerEnabled = writeSoundEnhancerEnabled
        self.readEQEnabled = readEQEnabled
        self.writeEQEnabled = writeEQEnabled
    }
}

extension BitPerfectLogMonitor {

    // Verified `com.apple.Music` preference constants (`MAPreferences` / `PreferencesObj` & `Music.sdef`):
    // - `preferredDolbyAtmosPlaySetting`: 10 = Automatic (idx 0), 20 = Always On (idx 1), 30 = Off (idx 2)
    // - `losslessEnabled`: true = Enable Lossless Audio
    // - `preferredStreamPlaybackAudioQuality`: 10 = High Quality AAC 256 (idx 0), 15 = Lossless 24/48 (idx 1), 20 = Hi-Res Lossless 24/192 (idx 2)
    // - `preferredDownloadAudioQuality`: 10 = AAC 256, 15 = Lossless 24/48, 20 = Hi-Res Lossless 24/192
    // - `optimizeSongVolume`: Bool = Music.app internal Sound Check digital Float32 gain normalization
    // - `soundEnhancerEnabled`: Bool = Music.app internal SoundEnhancerEffectsProcessor
    // - `eqEnabled` + ScriptingBridge `EQEnabled` (`pEQ `): Bool = Music.app internal 10-band Graphic Equalizer
    public static let musicDolbyAtmosAutomatic = 10
    public static let musicDolbyAtmosAlwaysOn = 20
    public static let musicDolbyAtmosOff = 30

    public static let musicStreamQualityAAC256 = 10
    public static let musicStreamQualityLossless48k = 15
    public static let musicStreamQualityHiRes192k = 20

    private static let kSavedBackupExistsKey = "StereoMasterSavedHasBackup"
    private static let kSavedExtendedDSPBackupExistsKey = "StereoMasterSavedHasExtendedDSPBackup"
    private static let kSavedDolbyAtmosKey = "StereoMasterSavedDolbyAtmosSetting"
    private static let kSavedLosslessEnabledKey = "StereoMasterSavedLosslessEnabled"
    private static let kSavedStreamQualityKey = "StereoMasterSavedStreamQuality"
    private static let kSavedDownloadQualityKey = "StereoMasterSavedDownloadQuality"
    private static let kSavedSoundCheckKey = "StereoMasterSavedSoundCheckEnabled"
    private static let kSavedSoundEnhancerKey = "StereoMasterSavedSoundEnhancerEnabled"
    private static let kSavedEQEnabledKey = "StereoMasterSavedEQEnabled"

    /// Reads Music.app's authoritative `optimizeSongVolume` ("Sound Check") preference from `com.apple.Music`.
    /// Returns `false` when Stereo Master Enforcement is active or `optimizeSongVolume == 0`,
    /// `true` when `optimizeSongVolume == 1`, and `nil` only if no preference exists on disk.
    public func readMusicAppDigitalSoundCheckPreference() -> Bool? {
        stereoMasterPrefLock.lock()
        let testAccessor = musicStereoMasterPrefAccessorForTesting
        stereoMasterPrefLock.unlock()

        if let testAccessor {
            return testAccessor.readSoundCheckEnabled()
        }
        if isStereoMasterEnforcementEnabled {
            return false
        }
        guard !PlaybackRouter.shared.isTestingEnvironment else {
            return nil
        }
        let domain = "com.apple.Music" as CFString
        let soundCheckKey = "optimizeSongVolume" as CFString
        if let raw = CFPreferencesCopyAppValue(soundCheckKey, domain) as? NSNumber {
            return raw.boolValue
        }
        return UserDefaults(suiteName: "com.apple.Music")?.object(forKey: "optimizeSongVolume") as? Bool
    }

    public func syncMusicAppStereoMasterPreferences(
        enabled: Bool,
        minimumEnforceInterval: TimeInterval = 0
    ) {
        stereoMasterPrefLock.lock()
        defer { stereoMasterPrefLock.unlock() }

        if enabled && minimumEnforceInterval > 0 {
            let now = Date()
            if now.timeIntervalSince(lastStereoMasterEnforcementAt) < minimumEnforceInterval {
                return
            }
            lastStereoMasterEnforcementAt = now
        }

        let accessor: StereoMasterPreferencesAccessor
        if let testAccessor = musicStereoMasterPrefAccessorForTesting {
            accessor = testAccessor
        } else {
            guard !PlaybackRouter.shared.isTestingEnvironment else { return }
            let domain = "com.apple.Music" as CFString
            let atmosKey = "preferredDolbyAtmosPlaySetting" as CFString
            let losslessKey = "losslessEnabled" as CFString
            let streamQualKey = "preferredStreamPlaybackAudioQuality" as CFString
            let downloadQualKey = "preferredDownloadAudioQuality" as CFString
            let soundCheckKey = "optimizeSongVolume" as CFString
            let soundEnhancerKey = "soundEnhancerEnabled" as CFString
            let eqPrefKey = "eqEnabled" as CFString

            let readBoolPref: @Sendable (CFString) -> Bool? = { key in
                CFPreferencesAppSynchronize(domain)
                guard let raw = CFPreferencesCopyAppValue(key, domain) as? NSNumber else { return nil }
                return raw.boolValue
            }
            let writeBoolPref: @Sendable (CFString, Bool?) -> Void = { key, newVal in
                let cfVal: CFPropertyList? = newVal.map { $0 ? kCFBooleanTrue : kCFBooleanFalse }
                CFPreferencesSetAppValue(key, cfVal, domain)
                CFPreferencesAppSynchronize(domain)
            }
            let readIntPref: @Sendable (CFString) -> Int? = { key in
                CFPreferencesAppSynchronize(domain)
                guard let raw = CFPreferencesCopyAppValue(key, domain) as? NSNumber else { return nil }
                return raw.intValue
            }
            let writeIntPref: @Sendable (CFString, Int?) -> Void = { key, newVal in
                let cfVal: CFPropertyList? = newVal.map { NSNumber(value: $0) }
                CFPreferencesSetAppValue(key, cfVal, domain)
                CFPreferencesAppSynchronize(domain)
            }

            accessor = StereoMasterPreferencesAccessor(
                readDolbyAtmos: { readIntPref(atmosKey) },
                writeDolbyAtmos: { writeIntPref(atmosKey, $0) },
                readLosslessEnabled: { readBoolPref(losslessKey) },
                writeLosslessEnabled: { writeBoolPref(losslessKey, $0) },
                readStreamQuality: { readIntPref(streamQualKey) },
                writeStreamQuality: { writeIntPref(streamQualKey, $0) },
                readDownloadQuality: { readIntPref(downloadQualKey) },
                writeDownloadQuality: { writeIntPref(downloadQualKey, $0) },
                readSoundCheckEnabled: { readBoolPref(soundCheckKey) },
                writeSoundCheckEnabled: { writeBoolPref(soundCheckKey, $0) },
                readSoundEnhancerEnabled: { readBoolPref(soundEnhancerKey) },
                writeSoundEnhancerEnabled: { writeBoolPref(soundEnhancerKey, $0) },
                readEQEnabled: {
                    if !AppleScriptExecutor.shared.isBusy,
                       let app = MusicAppProvider.shared.getMusicApp(),
                       let liveEQ = app.EQEnabled {
                        return liveEQ
                    }
                    return readBoolPref(eqPrefKey)
                },
                writeEQEnabled: { newVal in
                    writeBoolPref(eqPrefKey, newVal)
                    if let target = newVal,
                       !AppleScriptExecutor.shared.isBusy,
                       let app = MusicAppProvider.shared.getMusicApp(),
                       let sbObj = app as? SBObject {
                        if app.EQEnabled != target {
                            sbObj.setValue(target, forKey: "EQEnabled")
                        }
                    }
                }
            )
        }

        let storage = AppStorageProvider.shared

        if enabled {
            let curAtmos = accessor.readDolbyAtmos()
            let curLossless = accessor.readLosslessEnabled()
            let curStreamQual = accessor.readStreamQuality()
            let curDownloadQual = accessor.readDownloadQuality()
            let curSoundCheck = accessor.readSoundCheckEnabled()
            let curSoundEnhancer = accessor.readSoundEnhancerEnabled()
            let curEQ = accessor.readEQEnabled()

            if !storage.bool(forKey: Self.kSavedBackupExistsKey) {
                storage.set(curAtmos ?? -1, forKey: Self.kSavedDolbyAtmosKey)
                storage.set(curLossless.map { $0 ? 1 : 0 } ?? -1, forKey: Self.kSavedLosslessEnabledKey)
                storage.set(curStreamQual ?? -1, forKey: Self.kSavedStreamQualityKey)
                storage.set(true, forKey: Self.kSavedBackupExistsKey)
            }
            if !storage.bool(forKey: Self.kSavedExtendedDSPBackupExistsKey) {
                storage.set(curDownloadQual ?? -1, forKey: Self.kSavedDownloadQualityKey)
                storage.set(curSoundCheck.map { $0 ? 1 : 0 } ?? -1, forKey: Self.kSavedSoundCheckKey)
                storage.set(curSoundEnhancer.map { $0 ? 1 : 0 } ?? -1, forKey: Self.kSavedSoundEnhancerKey)
                storage.set(curEQ.map { $0 ? 1 : 0 } ?? -1, forKey: Self.kSavedEQEnabledKey)
                storage.set(true, forKey: Self.kSavedExtendedDSPBackupExistsKey)
            }

            var changed: [String] = []
            if curAtmos != Self.musicDolbyAtmosOff {
                accessor.writeDolbyAtmos(Self.musicDolbyAtmosOff)
                changed.append("DolbyAtmos=Off(30)")
            }
            if curLossless != true {
                accessor.writeLosslessEnabled(true)
                changed.append("losslessEnabled=true")
            }
            if curStreamQual != Self.musicStreamQualityHiRes192k {
                accessor.writeStreamQuality(Self.musicStreamQualityHiRes192k)
                changed.append("StreamQuality=HiRes24/192(20)")
            }
            if curDownloadQual != Self.musicStreamQualityHiRes192k {
                accessor.writeDownloadQuality(Self.musicStreamQualityHiRes192k)
                changed.append("DownloadQuality=HiRes24/192(20)")
            }
            if curSoundCheck != false {
                accessor.writeSoundCheckEnabled(false)
                changed.append("SoundCheck=false")
            }
            if curSoundEnhancer != false {
                accessor.writeSoundEnhancerEnabled(false)
                changed.append("SoundEnhancer=false")
            }
            if curEQ != false {
                accessor.writeEQEnabled(false)
                changed.append("EQ=false")
            }

            if !changed.isEmpty {
                NSLog("[BitPerfectLogMonitor] 🛡 Stereo Master Enforcement ON: Applied Music.app settings [%@]", changed.joined(separator: ", "))
            }
        } else {
            guard storage.bool(forKey: Self.kSavedBackupExistsKey) else { return }

            let savedAtmos = storage.integer(forKey: Self.kSavedDolbyAtmosKey)
            let savedLossless = storage.integer(forKey: Self.kSavedLosslessEnabledKey)
            let savedStreamQual = storage.integer(forKey: Self.kSavedStreamQualityKey)
            let hasExtended = storage.bool(forKey: Self.kSavedExtendedDSPBackupExistsKey)
            let savedDownloadQual = storage.integer(forKey: Self.kSavedDownloadQualityKey)
            let savedSoundCheck = storage.integer(forKey: Self.kSavedSoundCheckKey)
            let savedSoundEnhancer = storage.integer(forKey: Self.kSavedSoundEnhancerKey)
            let savedEQ = storage.integer(forKey: Self.kSavedEQEnabledKey)

            storage.removeObject(forKey: Self.kSavedBackupExistsKey)
            storage.removeObject(forKey: Self.kSavedExtendedDSPBackupExistsKey)
            storage.removeObject(forKey: Self.kSavedDolbyAtmosKey)
            storage.removeObject(forKey: Self.kSavedLosslessEnabledKey)
            storage.removeObject(forKey: Self.kSavedStreamQualityKey)
            storage.removeObject(forKey: Self.kSavedDownloadQualityKey)
            storage.removeObject(forKey: Self.kSavedSoundCheckKey)
            storage.removeObject(forKey: Self.kSavedSoundEnhancerKey)
            storage.removeObject(forKey: Self.kSavedEQEnabledKey)

            accessor.writeDolbyAtmos(savedAtmos >= 0 ? savedAtmos : nil)
            accessor.writeLosslessEnabled(savedLossless >= 0 ? (savedLossless != 0) : nil)
            accessor.writeStreamQuality(savedStreamQual >= 0 ? savedStreamQual : nil)
            if hasExtended {
                accessor.writeDownloadQuality(savedDownloadQual >= 0 ? savedDownloadQual : nil)
                accessor.writeSoundCheckEnabled(savedSoundCheck >= 0 ? (savedSoundCheck != 0) : nil)
                accessor.writeSoundEnhancerEnabled(savedSoundEnhancer >= 0 ? (savedSoundEnhancer != 0) : nil)
                accessor.writeEQEnabled(savedEQ >= 0 ? (savedEQ != 0) : nil)
            }

            NSLog("[BitPerfectLogMonitor] 🔄 Stereo Master Enforcement OFF: Restored Music.app Dolby Atmos, DSP & Streaming quality preferences")
        }
    }
}
