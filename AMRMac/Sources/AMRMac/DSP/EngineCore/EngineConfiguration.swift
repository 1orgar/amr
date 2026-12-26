//
//  EngineConfiguration.swift
//  AMRMac
//
//  Architecture & Engineering Spec: Reference Hybrid Real-Time DSP Engine
//  (PCM -> DSD256 DoP / HQ NOS PCM) for Apple Silicon (M1 Firestorm + Metal Unified Memory).
//

import Foundation

/// Основной режим работы референсного DSP-тракта.
public enum DSPEngineMode: String, CaseIterable, Sendable, Codable {
    /// Классический Bit-Perfect PCM (прямой вывод Music.app с автопереключением частоты CoreAudio).
    case bitPerfectPassthrough = "passthrough"
    /// Ветка HQ SDM DoP (7-порядковый дельта-сигма модулятор с Trellis M=8..16 + ISI Balancing -> DoP64/128/256).
    case sdmDoP = "sdm_dop"
    /// Ветка HQ NOS PCM (для дискретных 24/32-битных R2R ЦАПов: FP64 пре-апсемплинг 352.8..768 кГц + TPDF/LNS15).
    case hqNOSPCM = "hq_nos_pcm"

    public static let hqSDMDoP: DSPEngineMode = .sdmDoP

    public var displayName: String {
        switch self {
        case .bitPerfectPassthrough: return "Bit-Perfect PCM"
        case .sdmDoP: return "HQ SDM DoP (1-Bit DSD)"
        case .hqNOSPCM: return "HQ NOS PCM (R2R)"
        }
    }
}

/// Политика маршрутизации тактовых сеток 44.1 кГц и 48 кГц (`ClockGridPolicy`).
public enum ClockGridPolicy: String, CaseIterable, Sendable, Codable {
    /// Автоматический выбор сетки DSD по типу транспорта:
    /// - локальный CoreAudio USB/S/PDIF DoP (`0x05/0xFA`): строго стандартная сетка SACD `44.1 кГц`
    ///   (`DoP 176.4 / 352.8 / 705.6 кГц` с 256-таповым полифазным `FP64` ASRC для треков `48/96/192 кГц`);
    /// - сетевой UPnP Native DSD (`.dff/.dsf`, без обёртки DoP): синхронный Dual-Grid `44.1k / 48k`
    ///   (`11.2896 / 12.288 МГц`, `22.5792 / 24.576 МГц`, `0` ASRC).
    case adaptiveDualGrid = "adaptiveDualGrid"
    /// Сетка 48 кГц всегда проходит FP64 полифазный ASRC в сетку SACD 44.1k-DSD (как по USB DoP, так и по UPnP Native DSD).
    case strictSACD44k1 = "strictSACD44k1"
    /// Принудительный синхронный Dual-Grid `44.1k / 48k` (`0` ASRC), включая нестандартные контейнеры USB DoP `192 / 384 / 768 кГц`.
    case forceDualGridDoP = "forceDualGridDoP"

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ClockGridPolicy.adaptiveDualGrid.rawValue
        switch raw {
        case ClockGridPolicy.strictSACD44k1.rawValue, "strict_sacd_44k1":
            self = .strictSACD44k1
        case ClockGridPolicy.forceDualGridDoP.rawValue, "force_dual_grid_dop":
            self = .forceDualGridDoP
        case ClockGridPolicy.adaptiveDualGrid.rawValue, "adaptive_dual_grid", "hybrid48kPCM", "hybrid_48k_pcm":
            self = .adaptiveDualGrid
        default:
            self = .adaptiveDualGrid
        }
    }

    public var displayName: String {
        switch self {
        case .adaptiveDualGrid: return "Auto (DoP: SACD 44.1k • Native: Dual-Grid)"
        case .strictSACD44k1: return "Strict SACD 44.1k Grid (FP64 ASRC)"
        case .forceDualGridDoP: return "Dual-Grid 44.1k & 48k (incl. 48k DoP)"
        }
    }
}

