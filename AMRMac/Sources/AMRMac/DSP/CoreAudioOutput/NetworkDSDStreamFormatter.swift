//
//  NetworkDSDStreamFormatter.swift
//  AMRMac
//
//  Bit-exact Philips DSDIFF 1.5 (.dff), Sony DSF v1 (.dsf), and 24-bit HQ NOS PCM
//  live HTTP stream formatters for UPnP / DLNA Native DSD endpoints (MPD / upmpdcli / Linux ALSA).
//

import Foundation

/// Сетевой контейнер нативного однобитного потока DSD для UPnP / DLNA MediaRenderer (`AVTransport:1`).
public enum NetworkDSDContainer: String, CaseIterable, Sendable, Codable, Equatable {
    /// Philips DSDIFF 1.5 (`FRM8` / `DSD `): побайтовое чередование `[L0, R0, L1, R1, ...]` в порядке `MSB-first`
    /// (нулевая блочная задержка `4096` байт, прямое совпадение с внутренним форматом `MPD SampleFormat::DSD`).
    case dff = "dff"
    /// Sony DSF v1 (`DSD ` / `fmt ` / `data`): планарные блоки по `4096` байт Left (`LSB-first`) + `4096` байт Right (`LSB-first`).
    case dsf = "dsf"

    public var defaultMimeType: String {
        switch self {
        case .dff: return "audio/x-dff"
        case .dsf: return "audio/x-dsf"
        }
    }

    public var streamPath: String {
        switch self {
        case .dff: return "/stream/live.dff"
        case .dsf: return "/stream/live.dsf"
        }
    }
}

/// Формат чанков живого сетевого DSP-потока, генерируемого `AudioEngineController`.
public enum NetworkDSPChunkFormat: Sendable, Equatable {
    case dsdiff
    case dsf
    case pcm16LE
    case pcm24LE
    case pcm32LE
    case dsdU32BE
    case dsdU32LE
    case dopS32LE
}

/// Бит-точный генератор заголовков и упаковщик потоков `DSDIFF (.dff)`, `Sony DSF (.dsf)` и `24-bit HQ NOS PCM`
/// для беспотерьной передачи на Linux UPnP / DLNA рендереры (`MPD + upmpdcli`, Volumio, MoOde, ALSA Native DSD).
public enum NetworkDSDStreamFormatter {
    /// Байт нейтральной однобитной тишины SACD / DSD (`0b01101001 = 0x69`, 50% заполнение, 0.0 DC-смещения).
    public static let dsdSilenceByteMSB: UInt8 = 0x69
    /// Размер планарного блока одного канала по спецификации Sony DSF v1 (`4096` байт = `32 768` тактов DSD).
    public static let dsfChannelBlockBytes: Int = 4096
    /// Размер полного стереоблока Sony DSF v1 (`8192` байт).
    public static let dsfStereoBlockBytes: Int = 8192

