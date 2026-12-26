//
//  SDMLinkProtocol.swift
//  AMRMac
//
//  Binary protocol specification, IEEE 802.3 CRC32, endpoint capability discovery parser
//  (SSDP X-SDM-LINK, UPnP <X_SDMLINK>, ConnectionManager Sink, Bonjour _sdmlink._tcp),
//  and lossless PCM / 1-bit Native DSD (DSD_U32_BE / DSD_U32_LE) frame packers for SDM-Link v1.
//

import Darwin
import Foundation

// MARK: - Protocol Constants & Flags (SDM-Link v1 / sdm-ctl v0.8.1+)

public enum SDMLinkConstants {
    public static let protocolVersion: UInt8 = 1
    public static let defaultTCPPort: UInt16 = 49_153
    public static let defaultUDPPort: UInt16 = 49_153
    public static let defaultUPnPDescriptionPort: UInt16 = 49_152

    public static let defaultMTU: Int = 1_360
    public static let udpHeaderBytes: Int = 16
    public static let tcpPacketHeaderBytes: Int = 12
    public static let verifyPacketBytes: Int = 16
    public static let ackPacketBytes: Int = 12
    public static let sessionHeaderFixedBytes: Int = 32
    public static let maxStreamNameBytes: Int = 256
    public static let maxReceiveStreamNameBytes: Int = 512
    public static let maxTCPPacketPayloadBytes: UInt32 = 1_048_576

    public static let defaultUDPPayloadBytes: Int = 1_344 // 14 * 96: exact multiple of 4, 6, 8, 12, 16, 24, 32, 48
    public static let maxUDPPayloadBytes: Int = 1_440
    public static let maxUDPDatagramBytes: Int = 1_456
    public static let defaultClockHoldMs: UInt16 = 5_000

    /// Lock-Free SPSC AudioRing size: `6240 * 1344 = 8,386,560 B` (~`8.00 MiB`, `~1.486 s` of `DSD512` shock-absorber cushion).
    public static let audioRingPacketSlots: Int = 6_240
    public static let audioRingCapacityBytes: Int = 6_240 * 1_344
    /// Selective `AckNACK` retransmit history ring capacity (`1024` datagrams = `~243.8 ms` @ `DSD512`, `~1.41 MiB`).
    public static let historyRingSlots: Int = 1_024
    /// macOS UDP socket send buffer (`2 MiB`) so micro-batched datagrams and NACK retransmits never drop in XNU.
    public static let udpSocketSendBufferBytes: Int32 = 2 * 1024 * 1024

    /// Target minimum Mach RT pacer wakeup quantum (`850 µs` -> `1` pkt @ `<=192k/DSD128`, `2` @ `DSD256`, `4` @ `DSD512`, `8` @ `DSD1024`).
    public static let pacerTargetWakeupNs: Double = 850_000.0
    /// Final sub-millisecond `sched_yield()` precision tail (`120 µs`) after `mach_wait_until`.
    public static let pacerSpinMarginNs: UInt64 = 120_000
    /// Anti-burst deadline lag clamp (`15 ms`): resets `nextAbsTicks = now` after OS stalls instead of firing a 1 Gbps catch-up burst.
    public static let pacerMaxLagNs: UInt64 = 15_000_000
    /// Target `AudioRing` prefill cushion (`120 ms` within `80–150 ms` spec window) before cold handshake / after mid-stream drain.
    public static let liveInitialPrefillMs: Int = 120

    /// RFC 8085 Section 3.1.10 MANDATORY UDP circuit breaker timeout (`3.0 s` without TCP `20 Hz SACK` beacons).
    public static let udpCircuitBreakerTimeoutNs: UInt64 = 3_000_000_000
    /// Differentiated Services Code Point Expedited Forwarding (`DSCP EF = 46`, `IP_TOS / IPV6_TCLASS = 46 << 2 = 0xB8`, RFC 3246).
    public static let dscpExpeditedForwardingTOS: Int32 = 0xB8

    public static let ssdpSearchTarget = "urn:sdm-lab:service:SDMLink:1"
    public static let ssdpSearchTargetOrgAlias = "urn:sdm-lab-org:service:SDMLink:1"
    public static let bonjourServiceType = "_sdmlink._tcp."
    public static let xmlNamespace = "urn:sdm-lab:sdmlink-1-0"

    public static let sessionMagic: (UInt8, UInt8, UInt8, UInt8) = (0x53, 0x44, 0x4D, 0x4C) // "SDML"
    public static let udpMagic: (UInt8, UInt8) = (0x53, 0x55) // "SU"
    public static let ackMagic: (UInt8, UInt8, UInt8, UInt8) = (0x53, 0x41, 0x43, 0x4B) // "SACK"
}

/// Битовая маска `SessionHeader.Flags` (смещение `5`).
public struct SDMLinkSessionFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// Поток содержит 1-битный Native DSD (`1`), иначе PCM (`0`).
    public static let dsd       = SDMLinkSessionFlags(rawValue: 0x01)
    /// Поток содержит DoP `0x05/0xFA` внутри `S32_LE`.
    public static let dop       = SDMLinkSessionFlags(rawValue: 0x02)
    /// В каждом пакете заполняется контрольная сумма IEEE 802.3 CRC32.
    public static let crc32     = SDMLinkSessionFlags(rawValue: 0x04)
    /// Запрос изохронного UDP-режима (`1360 B` датаграммы + `20 Гц SACK` + `NACK` ARQ).
    public static let udpIso    = SDMLinkSessionFlags(rawValue: 0x08)
    /// Удержание PLL ЦАПа истинной тишиной (`0x69` DSD / `0x00` PCM) при паузах и смене треков на время `ClockHoldMs`.
    public static let clockHold = SDMLinkSessionFlags(rawValue: 0x10)
    /// Сквозное математическое доказательство побитовой точности (`StreamCRC32`) до ALSA DMA через `"SDMV"` (`0x20`).
    public static let streamCRC = SDMLinkSessionFlags(rawValue: 0x20)
}

/// Коды аудиоформатов `SessionHeader.Format` (смещение `6..7`).
public enum SDMLinkWireFormat: UInt16, CaseIterable, Sendable, Codable {
    case s16LE    = 0 // ALSA S16_LE (2 B/ch, 4 B stereo, 336 frames / 1344 B)
    case s24_3LE  = 1 // ALSA S24_3LE (3 B/ch, 6 B stereo, 224 frames / 1344 B)
    case s32LE    = 2 // ALSA S32_LE (4 B/ch, 8 B stereo, 168 frames / 1344 B)
    case dsdU32BE = 3 // ALSA DSD_U32_BE (4 B = 32 DSD bits/ch, 8 B stereo, 168 frames / 1344 B)
    case dsdU32LE = 4 // ALSA DSD_U32_LE (4 B = 32 DSD bits/ch, 8 B stereo, 168 frames / 1344 B)

    public var tokenName: String {
        switch self {
        case .s16LE:    return "s16_le"
        case .s24_3LE:  return "s24_3le"
        case .s32LE:    return "s32_le"
        case .dsdU32BE: return "dsd_u32_be"
        case .dsdU32LE: return "dsd_u32_le"
        }
    }

    public var bytesPerChannelSample: Int {
        switch self {
        case .s16LE: return 2
        case .s24_3LE: return 3
        case .s32LE, .dsdU32BE, .dsdU32LE: return 4
        }
    }

    public func bytesPerFrame(channels: Int = 2) -> Int {
        bytesPerChannelSample * max(1, channels)
    }

    public var isNativeDSD: Bool {
        self == .dsdU32BE || self == .dsdU32LE
    }

    public static func parseToken(_ raw: String) -> SDMLinkWireFormat? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "s16_le", "s16le": return .s16LE
        case "s24_3le", "s24_le", "s24le": return .s24_3LE
        case "s32_le", "s32le": return .s32LE
        case "dsd_u32_be", "dsdu32be": return .dsdU32BE
        case "dsd_u32_le", "dsdu32le": return .dsdU32LE
        default: return nil
        }
    }
}

/// Битовая маска `UDPPacketHeader.Flags` (смещение `10..11`).
public struct SDMLinkUDPFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let retransmit = SDMLinkUDPFlags(rawValue: 0x0001)
    public static let eos        = SDMLinkUDPFlags(rawValue: 0x0002)
}

