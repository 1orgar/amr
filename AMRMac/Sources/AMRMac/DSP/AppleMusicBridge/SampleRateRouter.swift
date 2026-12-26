import Foundation

/// Результат маршрутизации тактовой сетки для текущей входной частоты дискретизации трека.
@frozen
public struct SampleRateRouteDecision: Sendable, Equatable {
    public let effectiveMode: DSPEngineMode
    public let inputSampleRateHz: Int
    public let baseGrid: BaseClockGrid
    public let dsdMultiplier: DSDRateMultiplier
    public let targetModulatorRateHz: Int
    public let dopCarrierRateHz: Int
    public let usesASRC: Bool
    public let usesDXDBypass: Bool

    public init(
        effectiveMode: DSPEngineMode,
        inputSampleRateHz: Int,
        baseGrid: BaseClockGrid,
        dsdMultiplier: DSDRateMultiplier,
        targetModulatorRateHz: Int,
        dopCarrierRateHz: Int,
        usesASRC: Bool,
        usesDXDBypass: Bool
    ) {
        self.effectiveMode = effectiveMode
        self.inputSampleRateHz = inputSampleRateHz
        self.baseGrid = baseGrid
        self.dsdMultiplier = dsdMultiplier
        self.targetModulatorRateHz = targetModulatorRateHz
        self.dopCarrierRateHz = dopCarrierRateHz
        self.usesASRC = usesASRC
        self.usesDXDBypass = usesDXDBypass
    }
}