/// Выбор аппаратного бэкенда многоступенчатого пре-апсемплера (`OversamplerBackend`).
public enum OversamplerBackendKind: String, CaseIterable, Sendable, Codable {
    /// Accelerate / vDSP / Apple AMX FP64 (Polyphase Kaiser FIR + 2x Half-Band 63/31 + 5-pt Hermite).
    case accelerateAMX = "accelerateAMX"
    /// Metal GPU Compute Overlap-Save с парной арифметикой df64 (Unified Memory Zero-Copy).
    case metalOverlapSave = "metalOverlapSave"

    public static let accelerateAMX64k: OversamplerBackendKind = .accelerateAMX
    public static let metal256k: OversamplerBackendKind = .metalOverlapSave
    public static let metal1M: OversamplerBackendKind = .metalOverlapSave

    public var displayName: String {
        switch self {
        case .accelerateAMX: return "AMX FP64 (64k taps)"
        case .metalOverlapSave: return "Sinc-M 262k (FP64 Overlap-Save)"
        }
    }

    public var tapCount: Int {
        switch self {
        case .accelerateAMX: return 65_536
        case .metalOverlapSave: return 262_144
        }
    }
}

/// Фазовая характеристика пре-апсемплера.
public enum OversamplerPhaseMode: String, CaseIterable, Sendable, Codable {
    /// Линейно-фазовый фильтр с окном Кайзера (beta = 18, подавление зеркал > 180 дБ).
    case linearPhase = "linearPhase"
    /// Минимально-фазовый аподизирующий фильтр (0% предзвона во всём каскаде).
    case minimumPhase = "minimumPhase"

    public static let linearPhaseKaiser: OversamplerPhaseMode = .linearPhase
    public static let minimumPhaseApodizing: OversamplerPhaseMode = .minimumPhase

    public var displayName: String {
        switch self {
        case .linearPhase: return "Linear-Phase (Kaiser β=18)"
        case .minimumPhase: return "Minimum-Phase Apodizing (0% Pre-Ring)"
        }
    }
}

/// Уровень ширины дерева поиска Trellis / Viterbi (при окне решений L = 20 тактов DSD, горизонт 22 такта):
/// `m1` -> 4 траектории Radix-4; `m4` -> 8 траекторий (2 выживших); `m8` -> 16 траекторий (4 выживших); `m16` -> 32 траектории (8 выживших).
public enum TrellisOrder: Int, CaseIterable, Sendable, Codable {
    case m1  = 1
    case m4  = 4
    case m8  = 8
    case m16 = 16

    public static let trellis1: TrellisOrder = .m1
    public static let trellis4: TrellisOrder = .m4
    public static let trellis8: TrellisOrder = .m8
    public static let trellis16: TrellisOrder = .m16

    /// Число двухбитных траекторий Radix-4, оцениваемых на каждом шаге модулятора (`4`, `8`, `16` или `32`).
    public var radix4BranchCount: Int {
        switch self {
        case .m1:  return 4
        case .m4:  return 8
        case .m8:  return 16
        case .m16: return 32
        }
    }

    /// Штатная глубина окна обратного прослеживания Витерби `L` в тактах DSD (`0` для одношагового `M=1`, `20` для `M=4..16`).
    public var defaultTracebackDepth: Int {
        self == .m1 ? 0 : 20
    }

    public var displayName: String {
        switch self {
        case .m1:  return "M=1 (Classic 7EC • 4 ветви)"
        case .m4:  return "M=4 (Light • 8 ветвей, L=20)"
        case .m8:  return "M=8 (Reference • 16 ветвей, L=20)"
        case .m16: return "M=16 (Ultra • 32 ветви, L=20)"
        }
    }
}