/// Коды In-Band управляющих команд в поле `PacketHeader.CRC32` при `PayloadLen == 0`.
public enum SDMLinkControlCommand: UInt32, Sendable {
    case eos       = 0x0000_0000 // "\0\0\0\0" — штатное закрытие сессии
    case reconfig  = 0x5344_4D52 // "SDMR" — In-Band Reconfig / Gapless Next Track
    case clockHold = 0x5344_4D48 // "SDMH" — Clock-Hold удержание PLL ЦАПа тишиной
    case verify    = 0x5344_4D56 // "SDMV" — сквозная сверка StreamCRC32 с ALSA DMA эндпоинта (+ 4 байта BE StreamCRC32)
}

/// Битовая маска `AckPacket.StatusFlags` (смещение `10..11`).
public struct SDMLinkAckStatus: OptionSet, Sendable, Equatable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let ok        = SDMLinkAckStatus(rawValue: 0x0001)
    public static let xrun      = SDMLinkAckStatus(rawValue: 0x0002)
    public static let rejected  = SDMLinkAckStatus(rawValue: 0x0004)
    public static let udpIso    = SDMLinkAckStatus(rawValue: 0x0008)
    public static let nack      = SDMLinkAckStatus(rawValue: 0x0010)
    public static let gapless   = SDMLinkAckStatus(rawValue: 0x0020)
    public static let streamCRC = SDMLinkAckStatus(rawValue: 0x0040)
    public static let verified  = SDMLinkAckStatus(rawValue: 0x0080)
}

// MARK: - Binary Packet Structures (Network Byte Order / Big-Endian)

/// Заголовок открытия или In-Band перенастройки (`"SDMR"`) сессии (`32 + NameLen` байт).
public struct SDMLinkSessionHeader: Sendable, Equatable {
    public var version: UInt8
    public var flags: SDMLinkSessionFlags
    public var format: SDMLinkWireFormat
    public var channels: UInt16
    /// Частота фреймов ALSA в Гц (для Native DSD = `DSD_BitRate / 32`, напр. `705600` для `DSD512`).
    public var sampleRate: UInt32
    /// Фреймов на пакет (`168` для `1344 B` стерео 32-bit UDP; `~10 мс` для TCP).
    public var periodFrames: UInt32
    /// Время удержания PLL ЦАПа тишиной в мс при `FlagClockHold` (`5000` мс по умолчанию).
    public var clockHoldMs: UInt16
    public var streamName: String

    public init(
        version: UInt8 = SDMLinkConstants.protocolVersion,
        flags: SDMLinkSessionFlags,
        format: SDMLinkWireFormat,
        channels: UInt16 = 2,
        sampleRate: UInt32,
        periodFrames: UInt32,
        clockHoldMs: UInt16 = SDMLinkConstants.defaultClockHoldMs,
        streamName: String
    ) {
        self.version = version
        self.flags = flags
        self.format = format
        self.channels = channels
        self.sampleRate = sampleRate
        self.periodFrames = periodFrames
        self.clockHoldMs = clockHoldMs
        self.streamName = streamName
    }

    /// Кодирует `SessionHeader` ровно в `32 + NameLen` байт Big-Endian без разрыва UTF-8 символов.
    public func encode() -> Data {
        let nameBytes = Self.truncateUTF8Bytes(streamName, maxBytes: SDMLinkConstants.maxStreamNameBytes)
        var out = Data(count: SDMLinkConstants.sessionHeaderFixedBytes + nameBytes.count)
        out.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            ptr[0] = SDMLinkConstants.sessionMagic.0 // 'S'
            ptr[1] = SDMLinkConstants.sessionMagic.1 // 'D'
            ptr[2] = SDMLinkConstants.sessionMagic.2 // 'M'
            ptr[3] = SDMLinkConstants.sessionMagic.3 // 'L'
            ptr[4] = version
            ptr[5] = flags.rawValue
            Self.writeBE16(format.rawValue, to: ptr, offset: 6)
            Self.writeBE16(channels, to: ptr, offset: 8)
            Self.writeBE32(sampleRate, to: ptr, offset: 10)
            Self.writeBE32(periodFrames, to: ptr, offset: 14)
            Self.writeBE16(clockHoldMs, to: ptr, offset: 18)
            // offsets 20..29: 10 zero reserved bytes (already zero-initialized by Data(count:))
            Self.writeBE16(UInt16(nameBytes.count), to: ptr, offset: 30)
            if !nameBytes.isEmpty {
                nameBytes.withUnsafeBufferPointer { nb in
                    if let src = nb.baseAddress {
                        memcpy(ptr.advanced(by: 32), src, nameBytes.count)
                    }
                }
            }
        }
        return out
    }

    public static func decode(from data: Data) -> SDMLinkSessionHeader? {
        guard data.count >= SDMLinkConstants.sessionHeaderFixedBytes else { return nil }
        return data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            guard ptr[0] == SDMLinkConstants.sessionMagic.0,
                  ptr[1] == SDMLinkConstants.sessionMagic.1,
                  ptr[2] == SDMLinkConstants.sessionMagic.2,
                  ptr[3] == SDMLinkConstants.sessionMagic.3 else {
                return nil
            }
            let ver = ptr[4]
            guard ver == SDMLinkConstants.protocolVersion else { return nil }
            let flg = SDMLinkSessionFlags(rawValue: ptr[5])
            guard let fmt = SDMLinkWireFormat(rawValue: readBE16(ptr, offset: 6)) else { return nil }
            let ch = readBE16(ptr, offset: 8)
            let rate = readBE32(ptr, offset: 10)
            guard (1...8).contains(ch), rate > 0 else { return nil }
            let period = readBE32(ptr, offset: 14)
            let holdMs = readBE16(ptr, offset: 18)
            let nameLen = Int(readBE16(ptr, offset: 30))
            guard nameLen <= SDMLinkConstants.maxReceiveStreamNameBytes,
                  data.count >= SDMLinkConstants.sessionHeaderFixedBytes + nameLen else {
                return nil
            }
            let name: String
            if nameLen > 0 {
                let slice = UnsafeBufferPointer(start: ptr.advanced(by: 32), count: nameLen)
                name = String(decoding: slice, as: UTF8.self)
            } else {
                name = ""
            }
            return SDMLinkSessionHeader(
                version: ver,
                flags: flg,
                format: fmt,
                channels: ch,
                sampleRate: rate,
                periodFrames: period,
                clockHoldMs: holdMs,
                streamName: name
            )
        }
    }

    internal static func truncateUTF8Bytes(_ text: String, maxBytes: Int) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(min(maxBytes, text.utf8.count))
        for scalar in text.unicodeScalars {
            let encoded = Array(String(scalar).utf8)
            if result.count + encoded.count > maxBytes {
                break
            }
            result.append(contentsOf: encoded)
        }
        return result
    }

    @inline(__always)
    internal static func writeBE16(_ val: UInt16, to dst: UnsafeMutablePointer<UInt8>, offset: Int) {
        dst[offset]     = UInt8(truncatingIfNeeded: val >> 8)
        dst[offset + 1] = UInt8(truncatingIfNeeded: val)
    }

    @inline(__always)
    internal static func writeBE32(_ val: UInt32, to dst: UnsafeMutablePointer<UInt8>, offset: Int) {
        dst[offset]     = UInt8(truncatingIfNeeded: val >> 24)
        dst[offset + 1] = UInt8(truncatingIfNeeded: val >> 16)
        dst[offset + 2] = UInt8(truncatingIfNeeded: val >> 8)
        dst[offset + 3] = UInt8(truncatingIfNeeded: val)
    }

    @inline(__always)
    internal static func readBE16(_ src: UnsafePointer<UInt8>, offset: Int) -> UInt16 {
        (UInt16(src[offset]) << 8) | UInt16(src[offset + 1])
    }

    @inline(__always)
    internal static func readBE32(_ src: UnsafePointer<UInt8>, offset: Int) -> UInt32 {
        (UInt32(src[offset]) << 24)
            | (UInt32(src[offset + 1]) << 16)
            | (UInt32(src[offset + 2]) << 8)
            | UInt32(src[offset + 3])
    }
}

/// Заголовок UDP-датаграммы Mode A (`16` байт `"SU"`).
public struct SDMLinkUDPPacketHeader: Sendable, Equatable {
    public var sessionID: UInt16
    public var seq: UInt32
    public var payloadLen: UInt16
    public var flags: SDMLinkUDPFlags
    public var crc32: UInt32