/// Интеллектуальный маршрутизатор тактовых сеток `44.1 кГц` и `48 кГц` (Раздел 3.1.1 ТЗ).
///
/// Поддерживает 3 чистых DSD-политики тактования (выбор сетки DSD никогда не переводит движок в PCM):
/// 1. `.adaptiveDualGrid` (авто по транспорту):
///    - локальный CoreAudio DoP (`allowDSD512 == false`): строго стандартная сетка SACD `44.1 кГц`
///      (`DoP 176.4 / 352.8 / 705.6 кГц`, `256-tap FP64 ASRC` для `48/96/192 кГц`) по стандарту DoP v1.1;
///    - сетевой UPnP Native DSD (`.dff/.dsf`, `allowDSD512 == true`): синхронный Dual-Grid `44.1k / 48k`
///      (`11.2896 / 12.288 МГц`, `22.5792 / 24.576 МГц`, `0` ASRC).
/// 2. `.strictSACD44k1`: принудительная фиксация на сетке SACD `44.1 кГц` (`2.82 / 5.64 / 11.29 / 22.58 МГц`)
///    с полифазным `FP64` ASRC как для USB DoP, так и для UPnP Native DSD.
/// 3. `.forceDualGridDoP`: ручной синхронный Dual-Grid `44.1k / 48k` (`0` ASRC), включая отправку
///    нестандартных маркеров DoP в контейнерах `192 / 384 / 768 кГц` по USB.
public enum SampleRateRouter {
    public static func resolveRoute(
        inputSampleRateHz: Int,
        configuration: EngineConfiguration,
        supportedDeviceSampleRates: [Double] = [],
        allowDSD512: Bool = false,
        isNativeDSDTransport: Bool? = nil,
        maxNativeDSDMultiplier: DSDRateMultiplier? = nil
    ) -> SampleRateRouteDecision {
        let inRate = max(44_100, inputSampleRateHz)
        let isInput48kFamily = (inRate % 48_000 == 0) && (inRate % 44_100 != 0)
        let isDXDSource = (inRate >= 352_800)
        let nativeDSD = isNativeDSDTransport ?? allowDSD512
        var effectiveMaxDSD: DSDRateMultiplier = (!allowDSD512 && configuration.dsdRate == .dsd512)
            ? .dsd256
            : configuration.dsdRate
        if let maxMult = maxNativeDSDMultiplier, effectiveMaxDSD.rawValue > maxMult.rawValue {
            effectiveMaxDSD = maxMult
        }

        // 1. Bit-Perfect Passthrough
        if configuration.mode == .bitPerfectPassthrough {
            let grid: BaseClockGrid = isInput48kFamily ? .grid48k : .grid44k1
            return SampleRateRouteDecision(
                effectiveMode: .bitPerfectPassthrough,
                inputSampleRateHz: inRate,
                baseGrid: grid,
                dsdMultiplier: effectiveMaxDSD,
                targetModulatorRateHz: inRate,
                dopCarrierRateHz: inRate,
                usesASRC: false,
                usesDXDBypass: false
            )
        }

        // 2. HQ NOS PCM (синхронные кратности 2^k строго внутри тактовой сетки входного трека:
        //    176.4 / 352.8 / 705.6 кГц для семейства 44.1 кГц и 192 / 384 / 768 кГц для семейства 48 кГц — 0 ASRC!)
        if configuration.mode == .hqNOSPCM {
            let grid: BaseClockGrid = isInput48kFamily ? .grid48k : .grid44k1
            let gridMax = (grid == .grid48k) ? 768_000 : 705_600
            let fallbackDXD = (grid == .grid48k) ? 384_000 : 352_800
            let gridMatchedMax = resolveGridMatchedNOSMaxRateHz(
                configuredMaxHz: configuration.maxNOSPCMRateHz,
                grid: grid
            )
            let preferredMax = min(gridMax, max(inRate, gridMatchedMax))
            let outRate = pickHighestSupportedPCM(
                preferred: preferredMax,
                fallback: min(preferredMax, fallbackDXD),
                inputRate: inRate,
                supportedRates: supportedDeviceSampleRates
            )
            return SampleRateRouteDecision(
                effectiveMode: .hqNOSPCM,
                inputSampleRateHz: inRate,
                baseGrid: grid,
                dsdMultiplier: configuration.dsdRate,
                targetModulatorRateHz: outRate,
                dopCarrierRateHz: outRate,
                usesASRC: false,
                usesDXDBypass: isDXDSource
            )
        }

        // 3. Режим DSD (DoP64 / DoP128 / DoP256 по CoreAudio или Native DSD64..DSD512 по UPnP)
        let targetGrid: BaseClockGrid
        let usesASRC: Bool

        switch configuration.clockPolicy {
        case .strictSACD44k1:
            targetGrid = .grid44k1
            usesASRC = isInput48kFamily

        case .adaptiveDualGrid:
            if isInput48kFamily && nativeDSD {
                // Сетевой Native DSD (SDM-Link DSD_U32_BE / UPnP .dff/.dsf, без контейнера DoP): синхронный Dual-Grid 48k (0 ASRC).
                targetGrid = .grid48k
                usesASRC = false
            } else {
                // Локальный CoreAudio USB/S/PDIF DoP (0x05/0xFA): строго несущие семейства SACD 44.1 кГц (176.4/352.8/705.6 кГц)
                // по стандарту DoP v1.1 (совместимость со всеми XMOS DDC / I²S R2R и 1-битными ЦАП).
                targetGrid = .grid44k1
                usesASRC = isInput48kFamily
            }

        case .forceDualGridDoP:
            if isInput48kFamily {
                if nativeDSD {
                    targetGrid = .grid48k
                    usesASRC = false
                } else {
                    // Ручной принудительный Dual-Grid (вкл. нестандартные несущие USB DoP 192/384/768 кГц без ASRC).
                    let supports48kDoP = hasAnySupportedDoPRate(
                        upTo: effectiveMaxDSD,
                        grid: .grid48k,
                        supportedRates: supportedDeviceSampleRates,
                        allowDSD512: allowDSD512
                    )
                    if supports48kDoP {
                        targetGrid = .grid48k
                        usesASRC = false
                    } else {
                        targetGrid = .grid44k1
                        usesASRC = true
                    }
                }
            } else {
                targetGrid = .grid44k1
                usesASRC = false
            }
        }

        // Подбираем максимальную поддерживаемую ЦАП кратность DSD (для Native DSD потолок уже задан effectiveMaxDSD, для DoP — по несущей PCM)
        let negotiated: DSDRateMultiplier = nativeDSD
            ? effectiveMaxDSD
            : negotiateDSDMultiplier(
                preferred: effectiveMaxDSD,
                grid: targetGrid,
                supportedRates: supportedDeviceSampleRates,
                allowDSD512: allowDSD512
            )
        let dsdClockHz = targetGrid.rawValue * negotiated.rawValue
        let dopCarrierHz = dsdClockHz / 16

        // Правило малого OSR (Раздел 2.2.2 ТЗ):
        // если отношение целевой частоты DSD к входной частоте F_DSD / F_in < 32
        // (например, DXD 352.8/384 кГц при потолке DSD128 или 705.6/768 кГц при DSD256),
        // дельта-сигма модулятор автоматически переводится в прямой HQ NOS / Bit-Perfect PCM Bypass.
        if dsdClockHz / inRate < 32 {
            let pcmGrid: BaseClockGrid = isInput48kFamily ? .grid48k : .grid44k1
            let preferredMax = (pcmGrid == .grid48k) ? 768_000 : 705_600
            let fallbackDXD = (pcmGrid == .grid48k) ? 384_000 : 352_800
            let outRate = pickHighestSupportedPCM(
                preferred: max(inRate, fallbackDXD),
                fallback: min(inRate, preferredMax),
                inputRate: inRate,
                supportedRates: supportedDeviceSampleRates
            )
            return SampleRateRouteDecision(
                effectiveMode: .hqNOSPCM,
                inputSampleRateHz: inRate,
                baseGrid: pcmGrid,
                dsdMultiplier: negotiated,
                targetModulatorRateHz: outRate,
                dopCarrierRateHz: outRate,
                usesASRC: false,
                usesDXDBypass: true
            )
        }

        // При входе DXD (352.8 / 384 кГц) и F_DSD / F_in >= 32 (например, DSD256 / DSD512)
        // пропускается первый каскад полифазного FIR-фильтра (Stage 1 DXD Bypass).
        let dxdBypass = isDXDSource && !usesASRC

        return SampleRateRouteDecision(
            effectiveMode: .sdmDoP,
            inputSampleRateHz: inRate,
            baseGrid: targetGrid,
            dsdMultiplier: negotiated,
            targetModulatorRateHz: dsdClockHz,
            dopCarrierRateHz: dopCarrierHz,
            usesASRC: usesASRC,
            usesDXDBypass: dxdBypass
        )
    }

