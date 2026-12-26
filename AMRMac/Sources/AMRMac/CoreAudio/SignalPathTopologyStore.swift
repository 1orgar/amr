//
//  SignalPathTopologyStore.swift
//  AMRMac
//
//  Per-output-device visual hardware chain topology for the Signal Path Inspector
//  (e.g. USB -> DDC -> I²S -> DAC -> XLR -> Preamp -> Power Amp -> Speakers).
//  Bound to each output device's persistent CoreAudio UID / UPnP UDN and configured
//  exclusively in macOS Settings. Purely visual metadata: zero impact on audio processing.
//

import Foundation

public enum SignalPathStagePlacement: String, Codable, CaseIterable, Sendable {
    case beforeDac = "before_dac"
    case afterDac = "after_dac"
    case afterAmp = "after_amp"

    public func localizedTitle(isEn: Bool) -> String {
        switch self {
        case .beforeDac:
            return isEn ? "Before DAC (Digital Transport / DDC)" : "До ЦАП (цифровой транспорт / DDC)"
        case .afterDac:
            return isEn ? "After DAC (Before Preamp / Amp)" : "После ЦАП (до преда / усилителя)"
        case .afterAmp:
            return isEn ? "After Preamp / Amp (Power Amp / Speakers)" : "После преда / усилителя (мощник / акустика)"
        }
    }
}

/// Роль управляемого по TCP усилительного каскада (`ExternalAmpTCPController`), который может выступать
/// как предварительным усилителем (`Пред` с последующим мощником/акустикой), так и интегральным усилителем / AV-процессором.
public enum SignalPathControlledAmpRole: String, Codable, CaseIterable, Sendable {
    case integratedAmp = "integrated_amp"
    case preamp = "preamp"
    case avProcessor = "av_processor"
    case headphoneAmp = "headphone_amp"
    case powerAmp = "power_amp"

    public func localizedMenuTitle(isEn: Bool) -> String {
        switch self {
        case .integratedAmp:
            return isEn ? "Integrated Amplifier" : "Интегральный усилитель"
        case .preamp:
            return isEn ? "Preamplifier (Preamp)" : "Предварительный усилитель (Пред)"
        case .avProcessor:
            return isEn ? "AV Processor / Receiver" : "AV-процессор / Ресивер"
        case .headphoneAmp:
            return isEn ? "Headphone Amplifier" : "Усилитель для наушников"
        case .powerAmp:
            return isEn ? "Power Amplifier (with Attenuator)" : "Усилитель мощности (с РГ)"
        }
    }

    public func localizedBadgeTitle(isEn: Bool) -> String {
        switch self {
        case .integratedAmp:
            return isEn ? "AMPLIFIER" : "УСИЛИТЕЛЬ"
        case .preamp:
            return isEn ? "PREAMPLIFIER" : "ПРЕДУСИЛИТЕЛЬ"
        case .avProcessor:
            return isEn ? "AV PROCESSOR" : "AV-ПРОЦЕССОР"
        case .headphoneAmp:
            return isEn ? "HEADPHONE AMPLIFIER" : "УСИЛИТЕЛЬ НАУШНИКОВ"
        case .powerAmp:
            return isEn ? "POWER AMPLIFIER" : "УСИЛИТЕЛЬ МОЩНОСТИ"
        }
    }

    public func localizedShortLabel(isEn: Bool) -> String {
        switch self {
        case .integratedAmp:
            return isEn ? "Amp" : "Усилитель"
        case .preamp:
            return isEn ? "Preamp" : "Пред"
        case .avProcessor:
            return isEn ? "AV Proc" : "AV-проц."
        case .headphoneAmp:
            return isEn ? "Head-Amp" : "Усил. наушн."
        case .powerAmp:
            return isEn ? "Power Amp" : "Мощник"
        }
    }
}

public enum SignalPathStageRole: String, Codable, CaseIterable, Sendable {
    case ddc = "ddc"
    case reclocker = "reclocker"
    case streamer = "streamer"
    case dac = "dac"
    case preamp = "preamp"
    case powerAmp = "power_amp"
    case integratedAmp = "integrated_amp"
    case headphoneAmp = "headphone_amp"
    case speakers = "speakers"
    case custom = "custom"