    /// Таблица мгновенного разворота порядка бит в байте (`MSB-first <-> LSB-first`) за `O(1)` для Sony `.dsf`.
    @usableFromInline
    internal static let bitReverseTable: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 256)
        for idx in 0..<256 {
            var v = UInt8(idx)
            v = ((v & 0xF0) >> 4) | ((v & 0x0F) << 4)
            v = ((v & 0xCC) >> 2) | ((v & 0x33) << 2)
            v = ((v & 0xAA) >> 1) | ((v & 0x55) << 1)
            table[idx] = v
        }
        return table
    }()

    @inlinable
    public static func reverseBits(_ byte: UInt8) -> UInt8 {
        bitReverseTable[Int(byte)]
    }

    @inline(__always)
    private static func appendASCII(_ s: StaticString, to data: inout Data) {
        s.withUTF8Buffer { buf in
            data.append(buf)
        }
    }

    @inline(__always)
    private static func appendBE16(_ v: UInt16, to data: inout Data) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    @inline(__always)
    private static func appendBE32(_ v: UInt32, to data: inout Data) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    @inline(__always)
    private static func appendBE64(_ v: UInt64, to data: inout Data) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    @inline(__always)
    private static func appendLE32(_ v: UInt32, to data: inout Data) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    @inline(__always)
    private static func appendLE64(_ v: UInt64, to data: inout Data) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    /// Формирует строгий 130-байтный заголовок Philips DSDIFF 1.5 (`FRM8` -> `FVER 1.5` -> `PROP/SND ` -> `DSD `)
    /// без тегов в хвосте файла (0 операций `Seek`), совместимый с `MPD DsdiffDecoderPlugin`, `FFmpeg iff.c` и аппаратными UPnP-рендерерами на `DSD64 .. DSD512`.
    /// Длительность по умолчанию `43 200 с` (12 часов непрерывного потока) исключает переполнение `SongTime` (`uint32_t` мс).
    public static func makeDSDIFFHeader(
        dsdSampleRateHz: Int,
        channels: Int = 2,
        durationSeconds: Int = 43_200
    ) -> Data {
        let safeCh = max(1, min(2, channels))
        let safeRate = max(2_822_400, dsdSampleRateHz)
        let bytesPerChPerSec = UInt64(safeRate / 8)
        let rawDataBytes = UInt64(max(1, durationSeconds)) * UInt64(safeCh) * bytesPerChPerSec
        let alignUnit = UInt64(dsfStereoBlockBytes)
        let dsdDataBytes = ((rawDataBytes + alignUnit - 1) / alignUnit) * alignUnit

        // FVER chunk (mandatory first local chunk per DSDIFF 1.5 section 3.2): "FVER" (4) + size (8) + 0x01050000 (4) = 16 bytes
        let fverChunkTotalBytes: UInt64 = 16
        // PROP payload:
        //   "SND " (4)
        // + "FS  " (4 + 8 + 4 = 16)
        // + "CHNL" (4 + 8 + 2 + 4*safeCh = 14 + 4*safeCh; для stereo = 22)
        // + "CMPR" (4 + 8 + 19 + 1 pad = 32)
        let chnlPayloadSize = UInt64(2 + 4 * safeCh)
        let cmprPayloadSize: UInt64 = 19 // "DSD " (4) + count(1=14) + "not compressed" (14) = 19 (+ 1 zero pad byte)
        let cmprPaddedSize: UInt64 = 20
        let propPayloadSize: UInt64 = 4 + 16 + (12 + chnlPayloadSize) + (12 + cmprPaddedSize)
        // FRM8 payload: "DSD " (4) + FVER (16) + PROP (12 + propPayloadSize) + DSD (12 + dsdDataBytes)
        let frm8PayloadSize: UInt64 = 4 + fverChunkTotalBytes + (12 + propPayloadSize) + (12 + dsdDataBytes)

        var header = Data()
        header.reserveCapacity(130)

        // 1. Master FRM8 chunk (16 bytes)
        appendASCII("FRM8", to: &header)
        appendBE64(frm8PayloadSize, to: &header)
        appendASCII("DSD ", to: &header)

        // 1b. Mandatory FVER chunk (16 bytes, DSDIFF 1.5.0.0 = 0x01050000)
        appendASCII("FVER", to: &header)
        appendBE64(4, to: &header)
        appendBE32(0x0105_0000, to: &header)

        // 2. PROP -> SND  chunk (12 + 74 = 86 bytes for stereo)
        appendASCII("PROP", to: &header)
        appendBE64(propPayloadSize, to: &header)
        appendASCII("SND ", to: &header)

        // 2a. FS   subchunk (16 bytes)
        appendASCII("FS  ", to: &header)
        appendBE64(4, to: &header)
        appendBE32(UInt32(safeRate), to: &header)

        // 2b. CHNL subchunk (22 bytes for stereo)
        appendASCII("CHNL", to: &header)
        appendBE64(chnlPayloadSize, to: &header)
        appendBE16(UInt16(safeCh), to: &header)
        if safeCh == 1 {
            appendASCII("MONO", to: &header)
        } else {
            appendASCII("SLFT", to: &header)
            appendASCII("SRGT", to: &header)
        }

        // 2c. CMPR subchunk (12 + 19 + 1 pad = 32 bytes)
        appendASCII("CMPR", to: &header)
        appendBE64(cmprPayloadSize, to: &header)
        appendASCII("DSD ", to: &header)
        header.append(14) // Pascal string length of "not compressed"
        appendASCII("not compressed", to: &header)
        header.append(0)  // Even-byte alignment pad per DSDIFF 1.5 section 2.3

        // 3. DSD  sound data chunk header (12 bytes)
        appendASCII("DSD ", to: &header)
        appendBE64(dsdDataBytes, to: &header)

        return header
    }

    /// Формирует строгий 92-байтный заголовок Sony DSF v1 (`DSD ` 28B + `fmt ` 52B + `data` 12B)
    /// с `pmeta = 0` (без ID3 в конце потока -> 0 операций `Seek`), совместимый с `MPD DsfDecoderPlugin`.
    public static func makeDSFHeader(
        dsdSampleRateHz: Int,
        channels: Int = 2,
        durationSeconds: Int = 43_200
    ) -> Data {
        let safeCh = max(1, min(2, channels))
        let safeRate = max(2_822_400, dsdSampleRateHz)
        let bytesPerChPerSec = UInt64(safeRate / 8)
        let blockAlign = UInt64(safeCh * dsfChannelBlockBytes)
        let rawDataBytes = UInt64(max(1, durationSeconds)) * UInt64(safeCh) * bytesPerChPerSec
        let dsdDataBytes = ((rawDataBytes + blockAlign - 1) / blockAlign) * blockAlign
        let sampleCountPerChannelBits = (dsdDataBytes / UInt64(safeCh)) * 8
        let dataChunkSize: UInt64 = 12 + dsdDataBytes
        let totalFileSize: UInt64 = 28 + 52 + dataChunkSize

        var header = Data()
        header.reserveCapacity(92)

        // 1. "DSD " chunk (28 bytes)
        appendASCII("DSD ", to: &header)
        appendLE64(28, to: &header)
        appendLE64(totalFileSize, to: &header)
        appendLE64(0, to: &header) // pmeta = 0 (no ID3v2 trailer -> non-seekable HTTP stream safe)

        // 2. "fmt " chunk (52 bytes)
        appendASCII("fmt ", to: &header)
        appendLE64(52, to: &header)
        appendLE32(1, to: &header) // format version = 1
        appendLE32(0, to: &header) // format ID = 0 (DSD raw)
        appendLE32(UInt32(safeCh == 1 ? 1 : 2), to: &header) // channel type: 1=mono, 2=stereo
        appendLE32(UInt32(safeCh), to: &header) // channel num
        appendLE32(UInt32(safeRate), to: &header) // sampling frequency (Hz)
        appendLE32(1, to: &header) // bits per sample = 1 (LSB-first standard DSF)
        appendLE64(sampleCountPerChannelBits, to: &header) // sample count per channel (1-bit samples)
        appendLE32(UInt32(dsfChannelBlockBytes), to: &header) // block size per channel = 4096
        appendLE32(0, to: &header) // reserved = 0

        // 3. "data" chunk header (12 bytes)
        appendASCII("data", to: &header)
        appendLE64(dataChunkSize, to: &header)

        return header
    }

    /// Побайтово чередует планарные буферы `MSB-first` DSD левого и правого каналов в поток DSDIFF `[L0, R0, L1, R1, ...]`.
    @inlinable
    public static func interleaveStereoDSDIFFBytes(
        leftMSB: UnsafePointer<UInt8>,
        rightMSB: UnsafePointer<UInt8>,
        byteCountPerChannel: Int,
        into dst: UnsafeMutablePointer<UInt8>
    ) {
        guard byteCountPerChannel > 0 else { return }
        for i in 0..<byteCountPerChannel {
            let base = i &* 2
            dst[base] = leftMSB[i]
            dst[base &+ 1] = rightMSB[i]
        }
    }

    /// Формирует буфер нейтральной стереотишины DSDIFF (`0x69, 0x69, ...`) без DC-щелчка.
    public static func makeSilentStereoDSDIFFData(bytePairs: Int) -> Data {
        guard bytePairs > 0 else { return Data() }
        return Data(repeating: dsdSilenceByteMSB, count: bytePairs * 2)
    }

    /// Формирует один или несколько нейтральных `8192`-байтных стереоблоков Sony DSF (`LSB-first` от `0x69` = `0x96`).
    public static func makeSilentStereoDSFBlocks(blockCount: Int) -> Data {
        guard blockCount > 0 else { return Data() }
        let lsbSilence = reverseBits(dsdSilenceByteMSB)
        return Data(repeating: lsbSilence, count: blockCount * dsfStereoBlockBytes)
    }

    /// Упаковывает `S32_LE` слова `NOSPCMDitherQuantizer` (`24-bit << 8` или `20-bit R2R << 12`) в `24-bit` (`S24_LE`)
    /// байты WAV без повторного квантования, сохраняя шейпинг `LNS15 / NS9` и нулевые младшие 4 бита `20-bit R2R`.
    @inlinable
    public static func packS32LEToS24LE(
        words: UnsafePointer<Int32>,
        wordCount: Int,
        into dst: UnsafeMutablePointer<UInt8>
    ) {
        guard wordCount > 0 else { return }
        var outIdx = 0
        for i in 0..<wordCount {
            let u = UInt32(bitPattern: words[i])
            dst[outIdx] = UInt8(truncatingIfNeeded: u >> 8)
            dst[outIdx &+ 1] = UInt8(truncatingIfNeeded: u >> 16)
            dst[outIdx &+ 2] = UInt8(truncatingIfNeeded: u >> 24)
            outIdx &+= 3
        }
    }
}