    public init(
        sessionID: UInt16,
        seq: UInt32,
        payloadLen: UInt16,
        flags: SDMLinkUDPFlags = [],
        crc32: UInt32 = 0
    ) {
        self.sessionID = sessionID
        self.seq = seq
        self.payloadLen = payloadLen
        self.flags = flags
        self.crc32 = crc32
    }

    @inline(__always)
    public func write(into dst: UnsafeMutablePointer<UInt8>) {
        dst[0] = SDMLinkConstants.udpMagic.0 // 'S'
        dst[1] = SDMLinkConstants.udpMagic.1 // 'U'
        SDMLinkSessionHeader.writeBE16(sessionID, to: dst, offset: 2)
        SDMLinkSessionHeader.writeBE32(seq, to: dst, offset: 4)
        SDMLinkSessionHeader.writeBE16(payloadLen, to: dst, offset: 8)
        SDMLinkSessionHeader.writeBE16(flags.rawValue, to: dst, offset: 10)
        SDMLinkSessionHeader.writeBE32(crc32, to: dst, offset: 12)
    }

    public static func decode(from bytes: UnsafePointer<UInt8>, count: Int) -> SDMLinkUDPPacketHeader? {
        guard count >= SDMLinkConstants.udpHeaderBytes,
              bytes[0] == SDMLinkConstants.udpMagic.0,
              bytes[1] == SDMLinkConstants.udpMagic.1 else {
            return nil
        }
        let pLen = SDMLinkSessionHeader.readBE16(bytes, offset: 8)
        guard Int(pLen) <= SDMLinkConstants.maxUDPPayloadBytes else {
            return nil
        }
        return SDMLinkUDPPacketHeader(
            sessionID: SDMLinkSessionHeader.readBE16(bytes, offset: 2),
            seq: SDMLinkSessionHeader.readBE32(bytes, offset: 4),
            payloadLen: pLen,
            flags: SDMLinkUDPFlags(rawValue: SDMLinkSessionHeader.readBE16(bytes, offset: 10)),
            crc32: SDMLinkSessionHeader.readBE32(bytes, offset: 12)
        )
    }
}

/// Заголовок TCP-блока Mode B и In-Band управляющих команд (`12` байт).
public struct SDMLinkPacketHeader: Sendable, Equatable {
    public var seq: UInt32
    public var payloadLen: UInt32
    public var crc32OrCommand: UInt32

    public init(seq: UInt32, payloadLen: UInt32, crc32OrCommand: UInt32) {
        self.seq = seq
        self.payloadLen = payloadLen
        self.crc32OrCommand = crc32OrCommand
    }

    public static func control(seq: UInt32, command: SDMLinkControlCommand) -> SDMLinkPacketHeader {
        SDMLinkPacketHeader(seq: seq, payloadLen: 0, crc32OrCommand: command.rawValue)
    }

    /// Формирует атомарный `16`-байтный пакет `"SDMV"` (`12 B` `CtrlMagicVerify` + `4 B` Big-Endian `StreamCRC32`, Spec §11.5).
    public static func encodeVerify(seq: UInt32, streamCRC32: UInt32) -> Data {
        var data = Data(count: SDMLinkConstants.verifyPacketBytes)
        data.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            SDMLinkSessionHeader.writeBE32(seq, to: ptr, offset: 0)
            SDMLinkSessionHeader.writeBE32(0, to: ptr, offset: 4)
            SDMLinkSessionHeader.writeBE32(SDMLinkControlCommand.verify.rawValue, to: ptr, offset: 8)
            SDMLinkSessionHeader.writeBE32(streamCRC32, to: ptr, offset: 12)
        }
        return data
    }

    public static func decodeVerify(from bytes: UnsafePointer<UInt8>, count: Int) -> (seq: UInt32, streamCRC32: UInt32)? {
        guard count >= SDMLinkConstants.verifyPacketBytes,
              let hdr = decode(from: bytes, count: count),
              hdr.payloadLen == 0,
              hdr.crc32OrCommand == SDMLinkControlCommand.verify.rawValue else {
            return nil
        }
        let expectedCRC = SDMLinkSessionHeader.readBE32(bytes, offset: 12)
        return (hdr.seq, expectedCRC)
    }

    @inline(__always)
    public func write(into dst: UnsafeMutablePointer<UInt8>) {
        SDMLinkSessionHeader.writeBE32(seq, to: dst, offset: 0)
        SDMLinkSessionHeader.writeBE32(payloadLen, to: dst, offset: 4)
        SDMLinkSessionHeader.writeBE32(crc32OrCommand, to: dst, offset: 8)
    }

    public func encode() -> Data {
        var data = Data(count: SDMLinkConstants.tcpPacketHeaderBytes)
        data.withUnsafeMutableBytes { raw in
            if let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                write(into: ptr)
            }
        }
        return data
    }

    public static func decode(from bytes: UnsafePointer<UInt8>, count: Int) -> SDMLinkPacketHeader? {
        guard count >= SDMLinkConstants.tcpPacketHeaderBytes else { return nil }
        let pLen = SDMLinkSessionHeader.readBE32(bytes, offset: 4)
        guard pLen <= SDMLinkConstants.maxTCPPacketPayloadBytes else { return nil }
        return SDMLinkPacketHeader(
            seq: SDMLinkSessionHeader.readBE32(bytes, offset: 0),
            payloadLen: pLen,
            crc32OrCommand: SDMLinkSessionHeader.readBE32(bytes, offset: 8)
        )
    }
}

/// Ответный пакет управления / маяка буфера / NACK (`12` байт `"SACK"`).
public struct SDMLinkAckPacket: Sendable, Equatable {
    public var ackSeq: UInt32
    public var bufferFillPermille: UInt16
    public var statusFlags: SDMLinkAckStatus

    public init(ackSeq: UInt32, bufferFillPermille: UInt16, statusFlags: SDMLinkAckStatus) {
        self.ackSeq = ackSeq
        self.bufferFillPermille = bufferFillPermille
        self.statusFlags = statusFlags
    }

    /// 16-битный `SessionID` на рукопожатии Mode A (`AckSeq >> 16`).
    public var handshakeSessionID: UInt16 {
        UInt16(truncatingIfNeeded: ackSeq >> 16)
    }

    /// UDP-порт приёмника на рукопожатии Mode A (`AckSeq & 0xFFFF`).
    public var handshakeUDPPort: UInt16 {
        UInt16(truncatingIfNeeded: ackSeq & 0xFFFF)
    }

    public func encode() -> Data {
        var out = Data(count: SDMLinkConstants.ackPacketBytes)
        out.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            ptr[0] = SDMLinkConstants.ackMagic.0 // 'S'
            ptr[1] = SDMLinkConstants.ackMagic.1 // 'A'
            ptr[2] = SDMLinkConstants.ackMagic.2 // 'C'
            ptr[3] = SDMLinkConstants.ackMagic.3 // 'K'
            SDMLinkSessionHeader.writeBE32(ackSeq, to: ptr, offset: 4)
            SDMLinkSessionHeader.writeBE16(bufferFillPermille, to: ptr, offset: 8)
            SDMLinkSessionHeader.writeBE16(statusFlags.rawValue, to: ptr, offset: 10)
        }
        return out
    }

    public static func decode(from bytes: UnsafePointer<UInt8>, count: Int) -> SDMLinkAckPacket? {
        guard count >= SDMLinkConstants.ackPacketBytes,
              bytes[0] == SDMLinkConstants.ackMagic.0,
              bytes[1] == SDMLinkConstants.ackMagic.1,
              bytes[2] == SDMLinkConstants.ackMagic.2,
              bytes[3] == SDMLinkConstants.ackMagic.3 else {
            return nil
        }
        return SDMLinkAckPacket(
            ackSeq: SDMLinkSessionHeader.readBE32(bytes, offset: 4),
            bufferFillPermille: SDMLinkSessionHeader.readBE16(bytes, offset: 8),
            statusFlags: SDMLinkAckStatus(rawValue: SDMLinkSessionHeader.readBE16(bytes, offset: 10))
        )
    }
}

// MARK: - Pure-Swift Table-Driven IEEE 802.3 CRC32 (Bit-Exact to zlib.crc32)