    public var defaultPlacement: SignalPathStagePlacement {
        switch self {
        case .ddc, .reclocker, .streamer:
            return .beforeDac
        case .dac, .preamp, .integratedAmp, .headphoneAmp:
            return .afterDac
        case .powerAmp, .speakers:
            return .afterAmp
        case .custom:
            return .afterDac
        }
    }

    public var defaultConnection: String {
        switch self {
        case .ddc: return "USB → I²S"
        case .reclocker: return "USB 2.0 • OCXO"
        case .streamer: return "Ethernet → USB"
        case .dac: return "I²S LVDS"
        case .preamp: return "XLR Balanced"
        case .powerAmp: return "XLR Balanced"
        case .integratedAmp: return "XLR / RCA"
        case .headphoneAmp: return "XLR Balanced"
        case .speakers: return "Speaker Cable"
        case .custom: return "XLR / RCA"
        }
    }

    public func localizedMenuTitle(isEn: Bool) -> String {
        switch self {
        case .ddc:
            return isEn ? "DDC (USB → I²S / AES / Coax)" : "DDC-конвертер (USB → I²S / AES / Coax)"
        case .reclocker:
            return isEn ? "USB Reclocker / Master Clock" : "USB-реклокер / Мастер-клок"
        case .streamer:
            return isEn ? "Network Transport / Bridge" : "Сетевой транспорт / мост"
        case .dac:
            return isEn ? "External DAC (Downstream)" : "Внешний ЦАП (после DDC)"
        case .preamp:
            return isEn ? "Preamplifier" : "Предварительный усилитель (Пред)"
        case .powerAmp:
            return isEn ? "Power Amplifier" : "Усилитель мощности (Мощник)"
        case .integratedAmp:
            return isEn ? "Integrated Amplifier" : "Интегральный усилитель"
        case .headphoneAmp:
            return isEn ? "Headphone Amplifier" : "Усилитель для наушников"
        case .speakers:
            return isEn ? "Speakers / Headphones" : "Акустика / Наушники"
        case .custom:
            return isEn ? "Other Audio Component" : "Другое устройство тракта"
        }
    }

    public func localizedBadgeTitle(isEn: Bool) -> String {
        switch self {
        case .ddc: return isEn ? "DDC CONVERTER" : "DDC КОНВЕРТЕР"
        case .reclocker: return isEn ? "MASTER CLOCK / RECLOCKER" : "МАСТЕР-КЛОК / РЕКЛОКЕР"
        case .streamer: return isEn ? "DIGITAL BRIDGE" : "ЦИФРОВОЙ ТРАНСПОРТ"
        case .dac: return isEn ? "EXTERNAL DAC" : "ВНЕШНИЙ ЦАП"
        case .preamp: return isEn ? "PREAMPLIFIER" : "ПРЕДУСИЛИТЕЛЬ"
        case .powerAmp: return isEn ? "POWER AMPLIFIER" : "УСИЛИТЕЛЬ МОЩНОСТИ"
        case .integratedAmp: return isEn ? "INTEGRATED AMPLIFIER" : "ИНТЕГРАЛЬНЫЙ УСИЛИТЕЛЬ"
        case .headphoneAmp: return isEn ? "HEADPHONE AMPLIFIER" : "УСИЛИТЕЛЬ НАУШНИКОВ"
        case .speakers: return isEn ? "OUTPUT TRANSDUCERS" : "АКУСТИКА / НАУШНИКИ"
        case .custom: return isEn ? "SIGNAL STAGE" : "УСТРОЙСТВО ТРАКТА"
        }
    }

    public func localizedShortLabel(isEn: Bool) -> String {
        switch self {
        case .ddc: return "DDC"
        case .reclocker: return isEn ? "Clock" : "Клок"
        case .streamer: return isEn ? "Bridge" : "Транспорт"
        case .dac: return isEn ? "DAC" : "ЦАП"
        case .preamp: return isEn ? "Preamp" : "Пред"
        case .powerAmp: return isEn ? "Power Amp" : "Мощник"
        case .integratedAmp: return isEn ? "Amp" : "Усилитель"
        case .headphoneAmp: return isEn ? "Head-Amp" : "Усил. наушн."
        case .speakers: return isEn ? "Speakers" : "Акустика"
        case .custom: return isEn ? "Stage" : "Узел"
        }
    }
}