/// Режим мультибитного психоакустического формирователя шума Gerzon–Craven для ветки `HQ NOS PCM` (20-bit / 24-bit R2R).
public enum NOSPCMDitherMode: String, CaseIterable, Sendable, Codable {
    /// Психоакустический шейпер шума 15-го порядка Gerzon–Craven LNS15 для референсных 24-битных R2R матриц (`-48.3 дБ` в 20 Гц – 20 кГц, `-54.5 дБ` в зоне 2–5 кГц).
    case lns15 = "lns15"
    /// Психоакустический шейпер 15-го порядка LNS15 со строгим квантованием в старшие 20 физических бит R2R матрицы (`<< 12`, младшие 12 бит = `0`, ~176.7 дБ ДД).
    case lns15R2R20 = "lns15_r2r20"
    /// Деликатный шейпер 9-го порядка NS9 для 20-битных ламповых / трансформаторных NOS R2R ЦАП (`-38.3 дБ`, ультранизкая полка ВЧ `+8.3 дБ`).
    case ns9R2R20 = "ns9_r2r20"
    /// Треугольный TPDF-дизеринг (24-bit) без спектрального окрашивания шумовой полки.
    case tpdf = "tpdf"

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? "lns15"
        self = NOSPCMDitherMode(rawValue: raw) ?? .lns15
    }

    /// Целевая физическая разрядность R2R-матрицы ЦАП (никогда не 32 бита, чтобы исключить недизерированное усечение младших бит по USB `S32_LE`).
    public var preferredLadderBits: Int {
        switch self {
        case .lns15, .tpdf:
            return 24
        case .lns15R2R20, .ns9R2R20:
            return 20
        }
    }

    /// Порядок полинома обратной связи по ошибке квантования (`15`, `9` или `0`).
    public var shaperOrder: Int {
        switch self {
        case .lns15, .lns15R2R20:
            return 15
        case .ns9R2R20:
            return 9
        case .tpdf:
            return 0
        }
    }

    public var shortBadgeName: String {
        switch self {
        case .lns15:      return "LNS15 24-bit"
        case .lns15R2R20: return "LNS15 20-bit R2R"
        case .ns9R2R20:   return "NS9 20-bit R2R"
        case .tpdf:       return "TPDF 24-bit"
        }
    }

    public var displayName: String {
        switch self {
        case .lns15:      return "LNS15 (24-bit Reference)"
        case .lns15R2R20: return "LNS15 (20-bit R2R Ladder)"
        case .ns9R2R20:   return "NS9 (20-bit Gentle R2R)"
        case .tpdf:       return "TPDF (24-bit Linear)"
        }
    }
}

/// Конфигурация гибридного DSP-движка.
public struct EngineConfiguration: Sendable, Codable, Equatable {
    public var mode: DSPEngineMode
    public var profile: SDM7Profile
    public var dsdRate: DSDRateMultiplier
    public var maxNOSPCMRateHz: Int
    public var clockPolicy: ClockGridPolicy
    public var oversamplerBackend: OversamplerBackendKind
    public var phaseMode: OversamplerPhaseMode
    public var trellisOrder: TrellisOrder
    public var isiRegularizerEnabled: Bool
    /// Прецизионный входной запас по уровню в дБ (-2.0 ... -6.0 dB, по умолчанию -3.5 dB).
    public var headroomDB: Double
    /// Автоматическая защита от межсэмпловых пиков (ISP > -0.5 dBFS).
    public var ispProtectionEnabled: Bool
    public var nosDitherMode: NOSPCMDitherMode
    /// Предыскажение ступенчатой выборки-хранения `sinc⁻¹` (`x / sin(x)`) для аналоговых NOS R2R ЦАП.
    public var zohCompensationEnabled: Bool
    /// Длительность чанка конвейера в мс (20 или 40 мс; по умолчанию 40 мс).
    public var chunkDurationMs: Int
    /// Эксклюзивный захват USB DDC в Hog Mode + отключение системного микшера.
    public var hogModeEnabled: Bool
    /// UID целевого аудиоустройства вывода CoreAudio (nil = текущее выбранное устройство).
    public var targetDeviceUID: String?

    private enum CodingKeys: String, CodingKey {
        case mode
        case profile
        case dsdRate
        case maxNOSPCMRateHz
        case clockPolicy
        case oversamplerBackend
        case phaseMode
        case trellisOrder
        case isiRegularizerEnabled
        case headroomDB
        case ispProtectionEnabled
        case nosDitherMode
        case zohCompensationEnabled
        case chunkDurationMs
        case hogModeEnabled
        case targetDeviceUID
    }