public enum SDMLinkCRC32 {
    @usableFromInline
    internal static let table: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            t[i] = c
        }
        return t
    }()

    @inlinable
    public static func compute(_ bytes: UnsafePointer<UInt8>, count: Int) -> UInt32 {
        update(0, bytes, count: count)
    }

    /// Инкрементальное обновление IEEE 802.3 CRC32 (побитово эквивалентно `crc32.Update(prev, crc32.IEEETable, slice)` в Go `sdm-ctl`).
    @inlinable
    public static func update(_ previousCRC: UInt32, _ bytes: UnsafePointer<UInt8>, count: Int) -> UInt32 {
        guard count > 0 else { return previousCRC }
        var crc: UInt32 = previousCRC ^ 0xFFFF_FFFF
        for i in 0..<count {
            let idx = Int((crc ^ UInt32(bytes[i])) & 0xFF)
            crc = table[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    public static func compute(_ data: Data) -> UInt32 {
        update(0, data)
    }

    public static func update(_ previousCRC: UInt32, _ data: Data) -> UInt32 {
        guard !data.isEmpty else { return previousCRC }
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return previousCRC }
            return update(previousCRC, base, count: raw.count)
        }
    }
}

// MARK: - Micro-Batching, Sub-Nanosecond Mach Clock & Smooth PI-PLL Pacer (sdm-ctl v0.8.1+)

/// Вычисляет размер микро-пачки UDP-датаграмм за один `~0.88..1.9 мс` тик Mach RT пейсера на macOS XNU:
/// `1` пакет для `44.1–192k / DSD64–128`, `2` для `352.8–384k / DSD256`, `4` для `705.6–768k / DSD512`, `8` для `DSD1024`.
public enum SDMLinkMicroBatcher {
    @inlinable
    public static func chooseBatchPackets(sampleRate: UInt32, framesPerPacket: UInt32) -> Int {
        guard sampleRate > 0 && framesPerPacket > 0 else { return 1 }
        let singleNs = (Double(framesPerPacket) * 1.0e9) / Double(sampleRate)
        guard singleNs > 0 else { return 1 }
        let batch = Int(ceil(SDMLinkConstants.pacerTargetWakeupNs / singleNs))
        return min(8, max(1, batch))
    }
}

/// Суб-наносекундный генератор расписания отправки (`0.000 ppm` ошибки округления как в наносекундах,
/// так и в тиках `24 MHz` `mach_absolute_time()` Apple Silicon) с анти-залповым предохранителем `maxLag = 15 ms`.
public struct SDMLinkSubNsClock: Sendable, Equatable {
    public private(set) var fracCarryNs: Double = 0.0
    public private(set) var fracCarryAbsTicks: Double = 0.0
    public private(set) var nextAbsTicks: UInt64 = 0

    public let numer: UInt64
    public let denom: UInt64
    public let maxLagAbsTicks: UInt64
    public let spinMarginAbsTicks: UInt64

    public init() {
        var tb = mach_timebase_info_data_t(numer: 0, denom: 0)
        mach_timebase_info(&tb)
        let n = UInt64(max(1, tb.numer))
        let d = UInt64(max(1, tb.denom))
        self.numer = n
        self.denom = d
        self.maxLagAbsTicks = (SDMLinkConstants.pacerMaxLagNs &* d) / n
        self.spinMarginAbsTicks = (SDMLinkConstants.pacerSpinMarginNs &* d) / n
    }

    @inlinable
    public func nsToAbs(_ ns: UInt64) -> UInt64 {
        (ns &* denom) / numer
    }

    @inlinable
    public func absToNs(_ absTicks: UInt64) -> UInt64 {
        (absTicks &* numer) / denom
    }

    public mutating func reset() {
        fracCarryNs = 0.0
        fracCarryAbsTicks = 0.0
        nextAbsTicks = 0
    }

    /// Вычисляет наносекундный шаг для `framesSent` фреймов с переносом дробного остатка `fracCarryNs` (`0.000 ppm` дрейфа).
    public mutating func stepNanoseconds(framesSent: UInt32, sampleRate: UInt32, adjPPM: Double) -> UInt64 {
        guard framesSent > 0 && sampleRate > 0 else { return 0 }
        let exactNs = (Double(framesSent) * 1.0e9) / Double(sampleRate)
        let scaledNs = max(1_000.0, exactNs * (1.0 - adjPPM * 1.0e-6) + fracCarryNs)
        let stepNs = Int64(scaledNs.rounded())
        fracCarryNs = scaledNs - Double(stepNs)
        return UInt64(max(1_000, stepNs))
    }

    /// Продвигает аппаратный дедлайн `mach_absolute_time()` для `framesSent` фреймов с точным дробным переносом
    /// аппаратных тиков (`fracCarryAbsTicks`) и сбросом при отставании `> 15 ms` (`maxLag`, защита от залповых пачек).
    public mutating func advance(framesSent: UInt32, sampleRate: UInt32, adjPPM: Double, nowAbsTicks: UInt64 = mach_absolute_time()) -> UInt64 {
        _ = stepNanoseconds(framesSent: framesSent, sampleRate: sampleRate, adjPPM: adjPPM)
        guard framesSent > 0 && sampleRate > 0 else { return nowAbsTicks }

        let exactAbs = (Double(framesSent) * 1.0e9 * Double(denom)) / (Double(sampleRate) * Double(numer))
        let minStepAbs = max(1.0, (1_000.0 * Double(denom)) / Double(numer))
        let scaledAbs = max(minStepAbs, exactAbs * (1.0 - adjPPM * 1.0e-6) + fracCarryAbsTicks)
        let stepAbsInt = Int64(scaledAbs.rounded())
        fracCarryAbsTicks = scaledAbs - Double(stepAbsInt)
        let stepAbs = UInt64(max(1, stepAbsInt))

        if nextAbsTicks == 0 {
            nextAbsTicks = nowAbsTicks &+ stepAbs
        } else {
            nextAbsTicks &+= stepAbs
            if nowAbsTicks > nextAbsTicks && (nowAbsTicks &- nextAbsTicks) > maxLagAbsTicks {
                nextAbsTicks = nowAbsTicks
            }
        }
        return nextAbsTicks
    }
}

/// Гладкий пропорционально-интегральный фазовый регулятор темпа пакетов (`PI-PLL`) с целевым заполнением
/// буфера ALSA `600‰` (`60%`), верхним предохранителем стравливания `>= 880‰` (`-3.5%`) и суб-наносекундным переносом (`0.000 ppm`).
public struct SDMLinkPIPacer: Sendable, Equatable {
    public static let targetFillPermille: Double = 600.0
    public static let gainKpPPMPerPermille: Double = 10.0
    public static let gainKiPPMPerPermilleSec: Double = 2.2
    public static let maxIntegralPPM: Double = 1_800.0
    public static let maxSteadyAdjPPM: Double = 15_000.0
    public static let xrunRecoveryBoostPPM: Double = 55_000.0
    public static let coldFillMaxBoostPPM: Double = 55_000.0
    public static let highFillReliefThresholdPermille: Double = 880.0
    public static let highFillReliefAdjPPM: Double = -35_000.0

    public var targetPermille: Double = Self.targetFillPermille
    public private(set) var integralPPM: Double = 0.0
    public private(set) var currentAdjPPM: Double = 0.0
    public private(set) var fracCarryNs: Double = 0.0
    private var lastBeaconMonoNs: UInt64 = 0
    public private(set) var hasBeacon: Bool = false

    public init(targetPermille: Double = Self.targetFillPermille) {
        self.targetPermille = targetPermille
    }

    public mutating func reset() {
        integralPPM = 0.0
        currentAdjPPM = 0.0
        fracCarryNs = 0.0
        lastBeaconMonoNs = 0
        hasBeacon = false
    }

    /// Безопасный приёмник кадров `SACK`: автоматически отбрасывает `AckNACK` (`0x0010`) и `AckVerified` (`0x0080`),
    /// в которых поле `BufferFillPermille` несёт служебное число пропущенных пакетов / флаг `BIT-EXACT`.
    @discardableResult
    public mutating func onSackBeacon(
        fillPermille: UInt16,
        statusFlags: SDMLinkAckStatus,
        nowMonoNs: UInt64
    ) -> Double {
        if !statusFlags.isDisjoint(with: [.nack, .verified]) {
            return currentAdjPPM
        }
        return observeBeacon(
            fillPermille: fillPermille,
            xrun: statusFlags.contains(.xrun),
            nowMonoNs: nowMonoNs
        )
    }