    private static func hasAnySupportedDoPRate(
        upTo preferred: DSDRateMultiplier,
        grid: BaseClockGrid,
        supportedRates: [Double],
        allowDSD512: Bool = false
    ) -> Bool {
        guard !supportedRates.isEmpty else { return true }
        let ladder: [DSDRateMultiplier] = allowDSD512
            ? [.dsd512, .dsd256, .dsd128, .dsd64]
            : [.dsd256, .dsd128, .dsd64]
        let candidates = ladder.filter {
            $0.rawValue <= preferred.rawValue
        }
        for mult in candidates {
            let dopRate = Double((grid.rawValue * mult.rawValue) / 16)
            if supportedRates.contains(where: { abs($0 - dopRate) < 1.0 }) {
                return true
            }
        }
        return false
    }

    private static func negotiateDSDMultiplier(
        preferred: DSDRateMultiplier,
        grid: BaseClockGrid,
        supportedRates: [Double],
        allowDSD512: Bool = false
    ) -> DSDRateMultiplier {
        let clampedPreferred: DSDRateMultiplier = (!allowDSD512 && preferred == .dsd512) ? .dsd256 : preferred
        guard !supportedRates.isEmpty else { return clampedPreferred }
        let ladder: [DSDRateMultiplier] = allowDSD512
            ? [.dsd512, .dsd256, .dsd128, .dsd64]
            : [.dsd256, .dsd128, .dsd64]
        let candidates = ladder.filter {
            $0.rawValue <= clampedPreferred.rawValue
        }
        for mult in candidates {
            let dopRate = Double((grid.rawValue * mult.rawValue) / 16)
            if supportedRates.contains(where: { abs($0 - dopRate) < 1.0 }) {
                return mult
            }
        }
        return .dsd64
    }

    /// Отображает выбранный пользователем потолок `Частота NOS` (`192_000`, `384_000`, `768_000` или точные `176_400`, `352_800`, `705_600`)
    /// строго на синхронную тактовую сетку входного трека (`44.1k` -> `176.4 / 352.8 / 705.6 кГц`, `48k` -> `192 / 384 / 768 кГц`),
    /// исключая дробные кросс-сеточные переходы (`88.2 кГц -> 192 / 384 кГц`) в режиме `HQ NOS PCM` (`0` ASRC).
    public static func resolveGridMatchedNOSMaxRateHz(
        configuredMaxHz: Int,
        grid: BaseClockGrid
    ) -> Int {
        if configuredMaxHz >= 705_600 {
            return (grid == .grid48k) ? 768_000 : 705_600
        } else if configuredMaxHz >= 352_800 {
            return (grid == .grid48k) ? 384_000 : 352_800
        } else {
            return (grid == .grid48k) ? 192_000 : 176_400
        }
    }

    private static func pickHighestSupportedPCM(
        preferred: Int,
        fallback: Int,
        inputRate: Int,
        supportedRates: [Double]
    ) -> Int {
        guard !supportedRates.isEmpty else { return preferred }
        let is48kGrid = (inputRate % 48_000 == 0) && (inputRate % 44_100 != 0)
        let gridLadder = is48kGrid
            ? [768_000, 384_000, 192_000, 96_000, 48_000]
            : [705_600, 352_800, 176_400, 88_200, 44_100]

        var candidates: [Int] = []
        for raw in [preferred, fallback, fallback / 2, inputRate] + gridLadder where raw > 0 {
            let matchesGrid = is48kGrid ? (raw % 48_000 == 0) : (raw % 44_100 == 0)
            if matchesGrid && raw <= max(preferred, inputRate) && !candidates.contains(raw) {
                candidates.append(raw)
            }
        }
        for raw in gridLadder where !candidates.contains(raw) {
            candidates.append(raw)
        }

        // Сначала ищем максимальную поддерживаемую частоту >= inputRate (без даунсэмплинга), если она <= preferred
        for cand in candidates where cand >= inputRate && cand <= max(preferred, inputRate) {
            if supportedRates.contains(where: { abs($0 - Double(cand)) < 1.0 }) {
                return cand
            }
        }
        // Если вход (например, DXD 352.8 кГц) превышает потолок ЦАП (176.4/192 кГц), выбираем максимальную частоту своей сетки
        for cand in candidates {
            if supportedRates.contains(where: { abs($0 - Double(cand)) < 1.0 }) {
                return cand
            }
        }
        if let maxSupported = supportedRates.max(), maxSupported >= 44_100.0 {
            return Int(maxSupported.rounded())
        }
        return inputRate
    }
}