    public init(
        mode: DSPEngineMode = .bitPerfectPassthrough,
        profile: SDM7Profile = .balanced,
        dsdRate: DSDRateMultiplier = .dsd256,
        maxNOSPCMRateHz: Int = 768_000,
        clockPolicy: ClockGridPolicy = .strictSACD44k1,
        oversamplerBackend: OversamplerBackendKind = .accelerateAMX,
        phaseMode: OversamplerPhaseMode = .linearPhase,
        trellisOrder: TrellisOrder = .m8,
        isiRegularizerEnabled: Bool = true,
        headroomDB: Double = -3.5,
        ispProtectionEnabled: Bool = true,
        nosDitherMode: NOSPCMDitherMode = .lns15,
        zohCompensationEnabled: Bool = true,
        chunkDurationMs: Int = 40,
        hogModeEnabled: Bool = true,
        targetDeviceUID: String? = nil
    ) {
        self.mode = mode
        self.profile = profile
        self.dsdRate = dsdRate
        self.maxNOSPCMRateHz = max(176_400, min(768_000, maxNOSPCMRateHz))
        self.clockPolicy = clockPolicy
        self.oversamplerBackend = oversamplerBackend
        self.phaseMode = phaseMode
        self.trellisOrder = trellisOrder
        self.isiRegularizerEnabled = isiRegularizerEnabled
        self.headroomDB = max(-12.0, min(0.0, headroomDB))
        self.ispProtectionEnabled = ispProtectionEnabled
        self.nosDitherMode = nosDitherMode
        self.zohCompensationEnabled = zohCompensationEnabled
        self.chunkDurationMs = (chunkDurationMs <= 20) ? 20 : 40
        self.hogModeEnabled = hogModeEnabled
        self.targetDeviceUID = targetDeviceUID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let mode = (try? c.decodeIfPresent(DSPEngineMode.self, forKey: .mode)) ?? .bitPerfectPassthrough
        let profile = (try? c.decodeIfPresent(SDM7Profile.self, forKey: .profile)) ?? .balanced
        let dsdRate = (try? c.decodeIfPresent(DSDRateMultiplier.self, forKey: .dsdRate)) ?? .dsd256
        let maxNOS = (try? c.decodeIfPresent(Int.self, forKey: .maxNOSPCMRateHz)) ?? 768_000
        let clockPolicy = (try? c.decodeIfPresent(ClockGridPolicy.self, forKey: .clockPolicy)) ?? .strictSACD44k1
        let backend = (try? c.decodeIfPresent(OversamplerBackendKind.self, forKey: .oversamplerBackend)) ?? .accelerateAMX
        let phaseMode = (try? c.decodeIfPresent(OversamplerPhaseMode.self, forKey: .phaseMode)) ?? .linearPhase
        let trellisOrder = (try? c.decodeIfPresent(TrellisOrder.self, forKey: .trellisOrder)) ?? .m8
        let isi = (try? c.decodeIfPresent(Bool.self, forKey: .isiRegularizerEnabled)) ?? true
        let headroom = (try? c.decodeIfPresent(Double.self, forKey: .headroomDB)) ?? -3.5
        let isp = (try? c.decodeIfPresent(Bool.self, forKey: .ispProtectionEnabled)) ?? true
        let dither = (try? c.decodeIfPresent(NOSPCMDitherMode.self, forKey: .nosDitherMode)) ?? .lns15
        let zoh = (try? c.decodeIfPresent(Bool.self, forKey: .zohCompensationEnabled)) ?? true
        let chunkMs = (try? c.decodeIfPresent(Int.self, forKey: .chunkDurationMs)) ?? 40
        let hog = (try? c.decodeIfPresent(Bool.self, forKey: .hogModeEnabled)) ?? true
        let targetUID = try? c.decodeIfPresent(String.self, forKey: .targetDeviceUID)

        self.init(
            mode: mode,
            profile: profile,
            dsdRate: dsdRate,
            maxNOSPCMRateHz: maxNOS,
            clockPolicy: clockPolicy,
            oversamplerBackend: backend,
            phaseMode: phaseMode,
            trellisOrder: trellisOrder,
            isiRegularizerEnabled: isi,
            headroomDB: headroom,
            ispProtectionEnabled: isp,
            nosDitherMode: dither,
            zohCompensationEnabled: zoh,
            chunkDurationMs: chunkMs,
            hogModeEnabled: hog,
            targetDeviceUID: targetUID
        )
    }