    /// Обрабатывает `20 Гц SACK` маяк заполнения буфера ALSA (`0..1000‰`) и обновляет коррекцию шага в `ppm`.
    @discardableResult
    public mutating func observeBeacon(fillPermille: UInt16, xrun: Bool, nowMonoNs: UInt64) -> Double {
        if xrun {
            currentAdjPPM = Self.xrunRecoveryBoostPPM // +5.5% плавный разгон после XRUN
            lastBeaconMonoNs = nowMonoNs
            hasBeacon = true
            return currentAdjPPM
        }
        if fillPermille == 0 && !hasBeacon {
            return 0.0
        }

        var dt = 0.050 // номинальный период SACK 50 мс (20 Гц)
        if hasBeacon && lastBeaconMonoNs > 0 && nowMonoNs > lastBeaconMonoNs {
            let actualDt = Double(nowMonoNs - lastBeaconMonoNs) * 1.0e-9
            if actualDt > 0.005 && actualDt < 0.5 {
                dt = actualDt
            }
        }
        lastBeaconMonoNs = nowMonoNs
        hasBeacon = true

        let fill = min(1_000.0, Double(fillPermille))

        // Холодный старт (< 220‰): мягко наполняем подушку до рабочей зоны (+1.5% .. +5.5%)
        if fill > 0.0 && fill < 220.0 {
            let deficitFrac = (220.0 - fill) / 220.0
            currentAdjPPM = 15_000.0 + deficitFrac * (Self.coldFillMaxBoostPPM - 15_000.0)
            return currentAdjPPM
        }
        // Верхний предохранитель (>= 880‰): плавно стравливаем лишний буфер к 600‰ (-3.5% темпа) без жёстких пауз и упора в 100%
        if fill >= Self.highFillReliefThresholdPermille {
            currentAdjPPM = Self.highFillReliefAdjPPM
            return currentAdjPPM
        }

        let errPermille = targetPermille - fill
        integralPPM += errPermille * Self.gainKiPPMPerPermilleSec * dt
        if integralPPM > Self.maxIntegralPPM {
            integralPPM = Self.maxIntegralPPM
        } else if integralPPM < -Self.maxIntegralPPM {
            integralPPM = -Self.maxIntegralPPM
        }

        var adj = errPermille * Self.gainKpPPMPerPermille + integralPPM
        if adj > Self.maxSteadyAdjPPM {
            adj = Self.maxSteadyAdjPPM
        } else if adj < -Self.maxSteadyAdjPPM {
            adj = -Self.maxSteadyAdjPPM
        }
        currentAdjPPM = adj
        return currentAdjPPM
    }

    /// Вычисляет точный наносекундный интервал до следующего пакета с накоплением суб-наносекундного остатка (`0.000 ppm` дрейфа).
    public mutating func nextStepNs(nominalNsPerPacket: Double) -> UInt64 {
        guard nominalNsPerPacket > 0 else { return 0 }
        let scaled = max(1_000.0, nominalNsPerPacket * (1.0 - currentAdjPPM * 1.0e-6))
        let total = scaled + fracCarryNs
        let whole = floor(total + 0.5)
        fracCarryNs = total - whole
        return UInt64(max(1_000.0, whole))
    }

    public var adjustmentPPM: Double {
        currentAdjPPM
    }
}

// MARK: - Discovered SDM-Link Endpoint Capabilities & Parsers

public struct SDMLinkEndpointInfo: Sendable, Equatable {
    public var version: Int
    public var host: String
    public var tcpPort: UInt16
    public var udpPort: UInt16
    public var supportsUDPIso: Bool
    public var supportsTCP: Bool
    public var mtu: Int
    public var maxDSDRate: Int
    public var maxPCMRateHz: Int
    public var supportsInBandReconfig: Bool
    public var supportsClockHold: Bool
    public var supportsTxTime: Bool
    public var advertisesStreamCRCFeature: Bool
    public var supportedWireFormats: Set<SDMLinkWireFormat>

    public init(
        version: Int = 1,
        host: String,
        tcpPort: UInt16 = SDMLinkConstants.defaultTCPPort,
        udpPort: UInt16 = SDMLinkConstants.defaultUDPPort,
        supportsUDPIso: Bool = true,
        supportsTCP: Bool = true,
        mtu: Int = SDMLinkConstants.defaultMTU,
        maxDSDRate: Int = 512,
        maxPCMRateHz: Int = 768_000,
        supportsInBandReconfig: Bool = true,
        supportsClockHold: Bool = true,
        supportsTxTime: Bool = false,
        advertisesStreamCRCFeature: Bool = false,
        supportedWireFormats: Set<SDMLinkWireFormat>? = nil
    ) {
        self.version = max(1, version)
        self.host = host
        self.tcpPort = tcpPort > 0 ? tcpPort : SDMLinkConstants.defaultTCPPort
        self.udpPort = udpPort > 0 ? udpPort : self.tcpPort
        self.supportsUDPIso = supportsUDPIso
        self.supportsTCP = supportsTCP || !supportsUDPIso
        self.mtu = max(576, min(SDMLinkConstants.maxUDPDatagramBytes, mtu))
        self.maxDSDRate = max(0, maxDSDRate)
        self.maxPCMRateHz = max(44_100, min(1_536_000, maxPCMRateHz))
        self.supportsInBandReconfig = supportsInBandReconfig
        self.supportsClockHold = supportsClockHold
        self.supportsTxTime = supportsTxTime
        self.advertisesStreamCRCFeature = advertisesStreamCRCFeature
        if let explicit = supportedWireFormats, !explicit.isEmpty {
            self.supportedWireFormats = explicit
        } else {
            var defaults: Set<SDMLinkWireFormat> = [.s16LE, .s24_3LE, .s32LE]
            if maxDSDRate >= 64 {
                defaults.insert(.dsdU32BE)
                defaults.insert(.dsdU32LE)
            }
            self.supportedWireFormats = defaults
        }
    }

    /// Размер аудио-пейлоада одной UDP-датаграммы (`1344 B` при стандартном `MTU = 1360`),
    /// кратный `48` байтам (делится без остатка на `4`, `6`, `8`, `12`, `16`, `24`, `48` байт).
    public var udpPayloadBytes: Int {
        if mtu >= SDMLinkConstants.defaultMTU {
            return SDMLinkConstants.defaultUDPPayloadBytes
        }
        let rawAvail = min(SDMLinkConstants.maxUDPPayloadBytes, max(96, mtu - SDMLinkConstants.udpHeaderBytes))
        return max(96, (rawAvail / 48) * 48)
    }

    /// Максимальная кратность DSD, поддерживаемая AMR (`0` или `64..512`), включая fallback на DoP при `dsd=0` и `pcm>=176400`.
    public var effectiveAMRMaxDSDRate: Int {
        let hasNativeFmt = supportedWireFormats.contains(.dsdU32BE) || supportedWireFormats.contains(.dsdU32LE)
        if maxDSDRate >= 64 && hasNativeFmt {
            if maxDSDRate >= 512 { return 512 }
            if maxDSDRate >= 256 { return 256 }
            if maxDSDRate >= 128 { return 128 }
            return 64
        }
        if supportedWireFormats.contains(.s32LE) {
            if maxPCMRateHz >= 705_600 { return 256 }
            if maxPCMRateHz >= 352_800 { return 128 }
            if maxPCMRateHz >= 176_400 { return 64 }
        }
        return 0
    }

    public var supportsNative1BitDSD: Bool {
        maxDSDRate >= 64 && (supportedWireFormats.contains(.dsdU32BE) || supportedWireFormats.contains(.dsdU32LE))
    }

    public var preferredNativeDSDWireFormat: SDMLinkWireFormat? {
        guard maxDSDRate >= 64 else { return nil }
        if supportedWireFormats.contains(.dsdU32BE) { return .dsdU32BE }
        if supportedWireFormats.contains(.dsdU32LE) { return .dsdU32LE }
        return nil
    }

    public func negotiatePCMWireFormat(sourceBitDepth: Int, isHQNOS: Bool) -> SDMLinkWireFormat {
        if isHQNOS {
            if supportedWireFormats.contains(.s32LE) { return .s32LE }
            if supportedWireFormats.contains(.s24_3LE) { return .s24_3LE }
            return .s16LE
        }
        if sourceBitDepth <= 16 {
            if supportedWireFormats.contains(.s16LE) { return .s16LE }
            if supportedWireFormats.contains(.s32LE) { return .s32LE }
            if supportedWireFormats.contains(.s24_3LE) { return .s24_3LE }
            return .s16LE
        } else {
            if supportedWireFormats.contains(.s24_3LE) { return .s24_3LE }
            if supportedWireFormats.contains(.s32LE) { return .s32LE }
            return .s16LE
        }
    }