/// Накопитель планарных блоков Sony DSF (`4096` байт Left `LSB-first` + `4096` байт Right `LSB-first`).
public struct DSFPlanarBlockAccumulator: Sendable {
    private var blockLeft = [UInt8](repeating: 0, count: NetworkDSDStreamFormatter.dsfChannelBlockBytes)
    private var blockRight = [UInt8](repeating: 0, count: NetworkDSDStreamFormatter.dsfChannelBlockBytes)
    public private(set) var fillCount: Int = 0

    public init() {}

    public mutating func reset() {
        fillCount = 0
    }

    /// Добавляет планарные `MSB-first` байты левого и правого каналов, разворачивая биты в `LSB-first`,
    /// и возвращает готовые `8192`-байтные стереоблоки Sony DSF (если накоплен хотя бы один полный блок `4096 + 4096`).
    public mutating func appendPlanarMSBBytes(
        leftMSB: UnsafePointer<UInt8>,
        rightMSB: UnsafePointer<UInt8>,
        byteCountPerChannel: Int
    ) -> Data {
        guard byteCountPerChannel > 0 else { return Data() }
        let totalAvail = fillCount + byteCountPerChannel
        let fullBlocks = totalAvail / NetworkDSDStreamFormatter.dsfChannelBlockBytes
        var out = Data()
        if fullBlocks > 0 {
            out.reserveCapacity(fullBlocks * NetworkDSDStreamFormatter.dsfStereoBlockBytes)
        }

        var srcOffset = 0
        var remaining = byteCountPerChannel
        while remaining > 0 {
            let space = NetworkDSDStreamFormatter.dsfChannelBlockBytes - fillCount
            let take = min(space, remaining)
            for k in 0..<take {
                blockLeft[fillCount + k] = NetworkDSDStreamFormatter.reverseBits(leftMSB[srcOffset + k])
                blockRight[fillCount + k] = NetworkDSDStreamFormatter.reverseBits(rightMSB[srcOffset + k])
            }
            fillCount += take
            srcOffset += take
            remaining -= take

            if fillCount == NetworkDSDStreamFormatter.dsfChannelBlockBytes {
                out.append(contentsOf: blockLeft)
                out.append(contentsOf: blockRight)
                fillCount = 0
            }
        }
        return out
    }
}