public struct SignalPathCustomNode: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var role: SignalPathStageRole
    public var name: String
    public var connection: String
    public var details: String
    public var placement: SignalPathStagePlacement
    public var isEnabled: Bool

    public init(
        id: String = UUID().uuidString.lowercased(),
        role: SignalPathStageRole = .ddc,
        name: String,
        connection: String? = nil,
        details: String = "",
        placement: SignalPathStagePlacement? = nil,
        isEnabled: Bool = true
    ) {
        let cleanId = SignalPathTopologyStore.sanitizeText(id, maxLength: 64)
        self.id = cleanId.isEmpty ? UUID().uuidString.lowercased() : cleanId
        self.role = role
        let cleanName = SignalPathTopologyStore.sanitizeText(name, maxLength: 72)
        self.name = cleanName.isEmpty ? role.localizedShortLabel(isEn: AMRLocalization.isEnglish) : cleanName
        let rawConn = connection.map { SignalPathTopologyStore.sanitizeText($0, maxLength: 48) } ?? ""
        self.connection = rawConn.isEmpty ? role.defaultConnection : rawConn
        self.details = SignalPathTopologyStore.sanitizeText(details, maxLength: 120)
        self.placement = placement ?? role.defaultPlacement
        self.isEnabled = isEnabled
    }

    public func toDictionary() -> [String: Any] {
        return [
            "id": id,
            "role": role.rawValue,
            "name": name,
            "connection": connection,
            "details": details,
            "placement": placement.rawValue,
            "enabled": isEnabled
        ]
    }

    public static func fromDictionary(_ dict: [String: Any]) -> SignalPathCustomNode? {
        let roleRaw = ((dict["role"] as? String) ?? "custom").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let role = SignalPathStageRole(rawValue: roleRaw) ?? .custom
        let rawName = (dict["name"] as? String) ?? ""
        let cleanName = SignalPathTopologyStore.sanitizeText(rawName, maxLength: 72)
        guard !cleanName.isEmpty else { return nil }
        let id = (dict["id"] as? String) ?? UUID().uuidString.lowercased()
        let connection = dict["connection"] as? String
        let details = (dict["details"] as? String) ?? ""
        let placementRaw = ((dict["placement"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let placement = SignalPathStagePlacement(rawValue: placementRaw) ?? role.defaultPlacement
        let enabled = (dict["enabled"] as? Bool) ?? (dict["is_enabled"] as? Bool) ?? (dict["isEnabled"] as? Bool) ?? true
        return SignalPathCustomNode(
            id: id,
            role: role,
            name: cleanName,
            connection: connection,
            details: details,
            placement: placement,
            isEnabled: enabled
        )
    }
}

public struct SignalPathTopologyConfig: Codable, Equatable, Sendable {
    public static let maxCustomNodes = 16

    public var nodes: [SignalPathCustomNode]
    public var dacNameOverride: String
    public var dacConnectionLabel: String
    public var ampRole: SignalPathControlledAmpRole
    public var ampNameOverride: String
    public var ampConnectionLabel: String
    public var updatedAt: TimeInterval

    private enum CodingKeys: String, CodingKey {
        case nodes
        case dacNameOverride
        case dacConnectionLabel
        case ampRole
        case ampNameOverride
        case ampConnectionLabel
        case updatedAt
    }

    public init(
        nodes: [SignalPathCustomNode] = [],
        dacNameOverride: String = "",
        dacConnectionLabel: String = "",
        ampRole: SignalPathControlledAmpRole = .integratedAmp,
        ampNameOverride: String = "",
        ampConnectionLabel: String = "",
        updatedAt: TimeInterval = 0
    ) {
        self.nodes = Array(nodes.prefix(Self.maxCustomNodes))
        self.dacNameOverride = SignalPathTopologyStore.sanitizeText(dacNameOverride, maxLength: 72)
        self.dacConnectionLabel = SignalPathTopologyStore.sanitizeText(dacConnectionLabel, maxLength: 48)
        self.ampRole = ampRole
        self.ampNameOverride = SignalPathTopologyStore.sanitizeText(ampNameOverride, maxLength: 72)
        self.ampConnectionLabel = SignalPathTopologyStore.sanitizeText(ampConnectionLabel, maxLength: 48)
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedNodes = (try? c.decodeIfPresent([SignalPathCustomNode].self, forKey: .nodes)) ?? []
        self.nodes = Array(decodedNodes.prefix(Self.maxCustomNodes))
        self.dacNameOverride = SignalPathTopologyStore.sanitizeText(
            (try? c.decodeIfPresent(String.self, forKey: .dacNameOverride)) ?? "",
            maxLength: 72
        )
        self.dacConnectionLabel = SignalPathTopologyStore.sanitizeText(
            (try? c.decodeIfPresent(String.self, forKey: .dacConnectionLabel)) ?? "",
            maxLength: 48
        )
        self.ampRole = (try? c.decodeIfPresent(SignalPathControlledAmpRole.self, forKey: .ampRole)) ?? .integratedAmp
        self.ampNameOverride = SignalPathTopologyStore.sanitizeText(
            (try? c.decodeIfPresent(String.self, forKey: .ampNameOverride)) ?? "",
            maxLength: 72
        )
        self.ampConnectionLabel = SignalPathTopologyStore.sanitizeText(
            (try? c.decodeIfPresent(String.self, forKey: .ampConnectionLabel)) ?? "",
            maxLength: 48
        )
        self.updatedAt = (try? c.decodeIfPresent(TimeInterval.self, forKey: .updatedAt)) ?? 0
    }

    public var hasAmpCustomization: Bool {
        ampRole != .integratedAmp || !ampNameOverride.isEmpty || !ampConnectionLabel.isEmpty
    }

    public var hasActiveCustomization: Bool {
        !dacNameOverride.isEmpty || !dacConnectionLabel.isEmpty || hasAmpCustomization || nodes.contains(where: { $0.isEnabled })
    }

    public var hasAnyContent: Bool {
        !dacNameOverride.isEmpty || !dacConnectionLabel.isEmpty || hasAmpCustomization || !nodes.isEmpty
    }

    public func toDictionary() -> [String: Any] {
        return [
            "nodes": nodes.map { $0.toDictionary() },
            "dac_name_override": dacNameOverride,
            "dac_connection_label": dacConnectionLabel,
            "amp_role": ampRole.rawValue,
            "amp_name_override": ampNameOverride,
            "amp_connection_label": ampConnectionLabel,
            "updated_at": updatedAt
        ]
    }
}

public struct SignalPathDeviceProfile: Codable, Equatable, Sendable {
    public var deviceKey: String
    public var deviceName: String
    public var topology: SignalPathTopologyConfig

    public init(
        deviceKey: String,
        deviceName: String = "",
        topology: SignalPathTopologyConfig = SignalPathTopologyConfig()
    ) {
        self.deviceKey = SignalPathTopologyStore.sanitizeText(deviceKey, maxLength: 192)
        self.deviceName = SignalPathTopologyStore.sanitizeText(deviceName, maxLength: 96)
        self.topology = SignalPathTopologyConfig(
            nodes: topology.nodes,
            dacNameOverride: topology.dacNameOverride,
            dacConnectionLabel: topology.dacConnectionLabel,
            ampRole: topology.ampRole,
            ampNameOverride: topology.ampNameOverride,
            ampConnectionLabel: topology.ampConnectionLabel,
            updatedAt: topology.updatedAt
        )
    }
}

public struct SignalPathTopologyCatalog: Codable, Equatable, Sendable {
    public static let maxStoredDevices = 48

    public var profilesByDevice: [String: SignalPathDeviceProfile]
    public var fallbackTopology: SignalPathTopologyConfig

    public init(
        profilesByDevice: [String: SignalPathDeviceProfile] = [:],
        fallbackTopology: SignalPathTopologyConfig = SignalPathTopologyConfig()
    ) {
        var cleaned: [String: SignalPathDeviceProfile] = [:]
        let orderedPairs = profilesByDevice.sorted { lhs, rhs in
            if lhs.value.topology.updatedAt != rhs.value.topology.updatedAt {
                return lhs.value.topology.updatedAt > rhs.value.topology.updatedAt
            }
            return lhs.key < rhs.key
        }
        for (rawKey, prof) in orderedPairs {
            guard cleaned.count < Self.maxStoredDevices else { break }
            guard let normKey = SignalPathTopologyStore.normalizeDeviceKey(rawKey),
                  prof.topology.hasAnyContent else { continue }
            cleaned[normKey] = SignalPathDeviceProfile(
                deviceKey: normKey,
                deviceName: prof.deviceName,
                topology: prof.topology
            )
        }
        self.profilesByDevice = cleaned
        self.fallbackTopology = SignalPathTopologyConfig(
            nodes: fallbackTopology.nodes,
            dacNameOverride: fallbackTopology.dacNameOverride,
            dacConnectionLabel: fallbackTopology.dacConnectionLabel,
            ampRole: fallbackTopology.ampRole,
            ampNameOverride: fallbackTopology.ampNameOverride,
            ampConnectionLabel: fallbackTopology.ampConnectionLabel,
            updatedAt: fallbackTopology.updatedAt
        )
    }
}

public final class SignalPathTopologyStore: @unchecked Sendable {
    public static let shared = SignalPathTopologyStore()

    private let lock = NSLock()
    private let legacyStorageKey: String
    private let catalogStorageKey: String
    private var catalog: SignalPathTopologyCatalog

    public init(storageKey: String = "AMRSignalPathTopologyV1") {
        self.legacyStorageKey = storageKey
        self.catalogStorageKey = "\(storageKey).PerDeviceV2"

        if let data = AppStorageProvider.shared.data(forKey: self.catalogStorageKey),
           let decoded = try? JSONDecoder().decode(SignalPathTopologyCatalog.self, from: data) {
            self.catalog = SignalPathTopologyCatalog(
                profilesByDevice: decoded.profilesByDevice,
                fallbackTopology: decoded.fallbackTopology
            )
        } else if let legacyData = AppStorageProvider.shared.data(forKey: storageKey),
                  let legacyDecoded = try? JSONDecoder().decode(SignalPathTopologyConfig.self, from: legacyData) {
            let cleanLegacy = SignalPathTopologyConfig(
                nodes: legacyDecoded.nodes,
                dacNameOverride: legacyDecoded.dacNameOverride,
                dacConnectionLabel: legacyDecoded.dacConnectionLabel,
                updatedAt: legacyDecoded.updatedAt
            )
            var migrated = SignalPathTopologyCatalog()
            if cleanLegacy.hasAnyContent {
                if storageKey == "AMRSignalPathTopologyV1",
                   let active = Self.resolveActiveOutputDevice() {
                    migrated.profilesByDevice[active.key] = SignalPathDeviceProfile(
                        deviceKey: active.key,
                        deviceName: active.name,
                        topology: cleanLegacy
                    )
                } else {
                    migrated.fallbackTopology = cleanLegacy
                }
            }
            self.catalog = migrated
            if let encoded = try? JSONEncoder().encode(migrated) {
                AppStorageProvider.shared.set(encoded, forKey: self.catalogStorageKey)
            }
        } else {
            self.catalog = SignalPathTopologyCatalog()
        }
    }

    public static func normalizeDeviceKey(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = sanitizeText(raw, maxLength: 192)
        guard !cleaned.isEmpty,
              !cleaned.contains("AMR-Tap-Aggregate"),
              !cleaned.contains("AMR Tap Aggregate"),
              cleaned != AMRHiResBridgeManager.bridgeDeviceUID else {
            return nil
        }
        return cleaned
    }

    public static func deviceKeyForCoreAudio(uid: String, fallbackName: String) -> String {
        if let cleanUID = normalizeDeviceKey(uid) {
            return cleanUID
        }
        let cleanName = sanitizeText(fallbackName, maxLength: 96)
        return cleanName.isEmpty ? "coreaudio:default" : "coreaudio:\(cleanName)"
    }

    /// Resolves the persistent identifier & display name of the currently active audio output device
    /// (UPnP/DLNA/BluOS renderer, Hog-Mode DSP external DAC even while `AMRHiResBridge` is system default,
    /// or macOS CoreAudio Default Output device).
    public static func resolveActiveOutputDevice() -> (key: String, name: String)? {
        if let dlna = DLNADiscoveryManager.shared.getActiveRenderer() {
            return ("dlna:\(dlna.id)", dlna.friendlyName)
        }
        if let dspDev = AudioEngineController.shared.activeHardwareOutputDeviceInfo,
           let key = normalizeDeviceKey(dspDev.uid) {
            return (key, dspDev.name)
        }
        let coreDevices = CoreAudioDeviceManager.shared.getOutputDevices().filter {
            !$0.name.contains("AMR Tap Aggregate") && !$0.uid.contains("AMR-Tap-Aggregate")
        }
        if AMRHiResBridgeManager.shared.isVirtualBridgeCurrentlyDefaultOutput,
           let preUID = normalizeDeviceKey(AMRHiResBridgeManager.shared.savedPreBridgeOutputUID) {
            let knownName = coreDevices.first(where: { $0.uid == preUID })?.name ?? preUID
            return (preUID, knownName)
        }
        if let defDev = coreDevices.first(where: { $0.isDefault }) ?? CoreAudioDeviceManager.shared.getDefaultOutputDevice(),
           !defDev.name.contains("AMR Tap Aggregate"),
           defDev.uid != AMRHiResBridgeManager.bridgeDeviceUID {
            let key = deviceKeyForCoreAudio(uid: defDev.uid, fallbackName: defDev.name)
            return (key, defDev.name)
        }
        return nil
    }

    public var catalogSnapshot: SignalPathTopologyCatalog {
        lock.lock()
        defer { lock.unlock() }
        return catalog
    }

    @discardableResult
    public func replaceCatalog(_ newCatalog: SignalPathTopologyCatalog) -> SignalPathTopologyCatalog {
        let sanitized = SignalPathTopologyCatalog(
            profilesByDevice: newCatalog.profilesByDevice,
            fallbackTopology: newCatalog.fallbackTopology
        )
        lock.lock()
        catalog = sanitized
        lock.unlock()
        persist(sanitized)
        return sanitized
    }

    public func configuredProfiles() -> [SignalPathDeviceProfile] {
        lock.lock()
        let values = Array(catalog.profilesByDevice.values)
        lock.unlock()
        return values
            .filter { $0.topology.hasAnyContent }
            .sorted { lhs, rhs in
                let lName = lhs.deviceName.isEmpty ? lhs.deviceKey : lhs.deviceName
                let rName = rhs.deviceName.isEmpty ? rhs.deviceKey : rhs.deviceName
                return lName.localizedCaseInsensitiveCompare(rName) == .orderedAscending
            }
    }

    public func topology(forDeviceKey deviceKey: String?) -> SignalPathTopologyConfig {
        let normKey = Self.normalizeDeviceKey(deviceKey)
        lock.lock()
        defer { lock.unlock() }
        if let k = normKey {
            return catalog.profilesByDevice[k]?.topology ?? SignalPathTopologyConfig()
        }
        return catalog.fallbackTopology
    }

    public var current: SignalPathTopologyConfig {
        let activeKey = (legacyStorageKey == "AMRSignalPathTopologyV1")
            ? Self.resolveActiveOutputDevice()?.key
            : nil
        return topology(forDeviceKey: activeKey)
    }

    private func resolveTargetDevice(explicitKey: String?, explicitName: String?) -> (key: String?, name: String) {
        if let normExplicit = Self.normalizeDeviceKey(explicitKey) {
            let cleanName = Self.sanitizeText(explicitName ?? "", maxLength: 96)
            return (normExplicit, cleanName)
        }
        if legacyStorageKey == "AMRSignalPathTopologyV1",
           let active = Self.resolveActiveOutputDevice() {
            let cleanName = Self.sanitizeText(explicitName ?? active.name, maxLength: 96)
            return (active.key, cleanName)
        }
        return (nil, Self.sanitizeText(explicitName ?? "", maxLength: 96))
    }

    @discardableResult
    public func update(
        forDeviceKey deviceKey: String? = nil,
        deviceName: String? = nil,
        _ mutator: (inout SignalPathTopologyConfig) -> Void
    ) -> SignalPathTopologyConfig {
        let target = resolveTargetDevice(explicitKey: deviceKey, explicitName: deviceName)

        lock.lock()
        var currentCfg: SignalPathTopologyConfig
        let existingName: String
        if let k = target.key {
            currentCfg = catalog.profilesByDevice[k]?.topology ?? SignalPathTopologyConfig()
            existingName = catalog.profilesByDevice[k]?.deviceName ?? ""
        } else {
            currentCfg = catalog.fallbackTopology
            existingName = ""
        }

        mutator(&currentCfg)
        let nextCfg = SignalPathTopologyConfig(
            nodes: currentCfg.nodes,
            dacNameOverride: currentCfg.dacNameOverride,
            dacConnectionLabel: currentCfg.dacConnectionLabel,
            ampRole: currentCfg.ampRole,
            ampNameOverride: currentCfg.ampNameOverride,
            ampConnectionLabel: currentCfg.ampConnectionLabel,
            updatedAt: Date().timeIntervalSince1970
        )

        if let k = target.key {
            if nextCfg.hasAnyContent {
                let resolvedName = target.name.isEmpty ? existingName : target.name
                if catalog.profilesByDevice[k] != nil || catalog.profilesByDevice.count < SignalPathTopologyCatalog.maxStoredDevices {
                    catalog.profilesByDevice[k] = SignalPathDeviceProfile(
                        deviceKey: k,
                        deviceName: resolvedName,
                        topology: nextCfg
                    )
                }
            } else {
                catalog.profilesByDevice.removeValue(forKey: k)
            }
        } else {
            catalog.fallbackTopology = nextCfg
        }
        let catSnapshot = catalog
        lock.unlock()

        persist(catSnapshot)
        return nextCfg
    }

    @discardableResult
    public func replace(
        _ newConfig: SignalPathTopologyConfig,
        forDeviceKey deviceKey: String? = nil,
        deviceName: String? = nil
    ) -> SignalPathTopologyConfig {
        let target = resolveTargetDevice(explicitKey: deviceKey, explicitName: deviceName)
        let sanitized = SignalPathTopologyConfig(
            nodes: newConfig.nodes,
            dacNameOverride: newConfig.dacNameOverride,
            dacConnectionLabel: newConfig.dacConnectionLabel,
            ampRole: newConfig.ampRole,
            ampNameOverride: newConfig.ampNameOverride,
            ampConnectionLabel: newConfig.ampConnectionLabel,
            updatedAt: newConfig.updatedAt > 0 ? newConfig.updatedAt : Date().timeIntervalSince1970
        )

        lock.lock()
        if let k = target.key {
            if sanitized.hasAnyContent {
                let existingName = catalog.profilesByDevice[k]?.deviceName ?? ""
                let resolvedName = target.name.isEmpty ? existingName : target.name
                if catalog.profilesByDevice[k] != nil || catalog.profilesByDevice.count < SignalPathTopologyCatalog.maxStoredDevices {
                    catalog.profilesByDevice[k] = SignalPathDeviceProfile(
                        deviceKey: k,
                        deviceName: resolvedName,
                        topology: sanitized
                    )
                }
            } else {
                catalog.profilesByDevice.removeValue(forKey: k)
            }
        } else {
            catalog.fallbackTopology = sanitized
        }
        let catSnapshot = catalog
        lock.unlock()

        persist(catSnapshot)
        return sanitized
    }

    @discardableResult
    public func applyDictionary(
        _ dict: [String: Any],
        forDeviceKey deviceKey: String? = nil,
        deviceName: String? = nil
    ) -> SignalPathTopologyConfig {
        let dictKey = (dict["device_uid"] as? String) ?? (dict["deviceUID"] as? String)
        let dictName = (dict["device_name"] as? String) ?? (dict["deviceName"] as? String)
        return update(forDeviceKey: deviceKey ?? dictKey, deviceName: deviceName ?? dictName) { cfg in
            if let rawNodes = dict["nodes"] as? [[String: Any]] {
                var parsed: [SignalPathCustomNode] = []
                var seenIds = Set<String>()
                for item in rawNodes.prefix(SignalPathTopologyConfig.maxCustomNodes) {
                    guard var node = SignalPathCustomNode.fromDictionary(item) else { continue }
                    if seenIds.contains(node.id) {
                        node.id = UUID().uuidString.lowercased()
                    }
                    seenIds.insert(node.id)
                    parsed.append(node)
                }
                cfg.nodes = parsed
            }
            if let dacOverride = (dict["dac_name_override"] as? String) ?? (dict["dacNameOverride"] as? String) {
                cfg.dacNameOverride = Self.sanitizeText(dacOverride, maxLength: 72)
            }
            if let dacConn = (dict["dac_connection_label"] as? String) ?? (dict["dacConnectionLabel"] as? String) {
                cfg.dacConnectionLabel = Self.sanitizeText(dacConn, maxLength: 48)
            }
            if let ampRoleRaw = ((dict["amp_role"] as? String) ?? (dict["ampRole"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               let parsedAmpRole = SignalPathControlledAmpRole(rawValue: ampRoleRaw) {
                cfg.ampRole = parsedAmpRole
            }
            if let ampOverride = (dict["amp_name_override"] as? String) ?? (dict["ampNameOverride"] as? String) {
                cfg.ampNameOverride = Self.sanitizeText(ampOverride, maxLength: 72)
            }
            if let ampConn = (dict["amp_connection_label"] as? String) ?? (dict["ampConnectionLabel"] as? String) {
                cfg.ampConnectionLabel = Self.sanitizeText(ampConn, maxLength: 48)
            }
        }
    }

    public func toDictionary(forDeviceKey deviceKey: String? = nil, deviceName: String? = nil) -> [String: Any] {
        let target = resolveTargetDevice(explicitKey: deviceKey, explicitName: deviceName)
        var dict = topology(forDeviceKey: target.key).toDictionary()
        dict["device_uid"] = target.key ?? ""
        dict["device_name"] = target.name
        return dict
    }

    public func summaryText(
        forDeviceKey deviceKey: String? = nil,
        isEn: Bool,
        activeDacName: String? = nil,
        hasExternalAmp: Bool = false,
        ampName: String? = nil
    ) -> String {
        let target = resolveTargetDevice(explicitKey: deviceKey, explicitName: activeDacName)
        let snap = topology(forDeviceKey: target.key)
        let enabledNodes = snap.nodes.filter { $0.isEnabled }
        if enabledNodes.isEmpty && snap.dacNameOverride.isEmpty && snap.dacConnectionLabel.isEmpty && !(hasExternalAmp && snap.hasAmpCustomization) {
            return isEn
                ? "Standard chain (no custom intermediate visual devices)"
                : "Стандартный тракт (без промежуточных визуальных устройств)"
        }
        var parts: [String] = ["Mac"]
        for n in enabledNodes where n.placement == .beforeDac {
            parts.append(n.name)
        }
        let dacLabel: String
        if !snap.dacNameOverride.isEmpty {
            dacLabel = snap.dacNameOverride
        } else if let dev = activeDacName?.trimmingCharacters(in: .whitespacesAndNewlines), !dev.isEmpty {
            dacLabel = dev
        } else if !target.name.isEmpty {
            dacLabel = target.name
        } else {
            dacLabel = isEn ? "DAC" : "ЦАП"
        }
        parts.append(dacLabel)
        for n in enabledNodes where n.placement == .afterDac {
            parts.append(n.name)
        }
        if hasExternalAmp {
            let trimmedAmp = ampName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let baseAmpName = !snap.ampNameOverride.isEmpty
                ? snap.ampNameOverride
                : (trimmedAmp.isEmpty ? snap.ampRole.localizedShortLabel(isEn: isEn) : trimmedAmp)
            if snap.ampRole != .integratedAmp && snap.ampNameOverride.isEmpty && !trimmedAmp.isEmpty {
                parts.append("\(baseAmpName) (\(snap.ampRole.localizedShortLabel(isEn: isEn)))")
            } else {
                parts.append(baseAmpName)
            }
        }
        for n in enabledNodes where n.placement == .afterAmp {
            parts.append(n.name)
        }
        return parts.joined(separator: " → ")
    }

    private func persist(_ snapshot: SignalPathTopologyCatalog) {
        if let encoded = try? JSONEncoder().encode(snapshot) {
            AppStorageProvider.shared.set(encoded, forKey: catalogStorageKey)
        }
    }

    internal static func sanitizeText(_ raw: String, maxLength: Int) -> String {
        var out = ""
        out.reserveCapacity(min(raw.count, maxLength))
        var count = 0
        for scalar in raw.unicodeScalars {
            if count >= maxLength { break }
            if scalar == "\r" || scalar == "\n" || scalar == "\t" {
                out.unicodeScalars.append(" ")
                count += 1
            } else if scalar.value < 0x20 || scalar.value == 0x7F {
                continue
            } else {
                out.unicodeScalars.append(scalar)
                count += 1
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