    public var supportedPCMSampleRates: [Double] {
        let ladder: [Int] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000, 705_600, 768_000]
        let filtered = ladder.filter { $0 <= maxPCMRateHz }.map { Double($0) }
        return filtered.isEmpty ? [44_100.0, 48_000.0] : filtered
    }

    /// Сигнатура `sdm-ctl`, запущенного до горячего подключения USB-ЦАП (`dsd=0;pcm=192000`, но с нативными wire-форматами `dsd_u32_be`/`dsd_u32_le`).
    public var isBootNoDACFallbackSignature: Bool {
        maxDSDRate == 0
            && maxPCMRateHz == 192_000
            && (supportedWireFormats.contains(.dsdU32BE) || supportedWireFormats.contains(.dsdU32LE))
    }

    /// Возвращает копию `SDMLinkEndpointInfo` с обновлёнными живыми возможностями подключённого USB-ЦАП (из `/api/v1/status` или mDNS).
    public func updatingHardwareCapabilities(
        maxPCMRateHz newMaxPCM: Int,
        maxDSDRate newMaxDSD: Int,
        nativeDSDFormats: [String] = []
    ) -> SDMLinkEndpointInfo {
        var nextFormats = supportedWireFormats
        let upper = Set(nativeDSDFormats.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() })
        if upper.contains("DSD_U32_BE") {
            nextFormats.insert(.dsdU32BE)
        }
        if upper.contains("DSD_U32_LE") {
            nextFormats.insert(.dsdU32LE)
        }
        if newMaxDSD >= 64 && !nextFormats.contains(.dsdU32BE) && !nextFormats.contains(.dsdU32LE) {
            nextFormats.insert(.dsdU32BE)
            nextFormats.insert(.dsdU32LE)
        }
        return SDMLinkEndpointInfo(
            version: version,
            host: host,
            tcpPort: tcpPort,
            udpPort: udpPort,
            supportsUDPIso: supportsUDPIso,
            supportsTCP: supportsTCP,
            mtu: mtu,
            maxDSDRate: max(0, newMaxDSD),
            maxPCMRateHz: max(44_100, min(1_536_000, newMaxPCM)),
            supportsInBandReconfig: supportsInBandReconfig,
            supportsClockHold: supportsClockHold,
            supportsTxTime: supportsTxTime,
            advertisesStreamCRCFeature: advertisesStreamCRCFeature,
            supportedWireFormats: nextFormats
        )
    }

    /// Парсит строку `X-SDM-LINK` (`v1;port=49153;udp_port=49153;transport=udp-iso,tcp;mtu=1360;dsd=512;pcm=768000;features=reconfig,clock-hold,txtime;formats=...`).
    /// Согласно §1.2.А.2 спецификации, приоритетно берёт IP из `locationURL.host` (для корректной работы за меж-VLAN SSDP-релеями),
    /// а при его отсутствии — из `fallbackHost` (`senderIP`).
    public static func parse(
        headerValue: String,
        locationURL: URL? = nil,
        fallbackHost: String? = nil
    ) -> SDMLinkEndpointInfo? {
        let trimmed = headerValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let resolvedHost: String? = {
            if let locHost = locationURL?.host,
               let ip = DLNADiscoveryManager.normalizeLiteralIP(locHost),
               DLNADiscoveryManager.isAllowedLANHostIP(ip) {
                return ip
            }
            if let fb = fallbackHost,
               let ip = DLNADiscoveryManager.normalizeLiteralIP(fb),
               DLNADiscoveryManager.isAllowedLANHostIP(ip) {
                return ip
            }
            return nil
        }()
        guard let host = resolvedHost else { return nil }

        let parts = trimmed.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let first = parts.first, first.lowercased().hasPrefix("v") else { return nil }
        let versionNum = Int(first.dropFirst()) ?? 1
        guard versionNum == 1 else { return nil }

        var kv: [String: String] = [:]
        for item in parts.dropFirst() {
            let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if pair.count == 2 {
                let k = pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let v = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
                kv[k] = v
            }
        }

        let tcpPortVal: UInt16 = {
            if let pStr = kv["port"] {
                guard let p = Int(pStr), (1024...65535).contains(p) else { return 0 }
                return UInt16(p)
            }
            return SDMLinkConstants.defaultTCPPort
        }()
        guard tcpPortVal >= 1024 else { return nil }
        let udpPortVal: UInt16 = {
            if let uStr = kv["udp_port"] ?? kv["udpport"] {
                guard let u = Int(uStr), (1024...65535).contains(u) else { return 0 }
                return UInt16(u)
            }
            return tcpPortVal
        }()
        guard udpPortVal >= 1024 else { return nil }

        let transportTokens: Set<String> = {
            guard let tRaw = kv["transport"], !tRaw.isEmpty else {
                return ["udp-iso", "tcp"]
            }
            return Set(tRaw.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        }()
        let hasUDPIso = transportTokens.contains("udp-iso") || transportTokens.contains("udp")
        let hasTCP = transportTokens.contains("tcp") || !hasUDPIso

        let mtuVal = kv["mtu"].flatMap(Int.init) ?? SDMLinkConstants.defaultMTU
        let dsdVal = kv["dsd"].flatMap(Int.init) ?? 512
        let pcmVal = kv["pcm"].flatMap(Int.init) ?? 768_000

        let hasExplicitFeatures = (kv["features"] != nil)
        let featureTokens: Set<String> = {
            guard let fRaw = kv["features"], !fRaw.isEmpty else { return [] }
            return Set(fRaw.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        }()
        let supportsReconfig = hasExplicitFeatures ? featureTokens.contains("reconfig") : true
        let supportsHold = hasExplicitFeatures ? featureTokens.contains("clock-hold") : true
        let supportsTx = featureTokens.contains("txtime")
        let advertisesStreamCRC = featureTokens.contains("stream-crc") || featureTokens.contains("stream_crc")

        var parsedFormats: Set<SDMLinkWireFormat> = []
        if let fmtRaw = kv["formats"], !fmtRaw.isEmpty {
            for tok in fmtRaw.split(separator: ",") {
                if let wf = SDMLinkWireFormat.parseToken(String(tok)) {
                    parsedFormats.insert(wf)
                }
            }
        }

        return SDMLinkEndpointInfo(
            version: versionNum,
            host: host,
            tcpPort: tcpPortVal,
            udpPort: udpPortVal,
            supportsUDPIso: hasUDPIso,
            supportsTCP: hasTCP,
            mtu: mtuVal,
            maxDSDRate: dsdVal,
            maxPCMRateHz: pcmVal,
            supportsInBandReconfig: supportsReconfig,
            supportsClockHold: supportsHold,
            supportsTxTime: supportsTx,
            advertisesStreamCRCFeature: advertisesStreamCRC,
            supportedWireFormats: parsedFormats.isEmpty ? nil : parsedFormats
        )
    }

    /// Извлекает метаданные `<X_SDMLINK ...>v1;...</X_SDMLINK>` из UPnP `description.xml`.
    public static func parseFromUPnPXML(_ xml: String, locationURL: URL) -> SDMLinkEndpointInfo? {
        guard let openRange = xml.range(of: "<X_SDMLINK", options: .caseInsensitive) else {
            return nil
        }
        let afterOpen = openRange.upperBound
        guard afterOpen < xml.endIndex,
              let closeBracket = xml[afterOpen...].firstIndex(of: ">") else {
            return nil
        }
        let tagHeader = String(xml[openRange.lowerBound...closeBracket])
        var innerValue = ""
        let contentStart = xml.index(after: closeBracket)
        if contentStart < xml.endIndex,
           let closeTag = xml.range(of: "</X_SDMLINK>", options: .caseInsensitive, range: contentStart..<xml.endIndex) {
            innerValue = xml[contentStart..<closeTag.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if !innerValue.isEmpty, let parsed = parse(headerValue: innerValue, locationURL: locationURL) {
            return parsed
        }

        // Fallback: build header string from XML attributes on `<X_SDMLINK version="1" port="49153" ...>`
        let mgr = DLNADiscoveryManager.shared
        let ver = mgr.extractXMLAttribute(attr: "version", from: tagHeader) ?? "1"
        guard ver == "1" || ver.lowercased() == "v1" else { return nil }
        var segments = ["v1"]
        if let p = mgr.extractXMLAttribute(attr: "port", from: tagHeader) { segments.append("port=\(p)") }
        if let up = mgr.extractXMLAttribute(attr: "udpPort", from: tagHeader) ?? mgr.extractXMLAttribute(attr: "udp_port", from: tagHeader) {
            segments.append("udp_port=\(up)")
        }
        if let tr = mgr.extractXMLAttribute(attr: "transport", from: tagHeader) { segments.append("transport=\(tr)") }
        if let m = mgr.extractXMLAttribute(attr: "mtu", from: tagHeader) { segments.append("mtu=\(m)") }
        if let d = mgr.extractXMLAttribute(attr: "dsd", from: tagHeader) { segments.append("dsd=\(d)") }
        if let pcm = mgr.extractXMLAttribute(attr: "pcm", from: tagHeader) { segments.append("pcm=\(pcm)") }
        if let feat = mgr.extractXMLAttribute(attr: "features", from: tagHeader) { segments.append("features=\(feat)") }
        if let fmts = mgr.extractXMLAttribute(attr: "formats", from: tagHeader) { segments.append("formats=\(fmts)") }
        return parse(headerValue: segments.joined(separator: ";"), locationURL: locationURL)
    }

    /// Парсит Bonjour `_sdmlink._tcp.` TXT-записи (`proto=sdmlink-v1`, `udp=iso`, `mtu=1360`, `features=...`, `dsd=512`, `pcm=768000`).
    public static func parseFromBonjourTXT(
        _ txtDict: [String: Data],
        host: String,
        servicePort: Int
    ) -> SDMLinkEndpointInfo? {
        guard let ip = DLNADiscoveryManager.normalizeLiteralIP(host),
              DLNADiscoveryManager.isAllowedLANHostIP(ip) else {
            return nil
        }
        var kv: [String: String] = [:]
        for (k, v) in txtDict {
            if let s = String(data: v, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
                kv[k.lowercased()] = s
            }
        }
        if let proto = kv["proto"], !proto.isEmpty, !proto.lowercased().contains("sdmlink-v1") {
            return nil
        }
        let tcpPort: UInt16
        if servicePort == 0 {
            tcpPort = SDMLinkConstants.defaultTCPPort
        } else if (1024...65535).contains(servicePort) {
            tcpPort = UInt16(servicePort)
        } else {
            return nil
        }
        let udpPort: UInt16
        if let uStr = kv["udp_port"] ?? kv["udpport"] {
            guard let u = Int(uStr), (1024...65535).contains(u) else { return nil }
            udpPort = UInt16(u)
        } else {
            udpPort = tcpPort
        }
        let udpIso: Bool = {
            if let explicitUDP = kv["udp"]?.lowercased() {
                return explicitUDP.contains("iso") || explicitUDP == "1" || explicitUDP == "true"
            }
            if let explicitTransport = kv["transport"]?.lowercased(), !explicitTransport.isEmpty {
                return explicitTransport.contains("udp")
            }
            return true
        }()
        let mtu = kv["mtu"].flatMap(Int.init) ?? SDMLinkConstants.defaultMTU
        let dsd = kv["dsd"].flatMap(Int.init) ?? 512
        let pcm = kv["pcm"].flatMap(Int.init) ?? 768_000

        let hasExplicitFeat = (kv["features"] != nil)
        let featSet = Set((kv["features"] ?? "").lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        var fmts: Set<SDMLinkWireFormat> = []
        if let fmtStr = kv["formats"] {
            for t in fmtStr.split(separator: ",") {
                if let f = SDMLinkWireFormat.parseToken(String(t)) { fmts.insert(f) }
            }
        }

        return SDMLinkEndpointInfo(
            version: 1,
            host: ip,
            tcpPort: tcpPort,
            udpPort: udpPort,
            supportsUDPIso: udpIso,
            supportsTCP: true,
            mtu: mtu,
            maxDSDRate: dsd,
            maxPCMRateHz: pcm,
            supportsInBandReconfig: hasExplicitFeat ? featSet.contains("reconfig") : true,
            supportsClockHold: hasExplicitFeat ? featSet.contains("clock-hold") : true,
            supportsTxTime: featSet.contains("txtime"),
            advertisesStreamCRCFeature: featSet.contains("stream-crc") || featSet.contains("stream_crc"),
            supportedWireFormats: fmts.isEmpty ? nil : fmts
        )
    }

    /// Проверяет наличие `sdmlink-udp:*:audio/x-sdmlink:...` / `sdmlink-tcp:*:audio/x-sdmlink:...` в UPnP `ConnectionManager` `Sink`.
    public static func parseFromSinkProtocolInfo(_ sinkRaw: String, locationURL: URL) -> SDMLinkEndpointInfo? {
        guard let rawHost = locationURL.host,
              let ip = DLNADiscoveryManager.normalizeLiteralIP(rawHost),
              DLNADiscoveryManager.isAllowedLANHostIP(ip) else {
            return nil
        }
        let lower = sinkRaw.lowercased()
        guard lower.contains("audio/x-sdmlink") || lower.contains("sdmlink-udp:") || lower.contains("sdmlink-tcp:") else {
            return nil
        }
        var hasUDP = false
        var hasTCP = false
        var mtu = SDMLinkConstants.defaultMTU
        for entry in sinkRaw.split(separator: ",") {
            let parts = entry.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count >= 3 else { continue }
            let proto = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let mime = parts[2].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard proto.hasPrefix("sdmlink") || mime.contains("audio/x-sdmlink") else { continue }
            if proto == "sdmlink-udp" { hasUDP = true }
            if proto == "sdmlink-tcp" { hasTCP = true }
            if parts.count >= 4 {
                for param in parts[3].split(separator: ";") {
                    let kv = param.split(separator: "=", maxSplits: 1)
                    if kv.count == 2 && kv[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "mtu",
                       let parsedMTU = Int(kv[1].trimmingCharacters(in: .whitespacesAndNewlines)) {
                        mtu = parsedMTU
                    }
                }
            }
        }
        guard hasUDP || hasTCP else { return nil }
        return SDMLinkEndpointInfo(
            version: 1,
            host: ip,
            tcpPort: SDMLinkConstants.defaultTCPPort,
            udpPort: SDMLinkConstants.defaultUDPPort,
            supportsUDPIso: hasUDP,
            supportsTCP: hasTCP || !hasUDP,
            mtu: mtu
        )
    }
}

// MARK: - Lossless DSD_U32_BE / DSD_U32_LE & Bit-Exact PCM Frame Packers

/// Накопитель планарных `MSB-first` DSD байтов для упаковки в 8-байтные стерео-контейнеры
/// `DSD_U32_BE` (`[L0, L1, L2, L3, R0, R1, R2, R3]`) или `DSD_U32_LE` (`[L3, L2, L1, L0, R3, R2, R1, R0]`)
/// без потери остаточных `1..3` байт на дробных границах ASRC-тайлов.
public struct DSDU32PlanarAccumulator: Sendable {
    @usableFromInline internal var carryL: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
    @usableFromInline internal var carryR: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
    @usableFromInline internal var _carryCount: Int = 0
    @inlinable public var carryCount: Int { _carryCount }

    public init() {}

    public mutating func reset() {
        _carryCount = 0
    }

    /// Zero-allocation упаковка планарных `MSB-first` DSD байтов напрямую в предвыделенный буфер `dst`
    /// (ёмкость `dst` должна быть не менее `((carryCount + byteCountPerChannel) / 4) * 8` байт).
    /// Возвращает точное число записанных байт (кратно `8`).
    @inlinable
    public mutating func appendPlanarMSBBytes(
        leftMSB: UnsafePointer<UInt8>,
        rightMSB: UnsafePointer<UInt8>,
        byteCountPerChannel: Int,
        littleEndianWords: Bool = false,
        into dst: UnsafeMutablePointer<UInt8>
    ) -> Int {
        guard byteCountPerChannel > 0 else { return 0 }
        var srcIdx = 0
        var outOffset = 0

        while srcIdx < byteCountPerChannel {
            if _carryCount == 0 && (byteCountPerChannel - srcIdx) >= 4 {
                let l0 = leftMSB[srcIdx]
                let l1 = leftMSB[srcIdx + 1]
                let l2 = leftMSB[srcIdx + 2]
                let l3 = leftMSB[srcIdx + 3]
                let r0 = rightMSB[srcIdx]
                let r1 = rightMSB[srcIdx + 1]
                let r2 = rightMSB[srcIdx + 2]
                let r3 = rightMSB[srcIdx + 3]
                if littleEndianWords {
                    dst[outOffset]     = l3
                    dst[outOffset + 1] = l2
                    dst[outOffset + 2] = l1
                    dst[outOffset + 3] = l0
                    dst[outOffset + 4] = r3
                    dst[outOffset + 5] = r2
                    dst[outOffset + 6] = r1
                    dst[outOffset + 7] = r0
                } else {
                    dst[outOffset]     = l0
                    dst[outOffset + 1] = l1
                    dst[outOffset + 2] = l2
                    dst[outOffset + 3] = l3
                    dst[outOffset + 4] = r0
                    dst[outOffset + 5] = r1
                    dst[outOffset + 6] = r2
                    dst[outOffset + 7] = r3
                }
                srcIdx += 4
                outOffset += 8
            } else {
                let lb = leftMSB[srcIdx]
                let rb = rightMSB[srcIdx]
                switch _carryCount {
                case 0: carryL.0 = lb; carryR.0 = rb
                case 1: carryL.1 = lb; carryR.1 = rb
                case 2: carryL.2 = lb; carryR.2 = rb
                default: carryL.3 = lb; carryR.3 = rb
                }
                _carryCount += 1
                srcIdx += 1

                if _carryCount == 4 {
                    if littleEndianWords {
                        dst[outOffset]     = carryL.3
                        dst[outOffset + 1] = carryL.2
                        dst[outOffset + 2] = carryL.1
                        dst[outOffset + 3] = carryL.0
                        dst[outOffset + 4] = carryR.3
                        dst[outOffset + 5] = carryR.2
                        dst[outOffset + 6] = carryR.1
                        dst[outOffset + 7] = carryR.0
                    } else {
                        dst[outOffset]     = carryL.0
                        dst[outOffset + 1] = carryL.1
                        dst[outOffset + 2] = carryL.2
                        dst[outOffset + 3] = carryL.3
                        dst[outOffset + 4] = carryR.0
                        dst[outOffset + 5] = carryR.1
                        dst[outOffset + 6] = carryR.2
                        dst[outOffset + 7] = carryR.3
                    }
                    outOffset += 8
                    _carryCount = 0
                }
            }
        }
        return outOffset
    }

    public mutating func appendPlanarMSBBytes(
        leftMSB: UnsafePointer<UInt8>,
        rightMSB: UnsafePointer<UInt8>,
        byteCountPerChannel: Int,
        littleEndianWords: Bool = false
    ) -> Data {
        guard byteCountPerChannel > 0 else { return Data() }
        let totalPerCh = carryCount + byteCountPerChannel
        let fullContainers = totalPerCh / 4
        guard fullContainers > 0 else {
            var dummy: UInt8 = 0
            _ = withUnsafeMutablePointer(to: &dummy) { ptr in
                appendPlanarMSBBytes(
                    leftMSB: leftMSB,
                    rightMSB: rightMSB,
                    byteCountPerChannel: byteCountPerChannel,
                    littleEndianWords: littleEndianWords,
                    into: ptr
                )
            }
            return Data()
        }
        var out = Data(count: fullContainers * 8)
        let written = out.withUnsafeMutableBytes { rawOut -> Int in
            guard let dst = rawOut.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            return appendPlanarMSBBytes(
                leftMSB: leftMSB,
                rightMSB: rightMSB,
                byteCountPerChannel: byteCountPerChannel,
                littleEndianWords: littleEndianWords,
                into: dst
            )
        }
        if written < out.count {
            out.removeSubrange(written..<out.count)
        }
        return out
    }
}

public enum SDMLinkPCMPacker {
    /// Беспотерьно расширяет `S16_LE` (`4 B/frame`) в `S32_LE` (`8 B/frame`, `sample << 16`) для ALSA `hw:` ЦАП, принимающих только `S32_LE`.
    public static func widenS16LEToS32LE(_ data: Data) -> Data {
        let sampleCount = data.count / 2
        guard sampleCount > 0 else { return Data() }
        var out = Data(count: sampleCount * 4)
        data.withUnsafeBytes { rawIn in
            out.withUnsafeMutableBytes { rawOut in
                guard let src = rawIn.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let dst = rawOut.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for i in 0..<sampleCount {
                    let sBase = i * 2
                    let dBase = i * 4
                    dst[dBase]     = 0
                    dst[dBase + 1] = 0
                    dst[dBase + 2] = src[sBase]
                    dst[dBase + 3] = src[sBase + 1]
                }
            }
        }
        return out
    }

    /// Беспотерьно расширяет `S24_3LE` (`6 B/frame`) в `S32_LE` (`8 B/frame`, `sample << 8`).
    public static func widenS24_3LEToS32LE(_ data: Data) -> Data {
        let sampleCount = data.count / 3
        guard sampleCount > 0 else { return Data() }
        var out = Data(count: sampleCount * 4)
        data.withUnsafeBytes { rawIn in
            out.withUnsafeMutableBytes { rawOut in
                guard let src = rawIn.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let dst = rawOut.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for i in 0..<sampleCount {
                    let sBase = i * 3
                    let dBase = i * 4
                    dst[dBase]     = 0
                    dst[dBase + 1] = src[sBase]
                    dst[dBase + 2] = src[sBase + 1]
                    dst[dBase + 3] = src[sBase + 2]
                }
            }
        }
        return out
    }

    /// Беспотерьно расширяет `S16_LE` (`4 B/frame`) в `S24_3LE` (`6 B/frame`, `sample << 8`).
    public static func widenS16LEToS24_3LE(_ data: Data) -> Data {
        let sampleCount = data.count / 2
        guard sampleCount > 0 else { return Data() }
        var out = Data(count: sampleCount * 3)
        data.withUnsafeBytes { rawIn in
            out.withUnsafeMutableBytes { rawOut in
                guard let src = rawIn.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let dst = rawOut.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for i in 0..<sampleCount {
                    let sBase = i * 2
                    let dBase = i * 3
                    dst[dBase]     = 0
                    dst[dBase + 1] = src[sBase]
                    dst[dBase + 2] = src[sBase + 1]
                }
            }
        }
        return out
    }

    /// Сужает `S24_3LE` (`6 B/frame`) в `S16_LE` (`4 B/frame`, округление старших 16 бит с защитой от переполнения) для 16-bit-only ALSA эндпоинтов.
    public static func narrowS24_3LEToS16LE(_ data: Data) -> Data {
        let sampleCount = data.count / 3
        guard sampleCount > 0 else { return Data() }
        var out = Data(count: sampleCount * 2)
        data.withUnsafeBytes { rawIn in
            out.withUnsafeMutableBytes { rawOut in
                guard let src = rawIn.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let dst = rawOut.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for i in 0..<sampleCount {
                    let sBase = i * 3
                    let dBase = i * 2
                    let b0 = Int32(src[sBase])
                    let b1 = Int32(src[sBase + 1])
                    let b2 = Int32(Int8(bitPattern: src[sBase + 2]))
                    let s24 = (b2 << 16) | (b1 << 8) | b0
                    let rounded = max(-32_768, min(32_767, (s24 + 128) >> 8))
                    let u16 = UInt16(bitPattern: Int16(rounded))
                    dst[dBase]     = UInt8(truncatingIfNeeded: u16)
                    dst[dBase + 1] = UInt8(truncatingIfNeeded: u16 >> 8)
                }
            }
        }
        return out
    }

    /// Упаковывает `S32_LE` DSP-слова (`2` слова на стерео-фрейм) в `S16_LE` (`4 B/frame`).
    public static func packS32LEToS16LE(
        words: UnsafePointer<Int32>,
        wordCount: Int,
        into dst: UnsafeMutablePointer<UInt8>
    ) {
        guard wordCount > 0 else { return }
        for i in 0..<wordCount {
            let s32 = Int64(words[i])
            let rounded = max(-32_768, min(32_767, Int32((s32 + 32_768) >> 16)))
            let u16 = UInt16(bitPattern: Int16(rounded))
            let dBase = i * 2
            dst[dBase]     = UInt8(truncatingIfNeeded: u16)
            dst[dBase + 1] = UInt8(truncatingIfNeeded: u16 >> 8)
        }
    }
}