    /// Линейный множитель аттенюации входа (для -3.5 dB равен 0.6683439175686146).
    @inlinable
    public var linearHeadroomGain: Double {
        pow(10.0, headroomDB / 20.0)
    }
}

/// Живая телеметрия DSP-движка для UI macOS и мобильных/десктопных клиентов PWA.
public struct EngineTelemetry: Sendable, Codable, Equatable {
    public var isRunning: Bool
    public var activeMode: DSPEngineMode
    public var inputSampleRateHz: Int
    public var outputSampleRateHz: Int
    public var dopCarrierRateHz: Int
    public var activeClockGrid: BaseClockGrid
    public var isHogModeActive: Bool
    public var isIntegerModeActive: Bool
    public var maxIntegratorState: Double
    public var ispClipCount: UInt64
    public var underrunCount: UInt64
    public var ringBufferFillPercent: Double
    public var processingLoadPercent: Double
    public var outputDeviceName: String
    public var activeTrellisOrder: Int
    public var activeTrellisBranches: Int
    public var configuredTrellisBranches: Int
    public var isTrellisGovernorActive: Bool
    public var activeNOSTargetBits: Int

    public init(
        isRunning: Bool = false,
        activeMode: DSPEngineMode = .bitPerfectPassthrough,
        inputSampleRateHz: Int = 44_100,
        outputSampleRateHz: Int = 44_100,
        dopCarrierRateHz: Int = 44_100,
        activeClockGrid: BaseClockGrid = .grid44k1,
        isHogModeActive: Bool = false,
        isIntegerModeActive: Bool = false,
        maxIntegratorState: Double = 0.0,
        ispClipCount: UInt64 = 0,
        underrunCount: UInt64 = 0,
        ringBufferFillPercent: Double = 0.0,
        processingLoadPercent: Double = 0.0,
        outputDeviceName: String = "",
        activeTrellisOrder: Int = 8,
        activeTrellisBranches: Int = 16,
        configuredTrellisBranches: Int = 16,
        isTrellisGovernorActive: Bool = false,
        activeNOSTargetBits: Int = 24
    ) {
        self.isRunning = isRunning
        self.activeMode = activeMode
        self.inputSampleRateHz = inputSampleRateHz
        self.outputSampleRateHz = outputSampleRateHz
        self.dopCarrierRateHz = dopCarrierRateHz
        self.activeClockGrid = activeClockGrid
        self.isHogModeActive = isHogModeActive
        self.isIntegerModeActive = isIntegerModeActive
        self.maxIntegratorState = maxIntegratorState
        self.ispClipCount = ispClipCount
        self.underrunCount = underrunCount
        self.ringBufferFillPercent = ringBufferFillPercent
        self.processingLoadPercent = processingLoadPercent
        self.outputDeviceName = outputDeviceName
        self.activeTrellisOrder = activeTrellisOrder
        self.activeTrellisBranches = activeTrellisBranches
        self.configuredTrellisBranches = configuredTrellisBranches
        self.isTrellisGovernorActive = isTrellisGovernorActive
        self.activeNOSTargetBits = activeNOSTargetBits
    }
}

extension SDM7Profile {
    public var displayName: String {
        switch self {
        case .transient: return "7EC-Transient"
        case .balanced: return "7EC-Balanced"
        case .superWide: return "7EC-Super"
        }
    }
}

public typealias SDMClockGrid = BaseClockGrid
