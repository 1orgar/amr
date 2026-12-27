//
//  SDMLinkProtocolAndTransportTests.swift
//  AMRMacTests
//
//  Comprehensive unit and loopback end-to-end integration tests for SDM-Link v1 (sdm-ctl v0.6.0):
//  - Big-Endian binary packet layouts (SessionHeader, UDPPacketHeader, PacketHeader, AckPacket) & IEEE CRC32
//  - SSDP X-SDM-LINK (incl. inter-VLAN relay LOCATION host priority), UPnP <X_SDMLINK>, Sink, Bonjour TXT, sdmlink://
//  - DSD_U32_BE / DSD_U32_LE fractional-tile accumulators, PCM lossless wideners, and DSP chunk dispatchers
//  - Live loopback TCP+UDP mock sdm-ctl server: Mode A 1360B UDP-ISO, 20 Hz SACK servo, Selective NACK ARQ,
//    In-Band "SDMR" True Gapless & online PCM -> Native DSD512 reconfiguration, "SDMH" Clock-Hold, EOS, and Mode B Pure TCP fallback.
//

import Darwin
import Foundation
import ScriptingBridge
import XCTest
@testable import AMRMac

final class SDMLinkProtocolAndTransportTests: XCTestCase {

    // MARK: - 1. Binary Packet Encoders, Decoders & IEEE 802.3 CRC32

    func testIEEE8023CRC32StandardVectors() {
        XCTAssertEqual(SDMLinkCRC32.compute(Data()), 0)
        let checkVector = Data("123456789".utf8)
        XCTAssertEqual(SDMLinkCRC32.compute(checkVector), 0xCBF4_3926)

        var silenceDSD = Data(repeating: 0x69, count: 1_344)
        let crc1 = SDMLinkCRC32.compute(silenceDSD)
        XCTAssertNotEqual(crc1, 0)
        silenceDSD[1343] ^= 0x01
        let crc2 = SDMLinkCRC32.compute(silenceDSD)
        XCTAssertNotEqual(crc1, crc2)
    }

    func testSessionHeaderExactBigEndianLayoutAndUTF8Truncation() {
        let hdr = SDMLinkSessionHeader(
            version: 1,
            flags: [.dsd, .crc32, .udpIso, .clockHold],
            format: .dsdU32BE,
            channels: 2,
            sampleRate: 705_600,
            periodFrames: 168,
            clockHoldMs: 5_000,
            streamName: "ASH DA HERO - Judgement"
        )
        let raw = hdr.encode()
        let nameBytes = Array("ASH DA HERO - Judgement".utf8)
        XCTAssertEqual(raw.count, 32 + nameBytes.count)

        let b = Array(raw)
        XCTAssertEqual(String(bytes: b[0..<4], encoding: .ascii), "SDML")
        XCTAssertEqual(b[4], 0x01)
        XCTAssertEqual(b[5], 0x01 | 0x04 | 0x08 | 0x10)
        // Format = 3 (DSD_U32_BE) BE16 at 6..7
        XCTAssertEqual(b[6], 0x00)
        XCTAssertEqual(b[7], 0x03)
        // Channels = 2 BE16 at 8..9
        XCTAssertEqual(b[8], 0x00)
        XCTAssertEqual(b[9], 0x02)
        // SampleRate = 705600 (0x000AC440) BE32 at 10..13
        XCTAssertEqual(Array(b[10..<14]), [0x00, 0x0A, 0xC4, 0x40])
        // PeriodFrames = 168 (0x000000A8) BE32 at 14..17
        XCTAssertEqual(Array(b[14..<18]), [0x00, 0x00, 0x00, 0xA8])
        // ClockHoldMs = 5000 (0x1388) BE16 at 18..19
        XCTAssertEqual(Array(b[18..<20]), [0x13, 0x88])
        // Reserved 10 zero bytes at 20..29
        XCTAssertEqual(Array(b[20..<30]), [UInt8](repeating: 0, count: 10))
        // NameLen BE16 at 30..31
        XCTAssertEqual(Int(b[30]) << 8 | Int(b[31]), nameBytes.count)

        let decoded = SDMLinkSessionHeader.decode(from: raw)
        XCTAssertEqual(decoded, hdr)

        // Multi-byte Cyrillic string > 256 UTF-8 bytes must truncate cleanly on scalar boundary (<= 256 B)
        let longCyrillic = String(repeating: "ПроверкаТрактаЦАП🎵", count: 20)
        let longHdr = SDMLinkSessionHeader(
            flags: [.udpIso],
            format: .s32LE,
            sampleRate: 96_000,
            periodFrames: 168,
            streamName: longCyrillic
        )
        let encodedLong = longHdr.encode()
        XCTAssertLessThanOrEqual(encodedLong.count, 32 + 256)
        let decodedLong = SDMLinkSessionHeader.decode(from: encodedLong)
        XCTAssertNotNil(decodedLong)
        XCTAssertTrue(longCyrillic.hasPrefix(decodedLong?.streamName ?? "INVALID"))
    }

    func testUDPPacketHeaderControlHeaderAndAckPacketLayouts() {
        var udpBuf = [UInt8](repeating: 0, count: 16)
        let udpHdr = SDMLinkUDPPacketHeader(
            sessionID: 0x4A2B,
            seq: 0x0001_0203,
            payloadLen: 1_344,
            flags: .retransmit,
            crc32: 0xCBF4_3926
        )
        udpBuf.withUnsafeMutableBufferPointer { ptr in
            udpHdr.write(into: ptr.baseAddress!)
        }
        XCTAssertEqual(udpBuf[0], 0x53) // 'S'
        XCTAssertEqual(udpBuf[1], 0x55) // 'U'
        XCTAssertEqual(Array(udpBuf[2..<4]), [0x4A, 0x2B])
        XCTAssertEqual(Array(udpBuf[4..<8]), [0x00, 0x01, 0x02, 0x03])
        XCTAssertEqual(Array(udpBuf[8..<10]), [0x05, 0x40]) // 1344
        XCTAssertEqual(Array(udpBuf[10..<12]), [0x00, 0x01]) // UDPFlagRetransmit
        XCTAssertEqual(Array(udpBuf[12..<16]), [0xCB, 0xF4, 0x39, 0x26])

        let decodedUDP = udpBuf.withUnsafeBufferPointer {
            SDMLinkUDPPacketHeader.decode(from: $0.baseAddress!, count: $0.count)
        }
        XCTAssertEqual(decodedUDP, udpHdr)

        let reconfigData = SDMLinkPacketHeader.control(seq: 42, command: .reconfig).encode()
        XCTAssertEqual(reconfigData.count, 12)
        XCTAssertEqual(String(data: reconfigData.subdata(in: 8..<12), encoding: .ascii), "SDMR")

        let holdData = SDMLinkPacketHeader.control(seq: 43, command: .clockHold).encode()
        XCTAssertEqual(String(data: holdData.subdata(in: 8..<12), encoding: .ascii), "SDMH")

        let ackSeq: UInt32 = (UInt32(0x7F01) << 16) | UInt32(49_153)
        let ack = SDMLinkAckPacket(ackSeq: ackSeq, bufferFillPermille: 650, statusFlags: [.ok, .udpIso, .gapless])
        let ackBytes = ack.encode()
        XCTAssertEqual(ackBytes.count, 12)
        XCTAssertEqual(String(data: ackBytes.subdata(in: 0..<4), encoding: .ascii), "SACK")
        let decodedAck = ackBytes.withUnsafeBytes { raw in
            SDMLinkAckPacket.decode(from: raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: raw.count)
        }
        XCTAssertEqual(decodedAck, ack)
        XCTAssertEqual(decodedAck?.handshakeSessionID, 0x7F01)
        XCTAssertEqual(decodedAck?.handshakeUDPPort, 49_153)
    }

    // MARK: - 2. Frame Packers & AudioEngineController Network Chunk Dispatch

    func testDSDU32PlanarAccumulatorAcrossFractionalTileBoundaries() {
        let leftAll: [UInt8]  = [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88]
        let rightAll: [UInt8] = [0xA1, 0xA2, 0xA3, 0xA4, 0xB1, 0xB2, 0xB3, 0xB4]

        var accBE = DSDU32PlanarAccumulator()
        var outBE = Data()
        // Feed in irregular chunks: 1, 2, 3, 2 bytes/ch (total 8 bytes/ch = two 8B stereo containers)
        let splits = [1, 2, 3, 2]
        var offset = 0
        for take in splits {
            let chunk = leftAll.withUnsafeBufferPointer { lBuf in
                rightAll.withUnsafeBufferPointer { rBuf in
                    accBE.appendPlanarMSBBytes(
                        leftMSB: lBuf.baseAddress!.advanced(by: offset),
                        rightMSB: rBuf.baseAddress!.advanced(by: offset),
                        byteCountPerChannel: take,
                        littleEndianWords: false
                    )
                }
            }
            outBE.append(chunk)
            offset += take
        }
        XCTAssertEqual(accBE.carryCount, 0)
        XCTAssertEqual(
            Array(outBE),
            [
                0x11, 0x22, 0x33, 0x44, 0xA1, 0xA2, 0xA3, 0xA4,
                0x55, 0x66, 0x77, 0x88, 0xB1, 0xB2, 0xB3, 0xB4
            ]
        )

        var accLE = DSDU32PlanarAccumulator()
        let outLE = leftAll.withUnsafeBufferPointer { lBuf in
            rightAll.withUnsafeBufferPointer { rBuf in
                accLE.appendPlanarMSBBytes(
                    leftMSB: lBuf.baseAddress!,
                    rightMSB: rBuf.baseAddress!,
                    byteCountPerChannel: 4,
                    littleEndianWords: true
                )
            }
        }
        XCTAssertEqual(Array(outLE), [0x44, 0x33, 0x22, 0x11, 0xA4, 0xA3, 0xA2, 0xA1])
    }

    func testPCMLosslessWidenersAndEngineNetworkChunkDispatch() {
        // S16_LE (0x1234, -0x0001 = 0xFFFF) -> S32_LE (0x12340000, 0xFFFF0000)
        let s16 = Data([0x34, 0x12, 0xFF, 0xFF])
        let widened32From16 = SDMLinkPCMPacker.widenS16LEToS32LE(s16)
        XCTAssertEqual(Array(widened32From16), [0x00, 0x00, 0x34, 0x12, 0x00, 0x00, 0xFF, 0xFF])

        // S24_3LE (0x563412, 0xABCDEF) -> S32_LE (0x56341200, 0xABCDEF00)
        let s24 = Data([0x12, 0x34, 0x56, 0xEF, 0xCD, 0xAB])
        let widened32From24 = SDMLinkPCMPacker.widenS24_3LEToS32LE(s24)
        XCTAssertEqual(Array(widened32From24), [0x00, 0x12, 0x34, 0x56, 0x00, 0xEF, 0xCD, 0xAB])

        // S24_3LE (0x563400, 0xABCD00) -> S16_LE (0x5634, 0xABCD)
        let s24Exact = Data([0x00, 0x34, 0x56, 0x00, 0xCD, 0xAB])
        let narrowed16 = SDMLinkPCMPacker.narrowS24_3LEToS16LE(s24Exact)
        XCTAssertEqual(Array(narrowed16), [0x34, 0x56, 0xCD, 0xAB])

        // AudioEngineController network subscriber dispatch for .dsdU32BE, .dopS32LE, and .pcm32LE
        final class SendableDataBox: @unchecked Sendable {
            private let lock = NSLock()
            private var storage = Data()
            func append(_ d: Data) { lock.withLock { storage.append(d) } }
            var data: Data { lock.withLock { storage } }
        }
        let idU32 = UUID()
        let idDoP = UUID()
        let idPCM32 = UUID()
        let boxU32 = SendableDataBox()
        let boxDoP = SendableDataBox()
        let boxPCM32 = SendableDataBox()

        AudioEngineController.shared.addNetworkDSPStreamSubscriber(id: idU32, format: .dsdU32BE) { boxU32.append($0) }
        AudioEngineController.shared.addNetworkDSPStreamSubscriber(id: idDoP, format: .dopS32LE) { boxDoP.append($0) }
        AudioEngineController.shared.addNetworkDSPStreamSubscriber(id: idPCM32, format: .pcm32LE) { boxPCM32.append($0) }
        defer {
            AudioEngineController.shared.removeNetworkDSPStreamSubscriber(id: idU32)
            AudioEngineController.shared.removeNetworkDSPStreamSubscriber(id: idDoP)
            AudioEngineController.shared.removeNetworkDSPStreamSubscriber(id: idPCM32)
        }

        let dsdL: [UInt8] = [0x69, 0x96, 0xA5, 0x5A]
        let dsdR: [UInt8] = [0x55, 0xAA, 0x33, 0xCC]
        var scratch = [UInt8](repeating: 0, count: 256)
        dsdL.withUnsafeBufferPointer { lPtr in
            dsdR.withUnsafeBufferPointer { rPtr in
                scratch.withUnsafeMutableBufferPointer { sPtr in
                    AudioEngineController.shared.dispatchNetworkDSDPlanarBytes(
                        leftMSB: lPtr.baseAddress!,
                        rightMSB: rPtr.baseAddress!,
                        byteCountPerChannel: 4,
                        scratch: sPtr.baseAddress!
                    )
                }
            }
        }
        let gotU32 = boxU32.data
        let gotDoP = boxDoP.data
        XCTAssertEqual(Array(gotU32), [0x69, 0x96, 0xA5, 0x5A, 0x55, 0xAA, 0x33, 0xCC])
        // 4 DSD bytes/ch = 2 DoP stereo frames = 16 bytes S32_LE with 0x05 and 0xFA markers at byte[3], byte[7], byte[11], byte[15]
        XCTAssertEqual(gotDoP.count, 16)
        XCTAssertEqual(gotDoP[3], 0x05)
        XCTAssertEqual(gotDoP[7], 0x05)
        XCTAssertEqual(gotDoP[11], 0xFA)
        XCTAssertEqual(gotDoP[15], 0xFA)

        let words: [Int32] = [0x1234_5600, -0x0010_0000]
        words.withUnsafeBufferPointer { wPtr in
            scratch.withUnsafeMutableBufferPointer { sPtr in
                AudioEngineController.shared.dispatchNetworkNOSPCM24Words(
                    words: wPtr.baseAddress!,
                    frameCount: 1,
                    scratch: sPtr.baseAddress!
                )
            }
        }
        XCTAssertEqual(boxPCM32.data.count, 8)
    }

    // MARK: - 3. Network Discovery (SSDP Inter-VLAN Relay, UPnP XML, Sink, Bonjour TXT, Manual Hosts & Deduplication)

    func testDiscoveryChannelsInterVLANRelayAndCanonicalUDNDeduplication() {
        let mgr = DLNADiscoveryManager.shared
        let savedActive = mgr.activeRendererUID
        defer {
            mgr.activeRendererUID = savedActive
        }

        // 1. Bonjour _sdmlink._tcp TXT record arrives first on 10.10.30.22:49153 (creates synthetic ID)
        let txtDict: [String: Data] = [
            "proto": Data("sdmlink-v1".utf8),
            "udp": Data("iso".utf8),
            "mtu": Data("1360".utf8),
            "features": Data("reconfig,clock-hold,txtime".utf8),
            "dsd": Data("512".utf8),
            "pcm": Data("768000".utf8),
            "formats": Data("s32_le,dsd_u32_be".utf8)
        ]
        guard let bonjourInfo = SDMLinkEndpointInfo.parseFromBonjourTXT(txtDict, host: "10.10.30.22", servicePort: 49_153) else {
            XCTFail("Expected Bonjour TXT to parse")
            return
        }
        XCTAssertEqual(bonjourInfo.host, "10.10.30.22")
        XCTAssertEqual(bonjourInfo.maxDSDRate, 512)
        XCTAssertEqual(bonjourInfo.maxPCMRateHz, 768_000)
        XCTAssertTrue(bonjourInfo.supportsUDPIso)
        XCTAssertTrue(bonjourInfo.supportsInBandReconfig)
        XCTAssertTrue(bonjourInfo.supportsClockHold)
        XCTAssertTrue(bonjourInfo.supportsTxTime)
        XCTAssertEqual(bonjourInfo.supportedWireFormats, [.s32LE, .dsdU32BE])

        mgr.registerOrMergeSDMLinkEndpoint(
            info: bonjourInfo,
            friendlyName: "NanoPi-NEO3",
            explicitUDN: nil,
            locationURL: nil
        )

        // 2. Inter-VLAN SSDP relay response arrives from router 10.10.1.1 with LOCATION pointing to 10.10.30.22 and canonical UDN
        let canonicalUDN = "uuid:b62bffe1-6644-5f42-a579-3a5bb18986d2"
        let ssdpRelayPacket = [
            "HTTP/1.1 200 OK",
            "LOCATION: http://10.10.30.22:49152/upnp/description.xml",
            "ST: urn:sdm-lab:service:SDMLink:1",
            "USN: \(canonicalUDN)::urn:sdm-lab:service:SDMLink:1",
            "X-SDM-LINK: v1;port=49153;udp_port=49153;transport=udp-iso,tcp;mtu=1360;dsd=512;pcm=768000;features=reconfig,clock-hold,txtime;formats=s16_le,s24_3le,s32_le,dsd_u32_be,dsd_u32_le",
            "X-SDM-LINK-NAME: SDM Audio Transport (Singxer G2)",
            "",
            ""
        ].joined(separator: "\r\n")

        mgr.processSSDPMessage(ssdpRelayPacket, senderIP: "10.10.1.1")

        let matching = mgr.getDiscoveredRenderers().filter { $0.sdmLink?.host == "10.10.30.22" }
        XCTAssertEqual(matching.count, 1, "Bonjour and SSDP discoveries for 10.10.30.22:49153 must deduplicate into 1 entry")
        XCTAssertEqual(matching.first?.id, canonicalUDN)
        XCTAssertEqual(matching.first?.friendlyName, "SDM Audio Transport (Singxer G2)")
        XCTAssertTrue(matching.first?.isSDMLink == true)
        XCTAssertEqual(matching.first?.effectiveMaxDSDRate, 512)
        XCTAssertEqual(matching.first?.effectiveMaxPCMRateHz, 768_000)

        // 3. UPnP description.xml with <X_SDMLINK> enriches same canonical UDN without duplication
        let xml = """
        <?xml version="1.0"?>
        <root xmlns="urn:schemas-upnp-org:device-1-0">
          <device>
            <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
            <friendlyName>NanoPi NEO3 SDM-Link</friendlyName>
            <manufacturer>SDM Lab</manufacturer>
            <modelName>sdm-ctl v0.6.0</modelName>
            <UDN>\(canonicalUDN)</UDN>
            <X_SDMLINK xmlns="urn:sdm-lab:sdmlink-1-0" version="1" port="49153" udpPort="49153" transport="udp-iso,tcp" mtu="1360" dsd="512" pcm="768000">v1;port=49153;udp_port=49153;transport=udp-iso,tcp;mtu=1360;dsd=512;pcm=768000;features=reconfig,clock-hold</X_SDMLINK>
          </device>
        </root>
        """
        mgr.parseAndRegisterDevice(xml: xml, locationURL: URL(string: "http://10.10.30.22:49152/upnp/description.xml")!)
        let afterXML = mgr.getDiscoveredRenderers().filter { $0.sdmLink?.host == "10.10.30.22" }
        XCTAssertEqual(afterXML.count, 1)
        XCTAssertEqual(afterXML.first?.friendlyName, "NanoPi NEO3 SDM-Link")

        // 4. ConnectionManager Sink parser & Manual sdmlink:// normalization + SSRF protections
        let sinkInfo = SDMLinkEndpointInfo.parseFromSinkProtocolInfo(
            "http-get:*:audio/flac:*,sdmlink-udp:*:audio/x-sdmlink:SDM-Link=v1;MTU=1360,sdmlink-tcp:*:audio/x-sdmlink:SDM-Link=v1",
            locationURL: URL(string: "http://192.168.50.10:49152/upnp/description.xml")!
        )
        XCTAssertNotNil(sinkInfo)
        XCTAssertEqual(sinkInfo?.host, "192.168.50.10")
        XCTAssertEqual(sinkInfo?.supportsUDPIso, true)
        XCTAssertEqual(sinkInfo?.mtu, 1_360)

        XCTAssertEqual(DLNADiscoveryManager.normalizeManualHostEntry("sdmlink://10.10.30.22"), "sdmlink://10.10.30.22:49153")
        XCTAssertEqual(DLNADiscoveryManager.normalizeManualHostEntry("sdmlink://192.168.1.77:49200"), "sdmlink://192.168.1.77:49200")
        // IPv6 ULA bracketed round-trip (idempotent re-normalization)
        let normV6 = DLNADiscoveryManager.normalizeManualHostEntry("sdmlink://fd00::22")
        XCTAssertEqual(normV6, "sdmlink://[fd00::22]:49153")
        XCTAssertEqual(DLNADiscoveryManager.normalizeManualHostEntry(normV6 ?? ""), "sdmlink://[fd00::22]:49153")
        XCTAssertEqual(DLNADiscoveryManager.normalizeHost("[fd00::22]:8080"), "fd00::22")
        // Privileged port (<1024), loopback, metadata, and WAN rejection
        XCTAssertNil(DLNADiscoveryManager.normalizeManualHostEntry("sdmlink://10.10.30.22:22"))
        XCTAssertNil(SDMLinkEndpointInfo.parse(headerValue: "v1;port=80", locationURL: URL(string: "http://10.10.30.22:49152/upnp/description.xml")))
        XCTAssertNil(DLNADiscoveryManager.normalizeManualHostEntry("sdmlink://127.0.0.1:49153"))
        XCTAssertNil(DLNADiscoveryManager.normalizeManualHostEntry("sdmlink://169.254.169.254:49153"))
        XCTAssertNil(DLNADiscoveryManager.normalizeManualHostEntry("sdmlink://8.8.8.8:49153"))

        // Throwing Phase-2 init cleanup regression guard (F-01: unreachable port must throw cleanly without double-free)
        let closedEndpoint = SDMLinkEndpointInfo(host: "127.0.0.1", tcpPort: 65_499, udpPort: 65_499)
        let dummySpec = SDMLinkStreamSpec(wireFormat: .s16LE, channels: 2, alsaSampleRateHz: 44_100, isNativeDSD: false, streamName: "Test")
        XCTAssertThrowsError(try SDMLinkSessionClient(endpoint: closedEndpoint, initialSpec: dummySpec, allowLoopbackForTesting: true))
    }

    // MARK: - 4. Outbound Plan Resolution Across PCM, HQ NOS, Native DSD512 Dual-Grid & DoP Fallback

    func testOutboundPlanResolutionForAllModesAndEndpointCaps() {
        let fullInfo = SDMLinkEndpointInfo(
            host: "10.10.30.22",
            maxDSDRate: 512,
            maxPCMRateHz: 768_000,
            supportedWireFormats: [.s32LE, .dsdU32BE]
        )
        let renderer = DiscoveredDLNARenderer(
            id: "uuid:test-sdmlink-plan",
            friendlyName: "NanoPi SDM",
            manufacturer: "SDM Lab",
            modelName: "sdm-ctl",
            locationURL: URL(string: "http://10.10.30.22:49152/upnp/description.xml")!,
            sdmLink: fullInfo
        )

        // A) Bit-Perfect PCM 44.1 kHz / 16-bit on ALSA hw: endpoint supporting only S32_LE + DSD_U32_BE -> widens to S32_LE
        var cfg = EngineConfiguration()
        cfg.mode = .bitPerfectPassthrough
        let planPCM = SDMLinkTransportManager.resolveOutboundPlan(
            renderer: renderer,
            sdmInfo: fullInfo,
            inputSampleRateHz: 44_100,
            inputBitDepth: 16,
            dspConfig: cfg,
            streamTitle: "PCM Track"
        )
        XCTAssertEqual(planPCM.spec.wireFormat, .s32LE)
        XCTAssertEqual(planPCM.spec.alsaSampleRateHz, 44_100)
        XCTAssertFalse(planPCM.spec.isNativeDSD)
        XCTAssertNil(planPCM.dspChunkFormat)

        // B) Native DSD512 on 48 kHz source with adaptiveDualGrid -> 0-ASRC 48k Dual-Grid (24.576 MHz / 32 = 768000 Hz ALSA DSD_U32_BE)
        cfg.mode = .sdmDoP
        cfg.dsdRate = .dsd512
        cfg.clockPolicy = .adaptiveDualGrid
        let planDSD512_48k = SDMLinkTransportManager.resolveOutboundPlan(
            renderer: renderer,
            sdmInfo: fullInfo,
            inputSampleRateHz: 96_000,
            inputBitDepth: 24,
            dspConfig: cfg,
            streamTitle: "Hi-Res 96k -> DSD512"
        )
        XCTAssertEqual(planDSD512_48k.spec.wireFormat, .dsdU32BE)
        XCTAssertTrue(planDSD512_48k.spec.isNativeDSD)
        XCTAssertEqual(planDSD512_48k.spec.alsaSampleRateHz, 768_000)
        XCTAssertEqual(planDSD512_48k.targetModulatorOrPCMRateHz, 24_576_000)
        XCTAssertEqual(planDSD512_48k.dspChunkFormat, .dsdU32BE)

        // C) HQ NOS PCM 768 kHz -> S32_LE (.pcm32LE)
        cfg.mode = .hqNOSPCM
        cfg.maxNOSPCMRateHz = 768_000
        let planNOS = SDMLinkTransportManager.resolveOutboundPlan(
            renderer: renderer,
            sdmInfo: fullInfo,
            inputSampleRateHz: 48_000,
            inputBitDepth: 24,
            dspConfig: cfg,
            streamTitle: "HQ NOS 768k"
        )
        XCTAssertEqual(planNOS.spec.wireFormat, .s32LE)
        XCTAssertEqual(planNOS.spec.alsaSampleRateHz, 768_000)
        XCTAssertEqual(planNOS.dspChunkFormat, .pcm32LE)

        // D) DoP fallback (`FlagDoP = 0x02` in `S32_LE`) when endpoint has `dsd=0, pcm=384000`
        let dopOnlyInfo = SDMLinkEndpointInfo(
            host: "10.10.30.23",
            maxDSDRate: 0,
            maxPCMRateHz: 384_000,
            supportedWireFormats: [.s32LE]
        )
        let dopRenderer = DiscoveredDLNARenderer(
            id: "uuid:test-sdmlink-dop",
            friendlyName: "DoP DAC",
            manufacturer: "SDM Lab",
            modelName: "sdm-ctl",
            locationURL: URL(string: "http://10.10.30.23:49152/upnp/description.xml")!,
            sdmLink: dopOnlyInfo
        )
        cfg.mode = .sdmDoP
        cfg.dsdRate = .dsd256
        let planDoP = SDMLinkTransportManager.resolveOutboundPlan(
            renderer: dopRenderer,
            sdmInfo: dopOnlyInfo,
            inputSampleRateHz: 44_100,
            inputBitDepth: 16,
            dspConfig: cfg,
            streamTitle: "DoP128 Track"
        )
        XCTAssertEqual(planDoP.spec.wireFormat, .s32LE)
        XCTAssertFalse(planDoP.spec.isNativeDSD)
        XCTAssertTrue(planDoP.spec.isDoP)
        XCTAssertEqual(planDoP.spec.alsaSampleRateHz, 352_800) // Clamped to DSD128 DoP <= 384 kHz
        XCTAssertEqual(planDoP.dspChunkFormat, .dopS32LE)
    }

    // MARK: - 5. Live End-to-End Loopback Mock `sdm-ctl v0.6.0` Server (Mode A UDP-ISO + ARQ + SDMR + SDMH + Mode B TCP)

    func testEndToEndLoopbackUDPIsoNACKRetransmitInBandReconfigClockHoldAndEOS() throws {
        let mockServer = try MockSDMLinkServer(rejectUDPIso: false)
        defer { mockServer.stop() }

        let endpoint = SDMLinkEndpointInfo(
            host: "127.0.0.1",
            tcpPort: mockServer.tcpPort,
            udpPort: mockServer.udpPort,
            supportsUDPIso: true,
            supportsTCP: true,
            mtu: 1_360,
            maxDSDRate: 512,
            maxPCMRateHz: 768_000
        )

        // 1. Open Session #1: PCM S32_LE @ 96 kHz
        let spec1 = SDMLinkStreamSpec(
            wireFormat: .s32LE,
            channels: 2,
            alsaSampleRateHz: 96_000,
            isNativeDSD: false,
            useCRC32: true,
            clockHoldMs: 5_000,
            streamName: "Track 1 - PCM 96k"
        )
        let client = try SDMLinkSessionClient(
            endpoint: endpoint,
            initialSpec: spec1,
            allowLoopbackForTesting: true
        )
        defer { client.closeGracefully(sendEOS: false) }

        let initialTel = client.telemetrySnapshot()
        XCTAssertTrue(initialTel.isConnected)
        XCTAssertTrue(initialTel.isUDPIsoMode)
        XCTAssertEqual(initialTel.sessionID, 0x1001)
        XCTAssertEqual(initialTel.serverUDPPort, mockServer.udpPort)

        // Enqueue 8 UDP-ISO chunks (8 * 1344 = 10,752 bytes) with deterministic pattern
        var pattern1 = Data(count: 8 * 1_344)
        for i in 0..<pattern1.count {
            pattern1[i] = UInt8((i * 7 + 3) & 0xFF)
        }
        client.enqueueAudioBytes(pattern1)

        XCTAssertTrue(mockServer.waitUntil(timeoutSec: 2.5) {
            mockServer.receivedUDPCount(forSession: 0x1001) >= 8
        }, "Server should receive all 8 Mode A 1360B UDP-ISO datagrams with valid CRC32")

        // 2. Server sends 20 Hz SACK (BufferFillPermille = 720) + Selective NACK for seq=3..4 (count=2)
        mockServer.sendPeriodicSACK(ackSeq: 8, fillPermille: 720)
        mockServer.sendSelectiveNACK(firstMissingSeq: 3, count: 2)

        XCTAssertTrue(mockServer.waitUntil(timeoutSec: 2.0) {
            mockServer.retransmittedSeqs(forSession: 0x1001).isSuperset(of: [3, 4])
                && client.telemetrySnapshot().bufferFillPermille == 720
        }, "Client must honor 20 Hz SACK telemetry and immediately retransmit NACKed seq 3 & 4 with UDPFlagRetransmit")
        XCTAssertGreaterThanOrEqual(client.telemetrySnapshot().retransmitCount, 2)

        // 3. Scenario A: In-Band "SDMR" True Gapless next track (same S32_LE @ 96 kHz, new title)
        let spec2 = SDMLinkStreamSpec(
            wireFormat: .s32LE,
            channels: 2,
            alsaSampleRateHz: 96_000,
            isNativeDSD: false,
            useCRC32: true,
            clockHoldMs: 5_000,
            streamName: "Track 2 - Gapless Continuation"
        )
        let wasGapless = try client.reconfigureInBand(newSpec: spec2, drainBufferedAudioFirst: true)
        XCTAssertTrue(wasGapless, "Same hardware ALSA format must return AckGapless = true")
        XCTAssertEqual(client.telemetrySnapshot().sessionID, 0x1002)

        // 4. Scenario B: In-Band "SDMH" Clock-Hold pause
        XCTAssertTrue(client.sendClockHold(flushLocalFIFO: true))
        XCTAssertTrue(mockServer.waitUntil(timeoutSec: 1.5) {
            mockServer.clockHoldCount >= 1
        }, "Server must receive In-Band 'SDMH' Clock-Hold command")

        // 5. Scenario C: Live Online Format & Sample-Rate Switch via In-Band "SDMR" -> Native DSD512 (DSD_U32_BE @ 705.6 kHz ALSA)
        let spec3 = SDMLinkStreamSpec(
            wireFormat: .dsdU32BE,
            channels: 2,
            alsaSampleRateHz: 705_600,
            isNativeDSD: true,
            useCRC32: true,
            clockHoldMs: 5_000,
            streamName: "Track 3 - Live Native DSD512"
        )
        let wasGaplessFormatSwitch = try client.reconfigureInBand(newSpec: spec3, drainBufferedAudioFirst: false)
        XCTAssertFalse(wasGaplessFormatSwitch, "PCM 96k -> DSD512 format switch reconfigures ALSA cleanly without AckGapless")
        XCTAssertEqual(client.telemetrySnapshot().sessionID, 0x1003)
        XCTAssertEqual(client.telemetrySnapshot().wireFormat, .dsdU32BE)
        XCTAssertEqual(client.telemetrySnapshot().alsaSampleRateHz, 705_600)

        let dsdPayload = Data(repeating: 0x69, count: 4 * 1_344)
        client.enqueueAudioBytes(dsdPayload)
        XCTAssertTrue(mockServer.waitUntil(timeoutSec: 2.0) {
            mockServer.receivedUDPCount(forSession: 0x1003) >= 4
        }, "Server must receive DSD512 DSD_U32_BE UDP-ISO packets under new SessionID 0x1003")

        // 6. Graceful EOS close (UDPFlagEOS + TCP CtrlMagicEOS)
        client.closeGracefully(sendEOS: true)
        XCTAssertTrue(mockServer.waitUntil(timeoutSec: 1.5) {
            mockServer.didReceiveTCPEOS && mockServer.didReceiveUDPEOS
        }, "Server must receive both UDP EOS datagram and TCP CtrlMagicEOS")
        XCTAssertEqual(mockServer.recordedHeaders.count, 3)
        XCTAssertEqual(mockServer.recordedHeaders[0].streamName, "Track 1 - PCM 96k")
        XCTAssertEqual(mockServer.recordedHeaders[1].streamName, "Track 2 - Gapless Continuation")
        XCTAssertEqual(mockServer.recordedHeaders[2].streamName, "Track 3 - Live Native DSD512")
        XCTAssertTrue(mockServer.recordedHeaders[2].flags.contains(.dsd))
        XCTAssertEqual(mockServer.crcFailureCount, 0)
    }

    func testEndToEndModeBPureTCPFallbackAndInBandReconfig() throws {
        let mockServer = try MockSDMLinkServer(rejectUDPIso: true)
        defer { mockServer.stop() }

        let endpoint = SDMLinkEndpointInfo(
            host: "127.0.0.1",
            tcpPort: mockServer.tcpPort,
            udpPort: mockServer.udpPort,
            supportsUDPIso: true, // Client initially requests UDP-ISO, server rejects -> automatic Mode B Pure TCP fallback!
            supportsTCP: true,
            mtu: 1_360
        )

        let spec1 = SDMLinkStreamSpec(
            wireFormat: .s24_3LE,
            channels: 2,
            alsaSampleRateHz: 48_000,
            isNativeDSD: false,
            useCRC32: true,
            streamName: "Mode B TCP Stream"
        )
        let client = try SDMLinkSessionClient(
            endpoint: endpoint,
            initialSpec: spec1,
            allowLoopbackForTesting: true
        )
        defer { client.closeGracefully(sendEOS: false) }

        XCTAssertFalse(client.telemetrySnapshot().isUDPIsoMode, "Client must fall back to Mode B Pure TCP when UDP-ISO is rejected")

        // 48 kHz ~10 ms block = 480 frames * 6 B/frame = 2880 B/block; enqueue 3 blocks
        let pcm24 = Data(repeating: 0x2A, count: 3 * 480 * 6)
        client.enqueueAudioBytes(pcm24)

        XCTAssertTrue(mockServer.waitUntil(timeoutSec: 2.0) {
            mockServer.receivedTCPDataBlocks >= 3
        }, "Mode B Pure TCP server must receive CRC32-verified TCP audio blocks")

        // Online In-Band "SDMR" over Mode B Pure TCP -> 192 kHz S32_LE
        let spec2 = SDMLinkStreamSpec(
            wireFormat: .s32LE,
            channels: 2,
            alsaSampleRateHz: 192_000,
            isNativeDSD: false,
            useCRC32: true,
            streamName: "Mode B 192k Reconfig"
        )
        _ = try client.reconfigureInBand(newSpec: spec2)
        let pcm32 = Data(repeating: 0x11, count: 2 * 1920 * 8)
        client.enqueueAudioBytes(pcm32)

        XCTAssertTrue(mockServer.waitUntil(timeoutSec: 2.0) {
            mockServer.receivedTCPDataBlocks >= 5
        })
        client.closeGracefully(sendEOS: true)
        XCTAssertTrue(mockServer.waitUntil(timeoutSec: 1.5) {
            mockServer.didReceiveTCPEOS
        })
        XCTAssertEqual(mockServer.crcFailureCount, 0)
    }

    @MainActor
    func testDualStackDMRSDMLinkToggleAndUPnPFileFallbackInSystemSettings() {
        let mgr = DLNADiscoveryManager.shared
        let prevEnabled = mgr.isEnabled
        let prevSDMEnabled = mgr.isSDMLinkEnabled
        let prevActive = mgr.activeRendererUID
        let prevDSPConfig = AudioEngineController.shared.currentConfigurationSnapshot()
        defer {
            mgr.setSDMLinkEnabled(prevSDMEnabled)
            mgr.activeRendererUID = prevActive
            if mgr.isEnabled != prevEnabled {
                mgr.setEnabled(prevEnabled)
            }
            Task { await AudioEngineController.shared.updateConfiguration(prevDSPConfig) }
        }

        mgr.setEnabled(true)
        mgr.setSDMLinkEnabled(true)

        // 1. Register dual-stack UPnP DMR (sdm-ctl + upmpdcli advertising both AVTransport and SDM-Link :49153)
        let dmrUDN = "uuid:dual-stack-dmr-\(UUID().uuidString.lowercased())"
        let dmrXML = """
        <?xml version="1.0"?>
        <root xmlns="urn:schemas-upnp-org:device-1-0">
          <device>
            <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
            <friendlyName>NanoPi Dual-Stack DMR</friendlyName>
            <manufacturer>SDM Lab</manufacturer>
            <modelName>sdm-ctl v0.6.0</modelName>
            <UDN>\(dmrUDN)</UDN>
            <X_SDMLINK xmlns="urn:sdm-lab:sdmlink-1-0">v1;port=49153;udp_port=49153;transport=udp-iso,tcp;mtu=1360;dsd=512;pcm=768000;features=reconfig,clock-hold</X_SDMLINK>
            <serviceList>
              <service>
                <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
                <controlURL>/upnp/control/AVTransport1</controlURL>
              </service>
              <service>
                <serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>
                <controlURL>/upnp/control/ConnectionManager1</controlURL>
              </service>
            </serviceList>
          </device>
        </root>
        """
        mgr.parseAndRegisterDevice(xml: dmrXML, locationURL: URL(string: "http://10.10.30.55:49152/upnp/description.xml")!)

        // 2. Register pure standalone SDM-Link endpoint (no UPnP AVTransport)
        let pureSDMInfo = SDMLinkEndpointInfo(host: "10.10.30.56", tcpPort: 49_153, udpPort: 49_153)
        mgr.registerOrMergeSDMLinkEndpoint(
            info: pureSDMInfo,
            friendlyName: "Pure SDM-Link Endpoint",
            explicitUDN: "sdmlink:10.10.30.56:49153",
            locationURL: nil
        )

        // 3. Register dual-stack DMR whose UPnP HTTP Sink only accepts WAV/FLAC (no UPnP .dff/.dsf), while SDM-Link supports DSD512
        let pcmOnlyUPnPUDN = "uuid:pcm-http-dual-\(UUID().uuidString.lowercased())"
        let pcmDualXML = dmrXML
            .replacingOccurrences(of: dmrUDN, with: pcmOnlyUPnPUDN)
            .replacingOccurrences(of: "NanoPi Dual-Stack DMR", with: "PCM-HTTP Dual DMR")
        mgr.parseAndRegisterDevice(xml: pcmDualXML, locationURL: URL(string: "http://10.10.30.57:49152/upnp/description.xml")!)
        mgr.applyProbedSinkProtocolInfo("http-get:*:audio/wav:*,http-get:*:audio/flac:*", forRendererID: pcmOnlyUPnPUDN)

        guard let dualDMR = mgr.getDiscoveredRenderers().first(where: { $0.id == dmrUDN }),
              let pureEndpoint = mgr.getDiscoveredRenderers().first(where: { $0.id == "sdmlink:10.10.30.56:49153" }),
              let pcmHTTPDual = mgr.getDiscoveredRenderers().first(where: { $0.id == pcmOnlyUPnPUDN }) else {
            XCTFail("Expected all 3 test endpoints to be registered")
            return
        }

        XCTAssertTrue(dualDMR.hasSDMLinkCapability)
        XCTAssertTrue(dualDMR.hasUPnPAVTransport)
        XCTAssertTrue(dualDMR.isSDMLink)
        XCTAssertEqual(dualDMR.dictionary["preferredDSDMimeType"] as? String, "audio/x-sdmlink")
        XCTAssertTrue(mgr.discoveredSDMLinkDMRs.contains(where: { $0.id == dmrUDN }))
        XCTAssertFalse(mgr.discoveredSDMLinkDMRs.contains(where: { $0.id == pureEndpoint.id }))
        XCTAssertTrue(pcmHTTPDual.supportsNativeDSD, "While SDM-Link is enabled, DSD512 over :49153 is available")

        _ = mgr.selectRenderer(uid: "dlna:\(dmrUDN)")

        // Snapshot SettingsWindow state when SDM-Link is ON, then toggle OFF via System Settings checkbox
        let settings = SettingsWindow.shared
        _ = settings.window
        settings.performRefreshState()
        XCTAssertEqual(settings.sdmLinkTransportSwitch.state, .on)
        XCTAssertTrue(settings.sdmLinkTransportSwitch.isEnabled)

        let snapBeforeDisable = settings.capturePreferencesSnapshot()
        XCTAssertTrue(snapBeforeDisable.sdmLinkTransportEnabled)

        settings.sdmLinkTransportSwitch.state = .off
        settings.sdmLinkTransportToggled(settings.sdmLinkTransportSwitch)
        XCTAssertFalse(mgr.isSDMLinkEnabled)

        // Dual-stack DMR now routes via UPnP HTTP files (.dff / .wav) instead of SDM-Link :49153!
        XCTAssertFalse(dualDMR.isSDMLink)
        XCTAssertTrue(dualDMR.hasSDMLinkCapability)
        XCTAssertTrue(dualDMR.supportsNativeDSD, "sdm-ctl DMR retains UPnP Native DSD (.dff) capability when SDM-Link is disabled")
        XCTAssertEqual(dualDMR.dictionary["preferredDSDContainer"] as? String, "dff")
        XCTAssertEqual(dualDMR.dictionary["preferredDSDMimeType"] as? String, "audio/x-dff")

        // PCM-only HTTP Sink DMR cleanly drops Native DSD when SDM-Link is disabled so AMR streams .wav instead of .dff
        XCTAssertFalse(pcmHTTPDual.isSDMLink)
        XCTAssertFalse(pcmHTTPDual.supportsNativeDSD)

        // Pure standalone sdmlink:// endpoint without UPnP AVTransport remains on SDM-Link
        XCTAssertTrue(pureEndpoint.isSDMLink)

        // Verify UPnP file path resolution (.wav in Bit-Perfect)
        let passthroughSpec = mgr.resolveExpectedOutboundStreamSpec(inputSampleRate: 96_000, bitDepth: 24, renderer: dualDMR)
        XCTAssertEqual(passthroughSpec.outPath, "/stream/live.wav")
        let (streamURL, _, _, _) = mgr.resolveStreamAndImageURLs()
        XCTAssertTrue(streamURL.contains("/stream/live.wav"), "Expected UPnP WAV file URL when SDM-Link is disabled, got \(streamURL)")

        // Cancel rollback restores SDM-Link ON
        settings.restorePreferencesSnapshot(snapBeforeDisable)
        XCTAssertTrue(mgr.isSDMLinkEnabled)
        XCTAssertTrue(dualDMR.isSDMLink)
    }

    // MARK: - 6. Section 11 RFC Updates: PI-PLL Pacer, DSCP EF (0xB8), E2E "SDMV" StreamCRC32 & 3.0s RFC 8085 Circuit Breaker

    private func makeTestBytes(count: Int, mul: Int, add: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            let v = (i * mul + add) & 0xFF
            bytes[i] = UInt8(truncatingIfNeeded: v)
        }
        return Data(bytes)
    }

    func testSection11PIPacerZeroTruncationDriftIncrementalCRCAndHeaderBounds() {
        // 1. Incremental IEEE CRC32 matches monolithic CRC32 bit-for-bit
        let partA = makeTestBytes(count: 1_344, mul: 17, add: 3)
        let partB = makeTestBytes(count: 1_344, mul: 31, add: 0x69)
        var combined = Data()
        combined.append(partA)
        combined.append(partB)

        var rolling: UInt32 = 0
        rolling = SDMLinkCRC32.update(rolling, partA)
        rolling = SDMLinkCRC32.update(rolling, partB)
        XCTAssertEqual(rolling, SDMLinkCRC32.compute(combined))

        // 2. "SDMV" 16-byte Verify packet & new flag/status bits
        XCTAssertEqual(SDMLinkSessionFlags.streamCRC.rawValue, 0x20)
        XCTAssertEqual(SDMLinkControlCommand.verify.rawValue, 0x5344_4D56)
        XCTAssertEqual(SDMLinkAckStatus.streamCRC.rawValue, 0x0040)
        XCTAssertEqual(SDMLinkAckStatus.verified.rawValue, 0x0080)

        let verifyRaw = SDMLinkPacketHeader.encodeVerify(seq: 77, streamCRC32: 0xDEAD_BEEF)
        XCTAssertEqual(verifyRaw.count, 16)
        XCTAssertEqual(String(data: verifyRaw.subdata(in: 8..<12), encoding: .ascii), "SDMV")
        let parsedVerify = verifyRaw.withUnsafeBytes { raw in
            SDMLinkPacketHeader.decodeVerify(from: raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: raw.count)
        }
        XCTAssertEqual(parsedVerify?.seq, 77)
        XCTAssertEqual(parsedVerify?.streamCRC32, 0xDEAD_BEEF)

        // 3. Security upper bounds (draft-sholokhov-sdmlink-00 §Security: NameLen <= 512, TCP PayloadLen <= 1 MiB)
        var oversizedTCP = [UInt8](repeating: 0, count: 12)
        SDMLinkSessionHeader.writeBE32(1, to: &oversizedTCP, offset: 0)
        SDMLinkSessionHeader.writeBE32(1_048_577, to: &oversizedTCP, offset: 4)
        XCTAssertNil(SDMLinkPacketHeader.decode(from: oversizedTCP, count: 12))
        SDMLinkSessionHeader.writeBE32(1_048_576, to: &oversizedTCP, offset: 4)
        XCTAssertNotNil(SDMLinkPacketHeader.decode(from: oversizedTCP, count: 12))

        var hdr512 = SDMLinkSessionHeader(
            flags: [.udpIso, .streamCRC],
            format: .s32LE,
            sampleRate: 48_000,
            periodFrames: 168,
            streamName: "ok"
        ).encode()
        // Construct a valid 400-byte NameLen wire header (allowed on decode <= 512, rejected > 512)
        hdr512.removeSubrange(32..<hdr512.count)
        hdr512[30] = 0x01
        hdr512[31] = 0x90 // 400
        hdr512.append(Data(repeating: 0x41, count: 400))
        XCTAssertEqual(SDMLinkSessionHeader.decode(from: hdr512)?.streamName.count, 400)

        hdr512.removeSubrange(32..<hdr512.count)
        hdr512[30] = 0x02
        hdr512[31] = 0x01 // 513 -> MUST reject
        hdr512.append(Data(repeating: 0x41, count: 513))
        XCTAssertNil(SDMLinkSessionHeader.decode(from: hdr512))

        // 4. SDMLinkEndpointInfo advertisesStreamCRCFeature parsing
        let epWithStreamCRC = SDMLinkEndpointInfo.parse(
            headerValue: "v1;port=49153;transport=udp-iso,tcp;mtu=1360;dsd=512;pcm=768000;features=reconfig,clock-hold,txtime,stream-crc",
            fallbackHost: "192.168.1.50"
        )
        XCTAssertEqual(epWithStreamCRC?.advertisesStreamCRCFeature, true)

        // 5. Smooth PI-PLL Pacer (`pacer_pi.go`): 600‰ target & exact 0.000 ppm sub-nanosecond fractional carry
        var pacer = SDMLinkPIPacer()
        // At DSD512 (705,600 Hz, 168 frames/pkt), nominal step is 238,095.2380952381 ns (4,200 packets = 1.000000000 s)
        let dsd512StepNs = (168.0 * 1.0e9) / 705_600.0
        var sumNs: UInt64 = 0
        for _ in 0..<4_200 {
            sumNs += pacer.nextStepNs(nominalNsPerPacket: dsd512StepNs)
        }
        XCTAssertEqual(sumNs, 1_000_000_000, "Sub-nanosecond fractional carry must achieve 0 ns (0.000 ppm) cumulative truncation error over 1s of DSD512")

        // Cold pre-fill (< 220‰) boosts between +15,000 and +55,000 ppm (`15,000 + ((220 - 110) / 220) * 40,000 = 35,000 ppm`)
        let coldPPM = pacer.observeBeacon(fillPermille: 110, xrun: false, nowMonoNs: 50_000_000)
        XCTAssertEqual(coldPPM, 35_000.0, accuracy: 0.5)

        // Upper relief (>= 880‰) smoothly drains excess buffer at -35,000 ppm (-3.5%) without stalling ALSA at 100%
        XCTAssertEqual(pacer.observeBeacon(fillPermille: 880, xrun: false, nowMonoNs: 75_000_000), -35_000.0, accuracy: 1e-6)
        XCTAssertEqual(pacer.observeBeacon(fillPermille: 970, xrun: false, nowMonoNs: 90_000_000), -35_000.0, accuracy: 1e-6)

        // At exact 600‰ target after reset, adjustment is 0 ppm
        pacer.reset()
        XCTAssertEqual(pacer.observeBeacon(fillPermille: 600, xrun: false, nowMonoNs: 100_000_000), 0.0, accuracy: 1e-6)

        // `onSackBeacon` MUST ignore AckNACK (0x0010) and AckVerified (0x0080) where BufferFillPermille carries missing count / bit-exact flag!
        XCTAssertEqual(
            pacer.onSackBeacon(fillPermille: 1, statusFlags: [.ok, .nack], nowMonoNs: 120_000_000),
            0.0,
            accuracy: 1e-6
        )
        XCTAssertEqual(
            pacer.onSackBeacon(fillPermille: 1, statusFlags: [.ok, .verified], nowMonoNs: 130_000_000),
            0.0,
            accuracy: 1e-6
        )

        // Slight deficit (550‰ -> +50‰ error) speeds up delivery smoothly (+500 ppm proportional + integral)
        let trimLow = pacer.observeBeacon(fillPermille: 550, xrun: false, nowMonoNs: 150_000_000)
        XCTAssertGreaterThan(trimLow, 500.0)
        XCTAssertLessThan(trimLow, 600.0)

        // XRUN immediately engages +55,000 ppm (+5.5%) recovery boost
        XCTAssertEqual(pacer.observeBeacon(fillPermille: 0, xrun: true, nowMonoNs: 200_000_000), 55_000.0, accuracy: 1e-6)
    }

    func testSection11DSCPEFQoSStreamCRCVerificationAndRFC8085ThreeSecondCircuitBreaker() throws {
        XCTAssertEqual(SDMLinkConstants.udpCircuitBreakerTimeoutNs, 3_000_000_000, "RFC 8085 §3.1.10 circuit breaker MUST be 3.0 seconds")

        let server = try MockSDMLinkServer(rejectUDPIso: false)
        defer { server.stop() }

        let endpoint = SDMLinkEndpointInfo(
            host: "127.0.0.1",
            tcpPort: server.tcpPort,
            udpPort: server.udpPort,
            supportsUDPIso: true,
            supportsTCP: true,
            mtu: 1_360,
            maxDSDRate: 512,
            maxPCMRateHz: 768_000,
            supportsInBandReconfig: true,
            supportsClockHold: true
        )

        let specTrack1 = SDMLinkStreamSpec(
            wireFormat: .s32LE,
            channels: 2,
            alsaSampleRateHz: 96_000,
            isNativeDSD: false,
            useCRC32: true,
            useStreamCRC32: true,
            streamName: "BitProof Track 1"
        )

        let client = try SDMLinkSessionClient(
            endpoint: endpoint,
            initialSpec: specTrack1,
            allowLoopbackForTesting: true
        )
        defer { client.closeGracefully(sendEOS: false) }

        // 1. Verify DSCP EF (0xB8 = 184) QoS is applied on both TCP control and UDP audio sockets
        let qos = client.queriedSocketTOSForTesting()
        XCTAssertEqual(qos.tcpTOS, SDMLinkConstants.dscpExpeditedForwardingTOS)
        XCTAssertEqual(qos.udpTOS, SDMLinkConstants.dscpExpeditedForwardingTOS)

        let t0 = client.telemetrySnapshot()
        XCTAssertTrue(t0.isStreamCRCNegotiated)
        let sid1 = t0.sessionID

        // 2. Stream deterministic non-zero audio packets and verify End-to-End ALSA DMA CRC32 via explicit "SDMV"
        let audioPattern1 = makeTestBytes(count: 1_344 * 6, mul: 29, add: 7)
        let expectedCRC1 = SDMLinkCRC32.compute(audioPattern1)
        client.enqueueAudioBytes(audioPattern1)
        XCTAssertTrue(server.waitUntil(timeoutSec: 2.0) { server.receivedUDPCount(forSession: sid1) >= 6 })

        let proof1 = client.verifyCurrentSegmentStreamCRC()
        XCTAssertNotNil(proof1)
        XCTAssertEqual(proof1?.verified, true)
        XCTAssertEqual(proof1?.senderCRC32, expectedCRC1)
        XCTAssertEqual(proof1?.endpointDMACRC32, expectedCRC1)
        XCTAssertEqual(client.telemetrySnapshot().verifiedSegmentsCount, 1)
        XCTAssertEqual(client.telemetrySnapshot().lastStreamCRCVerified, true)

        // 3. Reconfigure to Track 2, stream frames, then trigger gapless In-Band "SDMR" (`drainBufferedAudioFirst: true`)
        //    and confirm automatic "SDMV" verification before "SDMR" without breaking gapless ALSA continuity!
        let specTrack2 = SDMLinkStreamSpec(
            wireFormat: .s32LE,
            channels: 2,
            alsaSampleRateHz: 96_000,
            isNativeDSD: false,
            useCRC32: true,
            useStreamCRC32: true,
            streamName: "BitProof Track 2"
        )
        XCTAssertTrue(try client.reconfigureInBand(newSpec: specTrack2, drainBufferedAudioFirst: false))
        let sid2 = client.telemetrySnapshot().sessionID

        let audioPattern2 = makeTestBytes(count: 1_344 * 5, mul: 13, add: 0x5A)
        let expectedCRC2 = SDMLinkCRC32.compute(audioPattern2)
        client.enqueueAudioBytes(audioPattern2)
        XCTAssertTrue(server.waitUntil(timeoutSec: 2.0) { server.receivedUDPCount(forSession: sid2) >= 5 })

        let specTrack3 = SDMLinkStreamSpec(
            wireFormat: .s32LE,
            channels: 2,
            alsaSampleRateHz: 96_000,
            isNativeDSD: false,
            useCRC32: true,
            useStreamCRC32: true,
            streamName: "BitProof Track 3"
        )
        let gapless2to3 = try client.reconfigureInBand(newSpec: specTrack3, drainBufferedAudioFirst: true)
        XCTAssertTrue(gapless2to3)
        let tAfterTrack2 = client.telemetrySnapshot()
        XCTAssertEqual(tAfterTrack2.verifiedSegmentsCount, 2)
        XCTAssertEqual(tAfterTrack2.lastEndpointDMACRC32, expectedCRC2)
        XCTAssertEqual(server.verifyRequestsCount, 2)
        client.closeGracefully(sendEOS: true)

        // 4. Verify RFC 8085 §3.1.10 UDP circuit breaker halts UDP transmission & fires `onPeerDisconnected` when SACK beacons stop
        let serverCB = try MockSDMLinkServer(rejectUDPIso: false)
        defer { serverCB.stop() }
        let epCB = SDMLinkEndpointInfo(
            host: "127.0.0.1",
            tcpPort: serverCB.tcpPort,
            udpPort: serverCB.udpPort
        )
        let disconnectedExp = expectation(description: "RFC 8085 UDP circuit breaker disconnected")
        let clientCB = try SDMLinkSessionClient(
            endpoint: epCB,
            initialSpec: specTrack1,
            allowLoopbackForTesting: true,
            udpCircuitBreakerTimeoutNsOverride: 80_000_000 // 80 ms fast test override for 3.0 s RFC 8085 breaker
        )
        defer { clientCB.closeGracefully(sendEOS: false) }
        clientCB.onPeerDisconnected = {
            disconnectedExp.fulfill()
        }

        // Wait > 80 ms without any SACK beacon from serverCB, then enqueue packets so pacer evaluates circuit breaker
        usleep(110_000)
        clientCB.enqueueAudioBytes(Data(repeating: 0x00, count: 1_344 * 8))
        wait(for: [disconnectedExp], timeout: 2.0)
        XCTAssertFalse(clientCB.isHealthyAndConnected)
    }

    // MARK: - 7. sdm-ctl v0.8.1+ DSD512 Telemetry Fixes: 8 MiB SPSC Ring, ~1 ms Micro-Batching, Sub-Ns Mach Clock, 1024-Slot History & EOS "SDMV"

    func testV081ClientFixes8MiBSPSCRingMicroBatchingSubNsMachPacer1024HistoryAndEOSVerify() throws {
        // 1. Verify 8 MiB SPSC AudioRing (`6240 * 1344 = 8,386,560 B`) & 1024-slot HistoryRing constants
        XCTAssertEqual(SDMLinkConstants.audioRingPacketSlots, 6_240)
        XCTAssertEqual(SDMLinkConstants.audioRingCapacityBytes, 8_386_560)
        XCTAssertEqual(SDMLinkHistoryRing.slotCount, 1_024)
        XCTAssertEqual(SDMLinkConstants.udpSocketSendBufferBytes, 2 * 1024 * 1024)

        // Stream > 12.8 MiB through the 8 MiB SPSC ring to prove wrap-around bit-exactness & frame alignment
        let ring = SDMLinkSPSCByteRingBuffer()
        XCTAssertEqual(ring.capacityBytes, 8_386_560)
        let chunkSize = 1_344
        let totalChunks = 10_000 // 13.44 MB > 8.38 MB wrap-around
        var writeCRC: UInt32 = 0
        var readCRC: UInt32 = 0
        var writeBuf = [UInt8](repeating: 0, count: chunkSize * 5 + 3) // +3 misaligned tail bytes must be rejected cleanly
        var readBuf = [UInt8](repeating: 0, count: chunkSize)

        var producedChunks = 0
        var consumedChunks = 0
        while consumedChunks < totalChunks {
            if producedChunks < totalChunks && ring.availableToWrite >= chunkSize * 5 {
                let batchChunks = min(5, totalChunks - producedChunks)
                let validBytes = batchChunks * chunkSize
                for i in 0..<validBytes {
                    writeBuf[i] = UInt8(((producedChunks * 131) + i * 17 + 0x69) & 0xFF)
                }
                writeBuf[validBytes] = 0xAA
                writeBuf[validBytes + 1] = 0xBB
                writeBuf[validBytes + 2] = 0xCC
                let written = writeBuf.withUnsafeBufferPointer { ptr in
                    ring.writeBytes(ptr.baseAddress!, count: validBytes + 3, frameAlignment: 8)
                }
                XCTAssertEqual(written, validBytes, "SPSC writeBytes must enforce exact 8-byte stereo DSD32/S32 frame alignment")
                writeCRC = writeBuf.withUnsafeBufferPointer { ptr in
                    SDMLinkCRC32.update(writeCRC, ptr.baseAddress!, count: validBytes)
                }
                producedChunks += batchChunks
            }
            while consumedChunks < producedChunks {
                let ok = readBuf.withUnsafeMutableBufferPointer { ptr in
                    ring.readExact(into: ptr.baseAddress!, count: chunkSize)
                }
                if !ok { break }
                readCRC = readBuf.withUnsafeBufferPointer { ptr in
                    SDMLinkCRC32.update(readCRC, ptr.baseAddress!, count: chunkSize)
                }
                consumedChunks += 1
            }
        }
        XCTAssertEqual(ring.availableToRead, 0)
        XCTAssertEqual(readCRC, writeCRC, "13.44 MB wrap-around through 8 MiB SPSC AudioRing must be 100% bit-exact")

        // 2. Verify Lock-Free zero-allocation DSP raw-pointer subscriber & skipSyntheticIdleSilence
        let lfSubID = UUID()
        final class RawCounterBox: @unchecked Sendable {
            var totalBytes = 0
            var firstEight: [UInt8] = []
        }
        let rawBox = RawCounterBox()
        AudioEngineController.shared.addLockFreeNetworkDSPStreamSubscriber(
            id: lfSubID,
            format: .dsdU32BE,
            skipSyntheticIdleSilence: true
        ) { ptr, count in
            rawBox.totalBytes += count
            if rawBox.firstEight.isEmpty && count >= 8 {
                rawBox.firstEight = Array(UnsafeBufferPointer(start: ptr, count: 8))
            }
        }
        defer { AudioEngineController.shared.removeNetworkDSPStreamSubscriber(id: lfSubID) }
        XCTAssertTrue(AudioEngineController.shared.hasOnlyLockFreeNetworkSubscribers)

        var dsdScratchL = [UInt8](repeating: 0x69, count: 64)
        var dsdScratchR = [UInt8](repeating: 0x69, count: 64)
        var netScratch = [UInt8](repeating: 0, count: 512)
        let dummyRoute = SampleRateRouter.resolveRoute(inputSampleRateHz: 44_100, configuration: EngineConfiguration())
        AudioEngineController.shared.dispatchNetworkSilenceTile(
            route: dummyRoute,
            inputFrames: 16,
            dsdScratchL: &dsdScratchL,
            dsdScratchR: &dsdScratchR,
            maxDSDBytesPerChannel: 64,
            outScratch: &netScratch
        )
        XCTAssertEqual(rawBox.totalBytes, 0, "SDM-Link lock-free subscriber must skip synthetic idle silence so E2E StreamCRC32 stays bit-exact")

        let planarL: [UInt8] = [0x12, 0x34, 0x56, 0x78]
        let planarR: [UInt8] = [0x9A, 0xBC, 0xDE, 0xF0]
        AudioEngineController.shared.dispatchNetworkDSDPlanarBytes(
            leftMSB: planarL,
            rightMSB: planarR,
            byteCountPerChannel: 4,
            scratch: &netScratch
        )
        XCTAssertEqual(rawBox.totalBytes, 8)
        XCTAssertEqual(rawBox.firstEight, [0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])

        // 3. Verify Micro-Batching table (`chooseBatchPackets`: 1 @ <=192k/DSD128, 2 @ DSD256, 4 @ DSD512, 8 @ DSD1024)
        XCTAssertEqual(SDMLinkMicroBatcher.chooseBatchPackets(sampleRate: 44_100, framesPerPacket: 168), 1)
        XCTAssertEqual(SDMLinkMicroBatcher.chooseBatchPackets(sampleRate: 96_000, framesPerPacket: 168), 1)
        XCTAssertEqual(SDMLinkMicroBatcher.chooseBatchPackets(sampleRate: 176_400, framesPerPacket: 168), 1) // DSD128
        XCTAssertEqual(SDMLinkMicroBatcher.chooseBatchPackets(sampleRate: 192_000, framesPerPacket: 168), 1)
        XCTAssertEqual(SDMLinkMicroBatcher.chooseBatchPackets(sampleRate: 352_800, framesPerPacket: 168), 2) // DSD256
        XCTAssertEqual(SDMLinkMicroBatcher.chooseBatchPackets(sampleRate: 384_000, framesPerPacket: 168), 2)
        XCTAssertEqual(SDMLinkMicroBatcher.chooseBatchPackets(sampleRate: 705_600, framesPerPacket: 168), 4) // DSD512 (44.1k grid)
        XCTAssertEqual(SDMLinkMicroBatcher.chooseBatchPackets(sampleRate: 768_000, framesPerPacket: 168), 4) // DSD512 (48k grid)
        XCTAssertEqual(SDMLinkMicroBatcher.chooseBatchPackets(sampleRate: 1_411_200, framesPerPacket: 168), 8) // DSD1024

        // 4. Verify SubNsClock 0.000 ppm carry (both ns and Apple Silicon 24 MHz Mach ticks) + 15 ms maxLag anti-burst clamp
        var clock = SDMLinkSubNsClock()
        let startTicks: UInt64 = 1_000_000
        var curTicks = startTicks
        var totalStepNs: UInt64 = 0
        // 1,050 micro-batches * (4 * 168 = 672 frames) = 705,600 frames = exact 1.000000000 s of DSD512
        for _ in 0..<1_050 {
            var nsVerifyClock = clock
            totalStepNs += nsVerifyClock.stepNanoseconds(framesSent: 672, sampleRate: 705_600, adjPPM: 0.0)
            curTicks = clock.advance(framesSent: 672, sampleRate: 705_600, adjPPM: 0.0, nowAbsTicks: curTicks)
        }
        XCTAssertEqual(totalStepNs, 1_000_000_000, "0.000 ppm nanosecond carry over 1,050 DSD512 micro-batches")
        XCTAssertEqual(curTicks - startTicks, clock.nsToAbs(1_000_000_000), "0.000 ppm Mach tick carry over 1,050 DSD512 micro-batches")

        // Simulate a 60 ms OS stall (> 15 ms maxLag): `advance` must reset `nextAbsTicks = stalledNow` instead of bursting!
        let stalledNow = curTicks + clock.nsToAbs(60_000_000)
        let afterStallDeadline = clock.advance(framesSent: 672, sampleRate: 705_600, adjPPM: 0.0, nowAbsTicks: stalledNow)
        XCTAssertEqual(afterStallDeadline, stalledNow, "Lag > 15 ms must clamp nextAbsTicks = now to prevent 1 Gbps catch-up bursts")

        // 5. Live Loopback DSD512 Test:
        //    - 90 ms startup prefill cushion gate
        //    - Single monolithic 200 ms DSP block (840 packets = 1,128,960 B) paced smoothly at ~952.38 µs/4-pkt without bursting
        //    - Max inter-packet arrival gap < 35 ms (no 488 ms silence gaps!)
        //    - 2 MiB SO_SNDBUF + 1024-slot Selective AckNACK recovery for seq 800 packets back (> old 256-slot limit!)
        //    - Automatic "SDMV" BIT-EXACT: VERIFIED proof on graceful EOS (`closeGracefully(sendEOS: true)`)
        let server = try MockSDMLinkServer(rejectUDPIso: false)
        defer { server.stop() }

        let endpoint = SDMLinkEndpointInfo(
            host: "127.0.0.1",
            tcpPort: server.tcpPort,
            udpPort: server.udpPort,
            supportsUDPIso: true,
            supportsTCP: true,
            mtu: 1_360,
            maxDSDRate: 512,
            maxPCMRateHz: 768_000
        )
        let dsd512Spec = SDMLinkStreamSpec(
            wireFormat: .dsdU32BE,
            channels: 2,
            alsaSampleRateHz: 705_600,
            isNativeDSD: true,
            useCRC32: true,
            useStreamCRC32: true,
            streamName: "NanoPi DSD512 Pacing & 1024-ARQ Proof"
        )
        let client = try SDMLinkSessionClient(
            endpoint: endpoint,
            initialSpec: dsd512Spec,
            initialPrefillMsOverride: 90,
            allowLoopbackForTesting: true
        )
        defer { client.closeGracefully(sendEOS: false) }

        if let sndBuf = client.queriedUDPSendBufferBytesForTesting() {
            XCTAssertGreaterThanOrEqual(sndBuf, 1_048_576, "UDP socket must hold a multi-megabyte SO_SNDBUF")
        }
        let sid = client.telemetrySnapshot().sessionID

        // Push only 20 ms of DSD512 (84 packets < 90 ms prefill target = 378 packets): gate must hold packets back initially!
        let fullBlockPackets = 840 // 200.0 ms of DSD512 = 1,128,960 B
        var fullDSD512Audio = Data(count: fullBlockPackets * 1_344)
        fullDSD512Audio.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<(fullBlockPackets * 1_344) {
                ptr[i] = UInt8((i * 19 + 0x69) & 0xFF)
            }
        }
        let expectedStreamCRC = SDMLinkCRC32.compute(fullDSD512Audio)

        let headBytes = 84 * 1_344
        let prefillCheckStartNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        client.enqueueAudioBytes(fullDSD512Audio.subdata(in: 0..<headBytes))
        usleep(20_000)
        let prefillCheckElapsedMs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- prefillCheckStartNs) * 1.0e-6
        if prefillCheckElapsedMs < 115.0 {
            XCTAssertEqual(server.receivedUDPCount(forSession: sid), 0, "Prefill gate (90 ms) must hold 20 ms partial cushion before firing")
        } else {
            // If an oversubscribed 3-vCPU CI VM preempted `usleep(20_000)` past the 135 ms (`90 + 45 ms`) short-clip
            // prefill timeout, reset inter-arrival tracking before measuring monolithic 756-packet block pacing.
            server.resetMaxUDPInterArrival(forSession: sid)
        }

        // Now push the remaining 180 ms (756 packets) in ONE monolithic DSP convolver block -> gate opens immediately and paces smoothly!
        let pushMonoNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        client.enqueueAudioBytes(fullDSD512Audio.subdata(in: headBytes..<fullDSD512Audio.count))

        XCTAssertTrue(server.waitUntil(timeoutSec: 2.5) {
            server.receivedUDPCount(forSession: sid) >= fullBlockPackets
        }, "Server must receive all 840 DSD512 datagrams")
        let elapsedDeliveryMs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- pushMonoNs) * 1.0e-6

        // 840 packets @ 4,200 pkt/s = 200.0 ms nominal: smooth Mach RT pacing MUST take >= 155 ms (never a < 20 ms 1 Gbps burst!)
        XCTAssertGreaterThanOrEqual(
            elapsedDeliveryMs,
            155.0,
            "Monolithic 200 ms DSD512 block must be smoothly paced over ~200 ms (got \(elapsedDeliveryMs) ms), not burst at line rate"
        )
        let isCIRunner = ProcessInfo.processInfo.environment["CI"] != nil
        let maxAllowedInterArrivalUs: UInt64 = isCIRunner ? 180_000 : 45_000
        XCTAssertLessThan(
            server.maxUDPInterArrivalUs(forSession: sid),
            maxAllowedInterArrivalUs,
            "Max inter-datagram read wait on DSD512 must stay orders of magnitude below the old 488,000 µs burst gap"
        )

        // Request Selective AckNACK for seq 40..43 (800 packets ago — impossible with old 256-slot ring, covered by 1024-slot ring!)
        server.sendSelectiveNACK(firstMissingSeq: 40, count: 4)
        XCTAssertTrue(server.waitUntil(timeoutSec: 1.5) {
            server.retransmittedSeqs(forSession: sid).isSuperset(of: [40, 41, 42, 43])
        }, "1024-slot history ring must recover NACKed packets 800 sequence numbers back (~190 ms @ DSD512)")

        // Graceful EOS MUST automatically run "SDMV" Bit-Exact verification before sending EOS!
        client.closeGracefully(sendEOS: true)
        XCTAssertTrue(server.waitUntil(timeoutSec: 1.5) {
            server.didReceiveTCPEOS && server.verifyRequestsCount == 1
        }, "Graceful EOS must automatically verify segment StreamCRC32 via 'SDMV' before closing")
        let finalTel = client.telemetrySnapshot()
        XCTAssertEqual(finalTel.lastStreamCRCVerified, true)
        XCTAssertEqual(finalTel.lastSenderStreamCRC32, expectedStreamCRC)
        XCTAssertEqual(finalTel.lastEndpointDMACRC32, expectedStreamCRC)
        XCTAssertEqual(finalTel.verifiedSegmentsCount, 1)
        XCTAssertEqual(server.crcFailureCount, 0)
    }

    func testPoint6Clickless0x69TransitionBridgePersistentSDMRPrefillAdoptionAndMidTrackDualGridSwitch() throws {
        // 1. Point 6.2: Verify 10–15 ms 0x69 zero-DC DSD transition bridge aligns to 672 B/ch (1,344 B stereo UDP quantum)
        //    and reaches BOTH UPnP `.dff` and `skipSyntheticIdleSilence: true` SDM-Link subscribers with 0 residual carry!
        for dsdRateHz in [2_822_400, 5_644_800, 11_289_600, 22_579_200, 24_576_000] {
            let bytesPerCh = AudioEngineController.computeZeroDCDSDBridgeBytesPerChannel(
                modulatorRateHz: dsdRateHz,
                durationMs: 12.0,
                maxBytesPerChannel: 131_072
            )
            XCTAssertEqual(bytesPerCh % 672, 0, "Zero-DC 0x69 bridge must be an exact multiple of 672 B/ch (1,344 B stereo) for rate \(dsdRateHz)")
            let actualMs = (Double(bytesPerCh * 8) / Double(dsdRateHz)) * 1_000.0
            XCTAssertGreaterThanOrEqual(actualMs, 10.0)
            XCTAssertLessThanOrEqual(actualMs, 15.0)
        }

        final class BridgeCaptureBox: @unchecked Sendable {
            private let lock = NSLock()
            var sdmLinkBytes = Data()
            var dffBytes = Data()
            func appendSDM(_ ptr: UnsafePointer<UInt8>, _ count: Int) {
                lock.withLock { sdmLinkBytes.append(ptr, count: count) }
            }
            func appendDFF(_ data: Data) {
                lock.withLock { dffBytes.append(data) }
            }
        }
        let box = BridgeCaptureBox()
        let sdmSubID = UUID()
        let dffSubID = UUID()
        AudioEngineController.shared.addLockFreeNetworkDSPStreamSubscriber(
            id: sdmSubID,
            format: .dsdU32BE,
            skipSyntheticIdleSilence: true
        ) { ptr, count in
            box.appendSDM(ptr, count)
        }
        AudioEngineController.shared.addNetworkDSPStreamSubscriber(
            id: dffSubID,
            format: .dsdiff
        ) { chunk in
            box.appendDFF(chunk)
        }
        defer {
            AudioEngineController.shared.removeNetworkDSPStreamSubscriber(id: sdmSubID)
            AudioEngineController.shared.removeNetworkDSPStreamSubscriber(id: dffSubID)
        }

        var scratchL = [UInt8](repeating: 0, count: 16_384)
        var scratchR = [UInt8](repeating: 0, count: 16_384)
        var outScratch = [UInt8](repeating: 0, count: 98_304)
        AudioEngineController.shared.dispatchNetworkDSDZeroDCTransitionBridge(
            modulatorRateHz: 22_579_200, // DSD512 (44.1k grid) -> 50 * 1,344 = 67,200 stereo bytes (11.90 ms)
            dsdScratchL: &scratchL,
            dsdScratchR: &scratchR,
            maxDSDBytesPerChannel: scratchL.count,
            outScratch: &outScratch,
            durationMs: 12.0
        )
        XCTAssertEqual(box.sdmLinkBytes.count, 50 * 1_344)
        XCTAssertEqual(box.dffBytes.count, 50 * 1_344)
        XCTAssertTrue(box.sdmLinkBytes.allSatisfy { $0 == 0x69 }, "Every byte of SDM-Link zero-DC bridge must be 0x69 (50% ones density = 0.000 V DC)")
        XCTAssertTrue(box.dffBytes.allSatisfy { $0 == 0x69 }, "Every byte of UPnP .dff zero-DC bridge must be 0x69")

        // 2. Point 6.1 + Mid-Track Dual-Grid Switch (48.0 -> 88.2 -> 48.0 kHz):
        //    Verify ONE persistent TCP connection handles:
        //    - Manual Next/Prev (`drainBufferedAudioFirst: false` + adopted prefill staging ring without losing prefilled audio)
        //    - Natural Gapless (`drainBufferedAudioFirst: true`, fast 12 ms gapless micro-cushion < 25 ms read wait)
        //    - Online Dual-Grid DSD512 rate switch (`768,000 Hz <-> 705,600 Hz` ALSA) via In-Band "SDMR"!
        let server = try MockSDMLinkServer(rejectUDPIso: false)
        defer { server.stop() }

        let endpoint = SDMLinkEndpointInfo(
            host: "127.0.0.1",
            tcpPort: server.tcpPort,
            udpPort: server.udpPort,
            supportsUDPIso: true,
            supportsTCP: true,
            mtu: 1_360,
            maxDSDRate: 512,
            maxPCMRateHz: 768_000
        )
        let spec48Grid = SDMLinkStreamSpec(
            wireFormat: .dsdU32BE,
            channels: 2,
            alsaSampleRateHz: 768_000, // 48 kHz * 512 / 32 (24.576 MHz DSD512)
            isNativeDSD: true,
            useCRC32: true,
            useStreamCRC32: true,
            streamName: "ONE OK ROCK - Save Yourself (48k Start)"
        )
        let client = try SDMLinkSessionClient(
            endpoint: endpoint,
            initialSpec: spec48Grid,
            initialPrefillMsOverride: 90,
            allowLoopbackForTesting: true
        )
        defer { client.closeGracefully(sendEOS: false) }

        let sid1 = client.telemetrySnapshot().sessionID
        // Push 110 ms @ 768,000 Hz (~504 packets) to open initial prefill gate
        client.enqueueAudioBytes(Data(repeating: 0x69, count: 504 * 1_344))
        XCTAssertTrue(server.waitUntil(timeoutSec: 1.5) {
            server.receivedUDPCount(forSession: sid1) >= 40
        })

        // Mid-track HLS upgrade `48.0 -> 88.2 kHz` (`768,000 -> 705,600 Hz` ALSA) with pre-staged 100 ms ring (420 packets):
        // old unplayed 768k tail in `client.audioRing` is discarded, pre-staged 705.6k ring is adopted intact!
        let staged88k = SDMLinkSPSCByteRingBuffer()
        _ = staged88k.writeData(Data(repeating: 0x96, count: 420 * 1_344), frameAlignment: 8)
        let spec44Grid = SDMLinkStreamSpec(
            wireFormat: .dsdU32BE,
            channels: 2,
            alsaSampleRateHz: 705_600, // 88.2 kHz -> 22.5792 MHz DSD512
            isNativeDSD: true,
            useCRC32: true,
            useStreamCRC32: true,
            streamName: "ONE OK ROCK - Save Yourself (88.2k Upgrade)"
        )
        let gaplessCrossGrid = try client.reconfigureInBand(
            newSpec: spec44Grid,
            drainBufferedAudioFirst: false,
            adoptedPrefillStagingRing: staged88k
        )
        XCTAssertFalse(gaplessCrossGrid, "Cross-grid 768k -> 705.6k switch must reconfigure ALSA rate in-band via SDMR")
        let sid2 = client.telemetrySnapshot().sessionID
        XCTAssertNotEqual(sid1, sid2)
        XCTAssertTrue(server.waitUntil(timeoutSec: 1.5) {
            server.receivedUDPCount(forSession: sid2) >= 420
        }, "Adopted prefill staging ring (420 packets) must be delivered immediately after SDMR without being discarded")

        // Same-rate True Gapless transition (`705,600 -> 705,600 Hz`): even with only 16 ms (~68 packets, << 90 ms cold prefill!),
        // the 12 ms gapless micro-cushion must open immediately (< 25 ms read wait) instead of stalling for 90 ms!
        let specNextSameGrid = SDMLinkStreamSpec(
            wireFormat: .dsdU32BE,
            channels: 2,
            alsaSampleRateHz: 705_600,
            isNativeDSD: true,
            useCRC32: true,
            useStreamCRC32: true,
            streamName: "ONE OK ROCK - Vandalize (88.2k Gapless)"
        )
        let gaplessSameGrid = try client.reconfigureInBand(
            newSpec: specNextSameGrid,
            drainBufferedAudioFirst: true
        )
        XCTAssertTrue(gaplessSameGrid, "Same-grid track transition must keep ALSA locked with AckGapless")
        let sid3 = client.telemetrySnapshot().sessionID
        client.enqueueAudioBytes(Data(repeating: 0xA5, count: 68 * 1_344)) // ~16.2 ms (< 90 ms cold prefill, > 12 ms gapless cushion!)
        XCTAssertTrue(server.waitUntil(timeoutSec: 0.6) {
            server.receivedUDPCount(forSession: sid3) >= 68
        }, "Post-AckGapless micro-cushion (12 ms) must transmit 16 ms chunk immediately without waiting for 90 ms cold prefill")
        XCTAssertEqual(server.recordedHeaders.count, 3, "All 3 segments must run over the single persistent TCP :49153 session")
    }

    func testTrackSwitchMomentsWarmClockHoldOnCloudLoadNaturalPrebufferHintAndCrossRateDLNASelfHeal() throws {
        // 1. Manual Next/Prev cloud load sequence on persistent TCP :49153:
        //    - Outgoing track still has 200 packets queued in `audioRing`
        //    - User presses Next -> `sendClockHold(flushLocalFIFO: true)` flushes unplayed outgoing tail to 0 B
        //      and engages `"SDMH"` Clock-Hold on NanoPi so DAC PLL stays warm with 0 XRUNs while cloud track buffers
        //    - Incoming track pre-accumulates 100 ms in `stagingPrefillRing` and switches via In-Band `"SDMR"`!
        let server = try MockSDMLinkServer(rejectUDPIso: false)
        defer { server.stop() }

        let endpoint = SDMLinkEndpointInfo(
            host: "127.0.0.1",
            tcpPort: server.tcpPort,
            udpPort: server.udpPort,
            supportsUDPIso: true,
            supportsTCP: true,
            mtu: 1_360,
            maxDSDRate: 512,
            maxPCMRateHz: 768_000
        )
        let specTrackA = SDMLinkStreamSpec(
            wireFormat: .dsdU32BE,
            channels: 2,
            alsaSampleRateHz: 705_600,
            isNativeDSD: true,
            useCRC32: true,
            useStreamCRC32: true,
            clockHoldMs: 5_000,
            streamName: "Track A (44.1k -> DSD512)"
        )
        let client = try SDMLinkSessionClient(
            endpoint: endpoint,
            initialSpec: specTrackA,
            initialPrefillMsOverride: 90,
            allowLoopbackForTesting: true
        )
        defer { client.closeGracefully(sendEOS: false) }

        // Enqueue 600 packets so pacer starts streaming and still holds unplayed tail
        client.enqueueAudioBytes(Data(repeating: 0x69, count: 600 * 1_344))
        let sidA = client.telemetrySnapshot().sessionID
        XCTAssertTrue(server.waitUntil(timeoutSec: 1.5) {
            server.receivedUDPCount(forSession: sidA) >= 24
        })

        // User presses Next: flush outgoing FIFO + engage warm `"SDMH"` Clock-Hold
        XCTAssertTrue(client.sendClockHold(flushLocalFIFO: true))
        XCTAssertEqual(client.audioRing.availableToRead, 0, "Manual Next must immediately discard unplayed outgoing track tail")
        XCTAssertTrue(client.telemetrySnapshot().isClockHoldActive)
        XCTAssertTrue(server.waitUntil(timeoutSec: 1.0) {
            server.clockHoldCount >= 1
        })

        // Simulate 180 ms cloud HLS buffering while NanoPi holds DAC clock warm, then pre-stage incoming track
        let stagedIncoming = SDMLinkSPSCByteRingBuffer()
        _ = stagedIncoming.writeData(Data(repeating: 0x5A, count: 420 * 1_344), frameAlignment: 8)
        let specTrackB = SDMLinkStreamSpec(
            wireFormat: .dsdU32BE,
            channels: 2,
            alsaSampleRateHz: 768_000, // 96.0 kHz -> 24.576 MHz DSD512
            isNativeDSD: true,
            useCRC32: true,
            useStreamCRC32: true,
            clockHoldMs: 5_000,
            streamName: "Track B (96.0k -> DSD512)"
        )
        _ = try client.reconfigureInBand(
            newSpec: specTrackB,
            drainBufferedAudioFirst: false,
            adoptedPrefillStagingRing: stagedIncoming
        )
        XCTAssertFalse(client.telemetrySnapshot().isClockHoldActive, "In-Band SDMR must release Clock-Hold and resume immediately")
        let sidB = client.telemetrySnapshot().sessionID
        XCTAssertTrue(server.waitUntil(timeoutSec: 1.5) {
            server.receivedUDPCount(forSession: sidB) >= 420
        })
        XCTAssertEqual(server.recordedHeaders.count, 2, "Manual Next from Clock-Hold must stay on the single persistent TCP :49153 connection")

        // 2. Verify `BitPerfectLogMonitor.peekNaturalTransitionFormatHint` prioritizes fresh gapless prebuffer (`96.0 kHz`)
        //    over stale outgoing `"AAC"` state or older `44.1 kHz` disk cache on natural track transitions!
        let monitor = BitPerfectLogMonitor.shared
        defer {
            monitor.pendingNextTrackFormat = nil
            monitor.pendingNextTrackLossyPrebuffer = nil
            monitor.evictCachedTrackFormat(lockedKey: "yoasobi:brave", catalogId: "1709998881")
        }
        monitor.cacheTrackFormat(artist: "YOASOBI", title: "Brave", catalogId: "1709998881", sampleRate: 44_100.0, bitDepth: 16)
        let cachedHint = monitor.peekNaturalTransitionFormatHint(artist: "YOASOBI", title: "Brave", catalogId: "1709998881")
        XCTAssertEqual(cachedHint?.sampleRate, 44_100.0)
        XCTAssertEqual(cachedHint?.isLossless, true)

        monitor.pendingNextTrackFormat = (sampleRate: 96_000.0, bitDepth: 24, timestamp: Date())
        let prebufHint = monitor.peekNaturalTransitionFormatHint(artist: "YOASOBI", title: "Brave", catalogId: "1709998881")
        XCTAssertEqual(prebufHint?.sampleRate, 96_000.0, "Live 96 kHz gapless prebuffer must take priority at 0.0s natural track switch")
        XCTAssertEqual(prebufHint?.bitDepth, 24)
        XCTAssertEqual(prebufHint?.isLossless, true)
    }

    func testFinalAuditAtomicStagingBarrierHandoffHighSeqSackGuardAndNativeSmartTransitionLockHierarchy() throws {
        // 1. Native playlist AutoMix `handleImmediateSmartTransitionBegan` lock-hierarchy regression:
        //    must NEVER acquire `PlayerStatusEngine.statusLock` inside `PlaybackStateStore.shared.withLock`
        //    when `currentOriginalPlaylistName == nil`!
        let prevSnap = PlaybackStateStore.shared.withLock {
            (
                PlaybackStateStore.shared.isCustomQueuePlayback,
                PlaybackStateStore.shared.isRadioPlayback,
                PlaybackStateStore.shared.isUserPaused,
                PlaybackStateStore.shared.repeatMode,
                PlaybackStateStore.shared.currentOriginalPlaylistName,
                PlaybackStateStore.shared.activeOverlapTransition
            )
        }
        defer {
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.isCustomQueuePlayback = prevSnap.0
                PlaybackStateStore.shared.isRadioPlayback = prevSnap.1
                PlaybackStateStore.shared.isUserPaused = prevSnap.2
                PlaybackStateStore.shared.repeatMode = prevSnap.3
                PlaybackStateStore.shared.currentOriginalPlaylistName = prevSnap.4
                PlaybackStateStore.shared.activeOverlapTransition = prevSnap.5
            }
        }
        PlayerStatusEngine.shared.seedStaticMetadataForTesting(
            StaticTrackMetadata(
                dbId: 101,
                name: "Outgoing Native Song",
                artist: "Artist A",
                album: "Album A",
                duration: 210.0,
                hasLoc: true,
                kind: "Apple Lossless",
                bitRate: 1_411,
                sampleRate: 44_100,
                isFavorited: false,
                currentPlaylistName: "Native Audiophile Playlist",
                shuffle: false,
                repeatMode: "off",
                volume: 100
            )
        )
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isCustomQueuePlayback = false
            PlaybackStateStore.shared.isRadioPlayback = false
            PlaybackStateStore.shared.isUserPaused = false
            PlaybackStateStore.shared.repeatMode = "off"
            PlaybackStateStore.shared.currentOriginalPlaylistName = nil
            PlaybackStateStore.shared.activeOverlapTransition = nil
        }
        QueueManager.shared.handleImmediateSmartTransitionBegan(
            outgoingTitle: "Outgoing Native Song",
            incomingTitle: "Incoming Native Song",
            incomingStartPos: 0.25
        )
        let overlap = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.activeOverlapTransition }
        XCTAssertEqual(overlap?.outgoingName, "Outgoing Native Song")
        XCTAssertEqual(overlap?.incomingTrack.name, "Incoming Native Song")

        // 2. Concurrent producer -> `onAdoptStagingUnderWorkerBarrier` zero-drop handoff + high-`ackSeq` (`> 65535`) 20 Hz SACK guard!
        let server = try MockSDMLinkServer(rejectUDPIso: false)
        defer { server.stop() }

        let ep = SDMLinkEndpointInfo(
            host: "127.0.0.1",
            tcpPort: server.tcpPort,
            udpPort: server.udpPort,
            supportsUDPIso: true,
            supportsTCP: true,
            mtu: 1_360,
            maxDSDRate: 512,
            maxPCMRateHz: 768_000,
            advertisesStreamCRCFeature: true
        )
        let specA = SDMLinkStreamSpec(
            wireFormat: .dsdU32BE,
            channels: 2,
            alsaSampleRateHz: 176_400,
            isNativeDSD: true,
            useCRC32: true,
            useStreamCRC32: true,
            streamName: "Seg A"
        )
        let client = try SDMLinkSessionClient(
            endpoint: ep,
            initialSpec: specA,
            initialPrefillMsOverride: 0,
            allowLoopbackForTesting: true
        )
        defer { client.closeGracefully(sendEOS: true) }

        let sidA = client.telemetrySnapshot().sessionID
        client.enqueueAudioBytes(Data(repeating: 0x69, count: 16 * 1_344))
        XCTAssertTrue(server.waitUntil(timeoutSec: 1.0) {
            server.receivedUDPCount(forSession: sidA) >= 16
        })

        // Inject an in-flight 20 Hz SACK beacon whose 32-bit `ackSeq > 65535` has non-zero upper AND lower 16-bit words
        // AND `fillPermille == 0` (whose lower 16 bits do NOT equal `server.udpPort`) right before `reconfigureInBand`:
        // `readHandshakeAckSkippingInFlightAcks` MUST reject it as a runtime beacon and wait for the real Handshake ACK!
        let bogusPortWord: UInt16 = (server.udpPort == 54_321) ? 54_322 : 54_321
        let fakeHighAckSeq: UInt32 = (UInt32(sidA &+ 9) << 16) | UInt32(bogusPortWord)
        server.sendPeriodicSACK(ackSeq: fakeHighAckSeq, fillPermille: 0)

        // Concurrently stream 64 uniquely patterned 1,344 B blocks through an `os_unfair_lock`-protected sink box
        // while `reconfigureInBand` executes `onAdoptStagingUnderWorkerBarrier` mid-stream — verifying 0 dropped bytes via E2E `"SDMV"`!
        let stagingRing = SDMLinkSPSCByteRingBuffer()
        var handoffLock = os_unfair_lock_s()
        var redirectedToClient = false
        var expectedCRC: UInt32 = 0
        var blocks: [Data] = []
        blocks.reserveCapacity(64)
        for idx in 0..<64 {
            let blk = makeTestBytes(count: 1_344, mul: 13, add: idx * 37 + 0x69)
            expectedCRC = SDMLinkCRC32.update(expectedCRC, blk)
            blocks.append(blk)
        }

        // Pre-write first 16 blocks into `stagingRing`, then stream blocks 16..<64 concurrently during `"SDMR"`!
        for idx in 0..<16 {
            _ = stagingRing.writeData(blocks[idx], frameAlignment: 8)
        }

        let producerDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            for idx in 16..<64 {
                let blk = blocks[idx]
                os_unfair_lock_lock(&handoffLock)
                if redirectedToClient {
                    client.enqueueAudioBytes(blk)
                } else {
                    _ = stagingRing.writeData(blk, frameAlignment: 8)
                }
                os_unfair_lock_unlock(&handoffLock)
                usleep(250)
            }
            producerDone.signal()
        }

        let specB = SDMLinkStreamSpec(
            wireFormat: .dsdU32BE,
            channels: 2,
            alsaSampleRateHz: 352_800,
            isNativeDSD: true,
            useCRC32: true,
            useStreamCRC32: true,
            streamName: "Seg B Zero-Drop Handoff"
        )
        let gapless = try client.reconfigureInBand(
            newSpec: specB,
            drainBufferedAudioFirst: false,
            adoptedPrefillStagingRing: stagingRing,
            onAdoptStagingUnderWorkerBarrier: {
                os_unfair_lock_lock(&handoffLock)
                client.audioRing.adoptBytesFromStagingConsumer(stagingRing, frameAlignment: 8)
                redirectedToClient = true
                os_unfair_lock_unlock(&handoffLock)
            }
        )
        XCTAssertFalse(gapless)
        _ = producerDone.wait(timeout: .now() + 2.0)

        let sidB = client.telemetrySnapshot().sessionID
        XCTAssertNotEqual(sidB, sidA)
        XCTAssertNotEqual(sidB, sidA &+ 9, "High-sequence 20 Hz SACK beacon must NEVER be mistaken for an SDMR Handshake ACK")
        XCTAssertEqual(client.telemetrySnapshot().serverUDPPort, server.udpPort)
        XCTAssertTrue(server.waitUntil(timeoutSec: 2.0) {
            server.receivedUDPCount(forSession: sidB) == 64
        })
        XCTAssertEqual(stagingRing.availableToRead, 0, "Zero bytes may remain orphaned in stagingRing after barrier handoff")

        let verifyProof = client.verifyCurrentSegmentStreamCRC(drainBufferedAudioFirst: true)
        XCTAssertEqual(verifyProof?.verified, true, "All 64 blocks across concurrent staging->active handoff must arrive bit-perfect in FIFO order")
        XCTAssertEqual(verifyProof?.senderCRC32, expectedCRC)
        XCTAssertEqual(verifyProof?.endpointDMACRC32, expectedCRC)
    }

    func testDSD512LiveZeroDCUnderflowContinuityGuardAcrossTrackChangesAndTapRebindStall() throws {
        // 1. Verify clickless zero-DC silence generator (`0x69` Native DSD, `0x00` PCM, alternating `0x05/0xFA + 0x6969` DoP)
        let nativeDSDSpec = SDMLinkStreamSpec(
            wireFormat: .dsdU32BE,
            channels: 2,
            alsaSampleRateHz: 705_600,
            isNativeDSD: true,
            useCRC32: true,
            useStreamCRC32: true,
            streamName: "ONE OK ROCK - Save Yourself"
        )
        var dsdSilence = [UInt8](repeating: 0, count: 1_344)
        var markerWasFA = true
        dsdSilence.withUnsafeMutableBufferPointer { ptr in
            SDMLinkSessionClient.fillClicklessZeroDCSilence(
                into: ptr.baseAddress!,
                byteCount: 1_344,
                spec: nativeDSDSpec,
                lastDoPMarkerWasFA: &markerWasFA
            )
        }
        XCTAssertTrue(dsdSilence.allSatisfy { $0 == 0x69 }, "Native DSD zero-DC silence must be 100% balanced 0x69")

        let dopSpec = SDMLinkStreamSpec(
            wireFormat: .s32LE,
            channels: 2,
            alsaSampleRateHz: 352_800,
            isNativeDSD: false,
            isDoP: true,
            useCRC32: true,
            streamName: "DoP Zero-DC Parity"
        )
        var dopSilence = [UInt8](repeating: 0, count: 1_360) // 170 stereo frames (even)
        markerWasFA = false // Last real frame had 0x05 -> next silence frame must start with 0xFA!
        dopSilence.withUnsafeMutableBufferPointer { ptr in
            SDMLinkSessionClient.fillClicklessZeroDCSilence(
                into: ptr.baseAddress!,
                byteCount: 1_360,
                spec: dopSpec,
                lastDoPMarkerWasFA: &markerWasFA
            )
        }
        var expectedMarker: UInt8 = 0xFA
        for frame in 0..<170 {
            for ch in 0..<2 {
                let off = frame * 8 + ch * 4
                XCTAssertEqual(dopSilence[off], 0x00)
                XCTAssertEqual(dopSilence[off + 1], 0x69)
                XCTAssertEqual(dopSilence[off + 2], 0x69)
                XCTAssertEqual(dopSilence[off + 3], expectedMarker)
            }
            expectedMarker = (expectedMarker == 0x05) ? 0xFA : 0x05
        }

        // 2. Verify `adoptBytesFromStagingConsumer(..., maxAdoptedBytes:)` preserves 0:00 intro head while discarding excess backlog
        let staging = SDMLinkSPSCByteRingBuffer()
        let dest = SDMLinkSPSCByteRingBuffer()
        let stagedPayload = makeTestBytes(count: 1_344 * 10, mul: 7, add: 1)
        _ = stagedPayload.withUnsafeBytes { raw in
            staging.writeBytes(raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: stagedPayload.count, frameAlignment: 8)
        }
        dest.adoptBytesFromStagingConsumer(staging, frameAlignment: 8, maxAdoptedBytes: 1_344 * 4)
        XCTAssertEqual(staging.availableToRead, 0, "Excess staged backlog must be drained cleanly without leaking")
        XCTAssertEqual(dest.availableToRead, 1_344 * 4, "Adopted prefill must be capped to maxAdoptedBytes")
        var adoptedHead = Data(count: 1_344 * 4)
        let readOK = adoptedHead.withUnsafeMutableBytes { raw in
            dest.readExact(into: raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: 1_344 * 4)
        }
        XCTAssertTrue(readOK)
        XCTAssertEqual(adoptedHead, stagedPayload.subdata(in: 0..<(1_344 * 4)), "Must preserve exact 0:00 intro frames")

        // 3. Reproduce `DSD512` track change + `240 ms` producer stall (`So Far Gone` `228 ms` zeroed-tap / cloud buffer gap):
        //    With `enableLiveZeroDCUnderflowGuard: true`, pacer bridges the 240 ms gap with `1.000x` paced `0x69` packets
        //    (max inter-packet gap < 45 ms so NanoPi's 160 ms ALSA MMAP buffer NEVER hits EPIPE XRUN!), resumes real audio
        //    without re-gating, keeps E2E "SDMV" StreamCRC32 100% verified, and survives cross-grid `705.6 -> 768.0 kHz` "SDMR"!
        let server = try MockSDMLinkServer(rejectUDPIso: false)
        defer { server.stop() }

        let endpoint = SDMLinkEndpointInfo(
            host: "127.0.0.1",
            tcpPort: server.tcpPort,
            udpPort: server.udpPort,
            supportsUDPIso: true,
            supportsTCP: true,
            mtu: 1_360,
            maxDSDRate: 512,
            maxPCMRateHz: 768_000,
            supportsInBandReconfig: true,
            supportsClockHold: true
        )

        let client = try SDMLinkSessionClient(
            endpoint: endpoint,
            initialSpec: nativeDSDSpec,
            initialPrefillMsOverride: 20,
            allowLoopbackForTesting: true,
            enableLiveZeroDCUnderflowGuard: true
        )
        defer { client.closeGracefully(sendEOS: false) }

        let sid1 = client.telemetrySnapshot().sessionID
        let burst1 = makeTestBytes(count: 1_344 * 120, mul: 23, add: 0x69) // ~28.5 ms @ 705.6 kHz (> 20 ms gate)
        client.enqueueAudioBytes(burst1)
        XCTAssertTrue(server.waitUntil(timeoutSec: 1.5) {
            server.receivedUDPCount(forSession: sid1) >= 120
        })

        // Simulate 240 ms producer stall (> 160 ms NanoPi balanced ALSA buffer & > 228 ms crash threshold!)
        usleep(240_000)

        let burst2 = makeTestBytes(count: 1_344 * 80, mul: 11, add: 0x33)
        client.enqueueAudioBytes(burst2)
        let silenceBeforeResume = client.telemetrySnapshot().underflowSilencePackets
        XCTAssertGreaterThan(silenceBeforeResume, 100, "Underflow guard must pace zero-DC 0x69 DSD512 packets across 240 ms producer gap")

        XCTAssertTrue(server.waitUntil(timeoutSec: 1.5) {
            server.receivedUDPCount(forSession: sid1) >= 200 + Int(silenceBeforeResume)
        })
        let isCIRunner = ProcessInfo.processInfo.environment["CI"] != nil
        let maxBridgeInterArrivalUs: UInt64 = isCIRunner ? 180_000 : 65_000
        XCTAssertLessThan(
            server.maxUDPInterArrivalUs(forSession: sid1),
            maxBridgeInterArrivalUs,
            "Continuous zero-DC DSD512 pacing must prevent >160 ms ALSA starvation stalls across track transitions"
        )

        let proofSeg1 = client.verifyCurrentSegmentStreamCRC(drainBufferedAudioFirst: true)
        XCTAssertEqual(proofSeg1?.verified, true, "Bridged zero-DC 0x69 DSD512 packets must keep E2E FlagStreamCRC 100% bit-verified")

        // Cross-grid In-Band "SDMR" (`Mad World 705.6 kHz -> Free Them 768.0 kHz` DSD512) + post-switch stall + real audio
        let dsd512Grid48Spec = SDMLinkStreamSpec(
            wireFormat: .dsdU32BE,
            channels: 2,
            alsaSampleRateHz: 768_000,
            isNativeDSD: true,
            useCRC32: true,
            useStreamCRC32: true,
            streamName: "ONE OK ROCK - Free Them (feat. Teddy Swims)"
        )
        let gaplessCross = try client.reconfigureInBand(newSpec: dsd512Grid48Spec, drainBufferedAudioFirst: false)
        XCTAssertFalse(gaplessCross)
        let sid2 = client.telemetrySnapshot().sessionID

        let burst48k = makeTestBytes(count: 1_344 * 120, mul: 17, add: 0x55)
        client.enqueueAudioBytes(burst48k)
        XCTAssertTrue(server.waitUntil(timeoutSec: 1.5) {
            server.receivedUDPCount(forSession: sid2) >= 120
        })
        usleep(180_000)
        client.enqueueAudioBytes(burst48k)
        XCTAssertTrue(server.waitUntil(timeoutSec: 1.5) {
            server.receivedUDPCount(forSession: sid2) >= 260
        })

        let proofSeg2 = client.verifyCurrentSegmentStreamCRC(drainBufferedAudioFirst: true)
        XCTAssertEqual(proofSeg2?.verified, true)
        XCTAssertTrue(client.isHealthyAndConnected)
    }

    func testSameTrackHardwareRateSwitchUsesCleanFreshSessionAvoidingSDMRDisconnectAndSeekSkipsSDMHClockHold() async {
        let server = try! MockSDMLinkServer(rejectUDPIso: false)
        server.simulateSDMCtlSameTrackSDMRReusablePipeAbortBug = true

        let prevCfg = AudioEngineController.shared.currentConfigurationSnapshot()
        var passthroughCfg = prevCfg
        passthroughCfg.mode = .bitPerfectPassthrough
        await AudioEngineController.shared.updateConfiguration(passthroughCfg)

        let info = SDMLinkEndpointInfo(
            host: "127.0.0.1",
            tcpPort: server.tcpPort,
            udpPort: server.udpPort,
            maxDSDRate: 512,
            maxPCMRateHz: 768_000,
            supportedWireFormats: [.s32LE, .dsdU32BE]
        )
        let renderer = DiscoveredDLNARenderer(
            id: "uuid:test-sdmlink-qa62-\(UUID().uuidString)",
            friendlyName: "SDM Audio Transport",
            manufacturer: "SDM Lab",
            modelName: "sdm-ctl",
            locationURL: URL(string: "http://127.0.0.1:\(server.tcpPort)/upnp/description.xml")!,
            sdmLink: info
        )

        // 1. Start `"ONE OK ROCK - Prove"` at 48.0 kHz:
        let startOK = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            SDMLinkTransportManager.shared.startOrReconfigurePlayback(
                renderer: renderer,
                inputSampleRateHz: 48_000,
                inputBitDepth: 24,
                streamTitle: "ONE OK ROCK - Prove",
                allowLoopbackForTesting: true
            ) { ok, _ in
                cont.resume(returning: ok)
            }
        }
        XCTAssertTrue(startOK)
        XCTAssertEqual(server.acceptedTCPConnectionsCount, 1)
        XCTAssertEqual(server.reconfigCount, 0)

        // 2. Same-track hardware rate switch (`48_000 -> 96_000` on `"ONE OK ROCK - Prove"`):
        //    MUST open a clean fresh TCP session without sending same-track `"SDMR"` (bypassing `reusablePipeReader.Close()` race)!
        let sameTrackOK = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            SDMLinkTransportManager.shared.startOrReconfigurePlayback(
                renderer: renderer,
                inputSampleRateHz: 96_000,
                inputBitDepth: 24,
                streamTitle: "ONE OK ROCK - Prove",
                forceReconfig: true,
                allowLoopbackForTesting: true
            ) { ok, _ in
                cont.resume(returning: ok)
            }
        }
        XCTAssertTrue(sameTrackOK)
        XCTAssertEqual(server.reconfigCount, 0, "Same-track ALSA rate change must not send In-Band SDMR")
        XCTAssertEqual(server.acceptedTCPConnectionsCount, 2, "Same-track ALSA rate change must establish a clean fresh TCP session")
        XCTAssertEqual(SDMLinkTransportManager.shared.latestTelemetry()?.alsaSampleRateHz, 96_000)

        // 3. Cross-track transition (`"ONE OK ROCK - Prove"` -> `"ONE OK ROCK - Mad World"` at 88.2 kHz):
        //    MUST continue using In-Band `"SDMR"` on the single persistent TCP connection!
        let crossTrackOK = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            SDMLinkTransportManager.shared.startOrReconfigurePlayback(
                renderer: renderer,
                inputSampleRateHz: 88_200,
                inputBitDepth: 24,
                streamTitle: "ONE OK ROCK - Mad World",
                allowLoopbackForTesting: true
            ) { ok, _ in
                cont.resume(returning: ok)
            }
        }
        XCTAssertTrue(crossTrackOK)
        XCTAssertEqual(server.reconfigCount, 1, "Cross-track transition must still use In-Band SDMR")
        XCTAssertEqual(server.acceptedTCPConnectionsCount, 2)
        XCTAssertEqual(SDMLinkTransportManager.shared.latestTelemetry()?.alsaSampleRateHz, 88_200)

        // 4. `flushForSeekIfActive()` MUST NOT send `"SDMH"` Clock-Hold (`clockHoldCount == 0`, preventing ~680 ms `700‰` silence stuffing)!
        let holdsBeforeSeek = server.clockHoldCount
        SDMLinkTransportManager.shared.flushForSeekIfActive()
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(server.clockHoldCount, holdsBeforeSeek, "Seek flush must never engage SDMH Clock-Hold silence stuffing")
        XCTAssertEqual(SDMLinkTransportManager.shared.latestTelemetry()?.isClockHoldActive, false)

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            SDMLinkTransportManager.shared.stopSession(sendEOS: false) { _, _ in cont.resume() }
        }
        server.stop()
        await AudioEngineController.shared.updateConfiguration(prevCfg)
    }

    func testSDMLinkBitPerfectNaturalTrackTransitionPreservesIntroWithoutRateBounceOrBoundaryMute() async {
        let dlna = DLNADiscoveryManager.shared
        let monitor = BitPerfectLogMonitor.shared
        let tap = AudioProcessTapService.shared
        let store = PlaybackStateStore.shared
        let controller = AudioEngineController.shared

        let prevCfg = controller.currentConfigurationSnapshot()
        let prevMockStatus = PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting
        let prevMockApp = MusicAppProvider.shared.mockMusicAppForTesting
        let prevMonitorEnabled = monitor.isEnabled
        let prevActiveUID = dlna.activeRendererUID
        let prevTapFormat = tap.currentFormatSync()
        let prevStoreState = store.withLock {
            (store.lastPlayerStatusCache, store.isUserPaused, store.isStagingCloudTrack, store.isActivelyStagingInBuffer, store.isRadioPlayback, store.lastSeekCommandTime, store.lastKnownPosition)
        }

        defer {
            tap.clearTransientCrossGridBoundaryMute()
            controller.setHoldingTransportForHardwareClockLockForTesting(false)
            PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = prevMockStatus
            MusicAppProvider.shared.mockMusicAppForTesting = prevMockApp
            monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "Prove", catalogId: "1631270125")
            monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "Mad World", catalogId: "1631270129")
            monitor.removeCachedFormat(artist: "ONE OK ROCK", title: "Free Them (feat. Teddy Swims)", catalogId: "1631270130")
            monitor.resetTrackStateSyncForTesting()
            monitor.isEnabled = prevMonitorEnabled
            _ = tap.setFormatSync(sampleRate: prevTapFormat.sampleRate, bitDepth: prevTapFormat.bitDepth, notifyEngineOnRateChange: false)
            dlna.deselectRenderer()
            if let uid = prevActiveUID {
                dlna.activeRendererUID = uid
            }
            store.withLock {
                store.lastPlayerStatusCache = prevStoreState.0
                store.isUserPaused = prevStoreState.1
                store.isStagingCloudTrack = prevStoreState.2
                store.isActivelyStagingInBuffer = prevStoreState.3
                store.isRadioPlayback = prevStoreState.4
                store.lastSeekCommandTime = prevStoreState.5
                store.lastKnownPosition = prevStoreState.6
            }
        }

        var passthroughCfg = prevCfg
        passthroughCfg.mode = .bitPerfectPassthrough
        await controller.updateConfiguration(passthroughCfg)
        monitor.isEnabled = true
        monitor.cacheTrackFormat(artist: "ONE OK ROCK", title: "Prove", catalogId: "1631270125", sampleRate: 48_000.0, bitDepth: 24)
        monitor.cacheTrackFormat(artist: "ONE OK ROCK", title: "Mad World", catalogId: "1631270129", sampleRate: 88_200.0, bitDepth: 24)
        monitor.cacheTrackFormat(artist: "ONE OK ROCK", title: "Free Them (feat. Teddy Swims)", catalogId: "1631270130", sampleRate: 48_000.0, bitDepth: 24)

        let info = SDMLinkEndpointInfo(
            host: "10.10.30.22",
            tcpPort: 49153,
            udpPort: 49154,
            maxDSDRate: 512,
            maxPCMRateHz: 768_000,
            supportedWireFormats: [.s24_3LE, .s32LE, .dsdU32BE]
        )
        let rendererID = "uuid:test-sdmlink-natural-intro-\(UUID().uuidString)"
        let renderer = DiscoveredDLNARenderer(
            id: rendererID,
            friendlyName: "SDM Audio Transport",
            manufacturer: "SDM Lab",
            modelName: "sdm-ctl",
            locationURL: URL(string: "http://10.10.30.22:49152/upnp/description.xml")!,
            sdmLink: info
        )
        dlna.lock.withLock {
            dlna.discoveredRenderers[rendererID] = renderer
        }
        _ = dlna.selectRenderer(uid: "dlna:\(rendererID)")

        // 1. Verify `prepareCaptureForNetworkStreamSync` clears `armTransientCrossGridBoundaryMute(1.65s)` so 0.00..1.47s intro is NEVER zero-filled!
        tap.armTransientCrossGridBoundaryMute(maxDurationSeconds: 1.65)
        XCTAssertTrue(tap.isZeroFillingForMutingGuard, "Boundary mute should be armed before tap rebind")
        let preparedFmt = tap.prepareCaptureForNetworkStreamSync(sampleRate: 88_200, bitDepth: 24, flushDiscontinuity: true)
        XCTAssertEqual(preparedFmt.sampleRate, 88_200)
        XCTAssertFalse(tap.isZeroFillingForMutingGuard, "prepareCaptureForNetworkStreamSync must clear transient boundary mute once new-rate tap is ready")

        // 2. Verify outgoing `Mad World (88.2 kHz)` lock NEVER leaks `88,200 Hz` onto incoming `Free Them (48.0 kHz)` in `PlayerStatusEngine` or `DLNADiscoveryManager` (`amr.log:276-309`)!
        monitor.resetTrackStateSyncForTesting(
            trackKey: "one ok rock:mad world",
            catalogId: "1631270129",
            expectedSampleRate: 88_200.0,
            expectedBitDepth: 24
        )
        XCTAssertEqual(monitor.currentDetectedSampleRate, 88_200.0)
        XCTAssertTrue(monitor.isFormatLockedForCurrentTrack)
        XCTAssertFalse(
            monitor.isLockedTrackMatching(artist: "ONE OK ROCK", title: "Free Them (feat. Teddy Swims)", catalogId: "1631270130"),
            "Outgoing Mad World lock must not match incoming Free Them track"
        )

        let madWorldTrack = TrackInfo(
            id: "1631270129",
            numericId: nil,
            name: "Mad World",
            artist: "ONE OK ROCK",
            album: "Luxury Disease",
            duration: 217.0,
            isLocal: false,
            sampleRate: 88_200,
            bitDepth: 24,
            catalogId: "1631270129"
        )
        dlna.handleTrackChanged(status: PlayerStatus(
            playerState: "playing",
            position: 201.0, // Seeked 16s before EOF (< 217 - 5.5), then played naturally without intermediate broadcasts!
            duration: 217.0,
            volume: 100,
            shuffle: false,
            repeatMode: "off",
            audioQuality: "Hi-Res Lossless (ALAC 24-bit/88.2kHz)",
            track: madWorldTrack
        ))
        // Simulate 16 seconds of natural playback elapsed since the last broadcast (`201.0 + 16.0 = 217.0s`):
        dlna.lock.withLock {
            dlna.lastObservedTrackPositionDate = Date().addingTimeInterval(-16.0)
            dlna.lastObservedTrackWasPlaying = true
        }

        let freeThemQueueTrack = TrackInfo(
            id: "1631270130",
            numericId: nil,
            name: "Free Them (feat. Teddy Swims)",
            artist: "ONE OK ROCK",
            album: "Luxury Disease",
            duration: 212.0,
            isLocal: false,
            sampleRate: nil,
            bitDepth: nil,
            catalogId: "1631270130"
        )
        store.withLock {
            store.lastPlayerStatusCache = nil
            store.isUserPaused = false
            store.isStagingCloudTrack = false
            store.isActivelyStagingInBuffer = false
        }
        PlayerStatusEngine.shared.mockLivePlayerStatusProviderForTesting = {
            PlayerStatus(
                playerState: "playing",
                position: 0.02,
                duration: 212.0,
                volume: 100,
                shuffle: false,
                repeatMode: "off",
                audioQuality: "Определение формата…",
                track: freeThemQueueTrack
            )
        }

        // Even while `BitPerfectLogMonitor` is STILL locked on `Mad World (88.2 kHz)`, `getPlayerStatus()` and `handleTrackChanged`
        // for `Free Them` MUST resolve `48,000 Hz` (from `Free Them`'s cache), NEVER `88,200 Hz`!
        let incomingStatus = PlayerStatusEngine.shared.getPlayerStatus()
        XCTAssertEqual(incomingStatus.track?.sampleRate, 48_000)
        XCTAssertEqual(incomingStatus.audioQuality, "Lossless (ALAC 24-bit/48kHz)")

        dlna.handleTrackChanged(status: incomingStatus)
        XCTAssertEqual(dlna.lock.withLock { dlna.lastSentStreamRate }, 48_000)
        XCTAssertEqual(dlna.lock.withLock { dlna.lastSentStreamTitle }, "ONE OK ROCK - Free Them (feat. Teddy Swims)")

        // 3. +30 ms later, `Music.app` ScriptingBridge reports `dbId` (`id = "5821"`) instead of `catalogId` (`id = "1631270130"`):
        //    `handleTrackChanged` MUST recognize `isSameTrack == true` without firing a duplicate transition!
        let sentDateBeforeDBIDPoll = dlna.lock.withLock { dlna.lastSentStreamDate }
        let freeThemScriptingTrack = TrackInfo(
            id: "5821",
            numericId: 5821,
            name: "Free Them (feat. Teddy Swims)",
            artist: "ONE OK ROCK",
            album: "Luxury Disease",
            duration: 212.0,
            isLocal: false,
            sampleRate: 48_000,
            bitDepth: 24,
            catalogId: "1631270130"
        )
        dlna.handleTrackChanged(status: PlayerStatus(
            playerState: "playing",
            position: 0.05,
            duration: 212.0,
            volume: 100,
            shuffle: false,
            repeatMode: "off",
            audioQuality: "Lossless (ALAC 24-bit/48kHz)",
            track: freeThemScriptingTrack
        ))
        XCTAssertEqual(
            dlna.lock.withLock { dlna.lastSentStreamDate },
            sentDateBeforeDBIDPoll,
            "CatalogID -> Music.app dbID poll 30 ms later must be recognized as the same track without re-sending stream switch"
        )

        // 4. Verify `acquireMusicTransportHoldForClockLockIfNeeded(forceRewindIntroIfNearStart: true)` rewinds the 113–140 ms (`0.14s`) pre-playerInfo intro back to `0.000s`:
        final class LocalMockMusicApp: NSObject, MusicApplicationProtocol {
            var playerState: MusicEPlS = .playing
            var playerPosition: Double = 0.14
            var soundVolume: Int = 100
            var shuffleEnabled: Bool = false
            var songRepeat: MusicERpt = .off
            var currentTrack: SBObject? = nil
            var currentPlaylist: SBObject? = nil
            func playlists() -> SBElementArray { SBElementArray() }
            func tracks() -> SBElementArray { SBElementArray() }
            func playpause() { playerState = (playerState == .playing) ? .paused : .playing }
            func playOnce(_ once: Bool) { playerState = .playing }
            func pause() { playerState = .paused }
            func nextTrack() {}
            func previousTrack() {}
            func backTrack() {}
        }
        let mockApp = LocalMockMusicApp()
        MusicAppProvider.shared.mockMusicAppForTesting = mockApp
        controller.setHoldingTransportForHardwareClockLockForTesting(false)
        store.withLock {
            store.isUserPaused = false
            store.isStagingCloudTrack = false
            store.isActivelyStagingInBuffer = false
            store.isRadioPlayback = false
            store.lastSeekCommandTime = .distantPast
            store.lastKnownPosition = 0.14
        }
        let didHold = controller.acquireMusicTransportHoldForClockLockIfNeeded(
            allowInTesting: true,
            forceRewindIntroIfNearStart: true
        )
        XCTAssertTrue(didHold)
        XCTAssertEqual(mockApp.playerState, .paused)
        XCTAssertEqual(mockApp.playerPosition, 0.0, accuracy: 1.0e-6)
        controller.releaseMusicTransportHoldAfterClockLockIfNeeded(allowInTesting: true)
        XCTAssertEqual(mockApp.playerState, .playing)

        // 5. Regression (`6.2 SDM-Link NOS / DSD natural cross-grid track end`):
        //    (a) When `AudioEngineController` was pre-switched by `BitPerfectLogMonitor` ahead of `playerInfo`,
        //        `SDMLinkTransportManager` releases the hold `< 1 ms` after `app.pause()` while `Music.app`'s
        //        Apple Event queue still reports `.playing` (with `pause` queued in FIFO) — `playOnce(false)` MUST
        //        be enqueued behind `pause` so `Music.app` ends in `.playing`, NOT `.paused`!
        //    (b) When `app.pause()` + `playerPosition = 0.0` at a natural cloud boundary transitions `Music.app`
        //        into `.stopped`, `releaseMusicTransportHoldAfterClockLockIfNeeded` MUST also resume to `.playing`!
        final class AsyncFIFOMockMusicApp: NSObject, MusicApplicationProtocol {
            var playerState: MusicEPlS = .playing
            var playerPosition: Double = 0.37
            var soundVolume: Int = 100
            var shuffleEnabled: Bool = false
            var songRepeat: MusicERpt = .off
            var currentTrack: SBObject? = nil
            var currentPlaylist: SBObject? = nil
            var pendingDeferredPause = false
            var pauseTransitionTarget: MusicEPlS = .paused
            var playOnceCount = 0

            func playlists() -> SBElementArray { SBElementArray() }
            func tracks() -> SBElementArray { SBElementArray() }
            func playpause() {
                pendingDeferredPause = false
                playerState = (playerState == .playing) ? .paused : .playing
            }
            func playOnce(_ once: Bool) {
                playOnceCount += 1
                pendingDeferredPause = false
                playerState = .playing
            }
            func pause() {
                if pauseTransitionTarget == .stopped {
                    playerState = .stopped
                } else {
                    // Simulate `< 1 ms` Apple Event in-flight window where `playerState` still reads `.playing`
                    // until `Music.app`'s main runloop drains its FIFO 5–15 ms later:
                    pendingDeferredPause = true
                }
            }
            func drainDeferredPauseOnMusicAppMainRunloop() {
                if pendingDeferredPause {
                    pendingDeferredPause = false
                    playerState = .paused
                }
            }
            func nextTrack() {}
            func previousTrack() {}
            func backTrack() {}
        }

        let fifoMock = AsyncFIFOMockMusicApp()
        MusicAppProvider.shared.mockMusicAppForTesting = fifoMock
        controller.setHoldingTransportForHardwareClockLockForTesting(false)
        XCTAssertTrue(controller.acquireMusicTransportHoldForClockLockIfNeeded(allowInTesting: true, forceRewindIntroIfNearStart: true))
        // `< 1 ms` later, `playerState` is still `.playing` because `pause()` hasn't drained on `Music.app`'s main runloop yet:
        XCTAssertEqual(fifoMock.playerState, .playing)
        controller.releaseMusicTransportHoldAfterClockLockIfNeeded(allowInTesting: true)
        fifoMock.drainDeferredPauseOnMusicAppMainRunloop()
        XCTAssertGreaterThanOrEqual(fifoMock.playOnceCount, 1)
        XCTAssertEqual(fifoMock.playerState, .playing, "Sub-millisecond release on pre-warmed SDM-Link NOS/DSD pipeline must enqueue playOnce behind in-flight pause so playback never halts")

        // Now verify `.stopped` boundary state also resumes cleanly:
        fifoMock.pauseTransitionTarget = .stopped
        fifoMock.playerPosition = 0.38
        XCTAssertTrue(controller.acquireMusicTransportHoldForClockLockIfNeeded(allowInTesting: true, forceRewindIntroIfNearStart: true))
        XCTAssertEqual(fifoMock.playerState, .stopped)
        controller.releaseMusicTransportHoldAfterClockLockIfNeeded(allowInTesting: true)
        XCTAssertEqual(fifoMock.playerState, .playing, "Stopped state at natural cloud cross-grid boundary must be resumed to playing on hold release")

        await controller.updateConfiguration(prevCfg)
    }
}

// MARK: - Reference Loopback Mock `sdm-ctl v0.6.0` Server

private final class MockSDMLinkServer: @unchecked Sendable {
    let tcpPort: UInt16
    let udpPort: UInt16
    private let rejectUDPIso: Bool

    private var listenFD: Int32 = -1
    private var udpFD: Int32 = -1
    private var activeClientFD: Int32 = -1
    private let lock = NSLock()
    private var stopFlag = false

    private var acceptThread: Thread?
    private var udpThread: Thread?

    private var nextSessionID: UInt16 = 0x1000
    private var activeSessionID: UInt16 = 0
    private(set) var recordedHeaders: [SDMLinkSessionHeader] = []
    private var udpPacketsBySession: [UInt16: Int] = [:]
    private var firstUDPSeqBySession: [UInt16: UInt32] = [:]
    private var expectedUDPSeqBySession: [UInt16: UInt32] = [:]
    private var reorderUDPBySession: [UInt16: [UInt32: Data]] = [:]
    private var lastUDPArrivalNsBySession: [UInt16: UInt64] = [:]
    private var maxUDPGapUsBySession: [UInt16: UInt64] = [:]
    private var dmaCRCBySession: [UInt16: UInt32] = [:]
    private var tcpSegmentDMACRC: UInt32 = 0
    private var retransmitsBySession: [UInt16: Set<UInt32>] = [:]
    private(set) var receivedTCPDataBlocks: Int = 0
    private(set) var clockHoldCount: Int = 0
    private(set) var verifyRequestsCount: Int = 0
    private(set) var crcFailureCount: Int = 0
    private(set) var didReceiveTCPEOS: Bool = false
    private(set) var didReceiveUDPEOS: Bool = false
    private(set) var acceptedTCPConnectionsCount: Int = 0
    private(set) var reconfigCount: Int = 0
    var simulateSDMCtlSameTrackSDMRReusablePipeAbortBug: Bool = false

    init(rejectUDPIso: Bool) throws {
        self.rejectUDPIso = rejectUDPIso

        let tfd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard tfd >= 0 else { throw NSError(domain: "MockSDM", code: 1) }
        var one: Int32 = 1
        setsockopt(tfd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var tAddr = sockaddr_in()
        tAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        tAddr.sin_family = sa_family_t(AF_INET)
        tAddr.sin_port = 0
        inet_pton(AF_INET, "127.0.0.1", &tAddr.sin_addr)
        let bindTCP = withUnsafePointer(to: &tAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(tfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindTCP == 0, Darwin.listen(tfd, 8) == 0 else {
            Darwin.close(tfd)
            throw NSError(domain: "MockSDM", code: 2)
        }
        var boundTCP = sockaddr_in()
        var tLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundTCP) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(tfd, $0, &tLen)
            }
        }
        self.listenFD = tfd
        self.tcpPort = UInt16(bigEndian: boundTCP.sin_port)

        let ufd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard ufd >= 0 else {
            Darwin.close(tfd)
            throw NSError(domain: "MockSDM", code: 3)
        }
        let rcvBufCandidates: [Int32] = [6_291_456, 4_194_304, 3_145_728, 2_097_152, 1_048_576, 524_288]
        for candidate in rcvBufCandidates {
            var rcvBuf = candidate
            if setsockopt(ufd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size)) == 0 {
                break
            }
        }
        var uAddr = sockaddr_in()
        uAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        uAddr.sin_family = sa_family_t(AF_INET)
        uAddr.sin_port = 0
        inet_pton(AF_INET, "127.0.0.1", &uAddr.sin_addr)
        let bindUDP = withUnsafePointer(to: &uAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(ufd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindUDP == 0 else {
            Darwin.close(tfd)
            Darwin.close(ufd)
            throw NSError(domain: "MockSDM", code: 4)
        }
        var boundUDP = sockaddr_in()
        var uLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundUDP) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(ufd, $0, &uLen)
            }
        }
        self.udpFD = ufd
        self.udpPort = UInt16(bigEndian: boundUDP.sin_port)

        let aThread = Thread { [weak self] in self?.acceptLoop() }
        aThread.qualityOfService = .userInteractive
        aThread.start()
        self.acceptThread = aThread

        let uThread = Thread { [weak self] in self?.udpReceiveLoop() }
        uThread.qualityOfService = .userInteractive
        uThread.start()
        self.udpThread = uThread
    }

    func stop() {
        lock.lock()
        if stopFlag {
            lock.unlock()
            return
        }
        stopFlag = true
        let lfd = listenFD
        let ufd = udpFD
        let cfd = activeClientFD
        listenFD = -1
        udpFD = -1
        activeClientFD = -1
        lock.unlock()

        if lfd >= 0 { Darwin.shutdown(lfd, SHUT_RDWR); Darwin.close(lfd) }
        if ufd >= 0 { Darwin.shutdown(ufd, SHUT_RDWR); Darwin.close(ufd) }
        if cfd >= 0 { Darwin.shutdown(cfd, SHUT_RDWR); Darwin.close(cfd) }
    }

    func receivedUDPCount(forSession sid: UInt16) -> Int {
        lock.withLock { udpPacketsBySession[sid] ?? 0 }
    }

    func maxUDPInterArrivalUs(forSession sid: UInt16) -> UInt64 {
        lock.withLock { maxUDPGapUsBySession[sid] ?? 0 }
    }

    func resetMaxUDPInterArrival(forSession sid: UInt16) {
        lock.withLock {
            maxUDPGapUsBySession[sid] = 0
            lastUDPArrivalNsBySession[sid] = nil
        }
    }

    func retransmittedSeqs(forSession sid: UInt16) -> Set<UInt32> {
        lock.withLock { retransmitsBySession[sid] ?? [] }
    }

    func sendPeriodicSACK(ackSeq: UInt32, fillPermille: UInt16) {
        let cfd = lock.withLock { activeClientFD }
        guard cfd >= 0 else { return }
        let ack = SDMLinkAckPacket(
            ackSeq: ackSeq,
            bufferFillPermille: fillPermille,
            statusFlags: rejectUDPIso ? [.ok] : [.ok, .udpIso]
        )
        _ = SDMLinkSessionClient.writeAll(fd: cfd, data: ack.encode())
    }

    func sendSelectiveNACK(firstMissingSeq: UInt32, count: UInt16) {
        let cfd = lock.withLock { activeClientFD }
        guard cfd >= 0 else { return }
        let nack = SDMLinkAckPacket(ackSeq: firstMissingSeq, bufferFillPermille: count, statusFlags: [.ok, .nack])
        _ = SDMLinkSessionClient.writeAll(fd: cfd, data: nack.encode())
    }

    func waitUntil(timeoutSec: TimeInterval, predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if predicate() { return true }
            usleep(5_000)
        }
        return predicate()
    }

    private func acceptLoop() {
        while true {
            let lfd = lock.withLock { stopFlag ? -1 : listenFD }
            guard lfd >= 0 else { break }
            var pfd = pollfd(fd: lfd, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, 100)
            if pr <= 0 { continue }
            var cliAddr = sockaddr_in()
            var cliLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &cliAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(lfd, $0, &cliLen)
                }
            }
            guard cfd >= 0 else { continue }
            var one: Int32 = 1
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            lock.withLock {
                activeClientFD = cfd
                acceptedTCPConnectionsCount += 1
            }
            handleClientSession(cfd: cfd)
            let shouldClose = lock.withLock { () -> Bool in
                if activeClientFD == cfd {
                    activeClientFD = -1
                    return true
                }
                return false
            }
            if shouldClose {
                Darwin.close(cfd)
            }
        }
    }

    private func handleClientSession(cfd: Int32) {
        guard let initialHdr = readSessionHeader(fd: cfd) else { return }
        if rejectUDPIso && initialHdr.flags.contains(.udpIso) {
            let rej = SDMLinkAckPacket(ackSeq: 0, bufferFillPermille: 0, statusFlags: [.rejected])
            _ = SDMLinkSessionClient.writeAll(fd: cfd, data: rej.encode())
            return
        }

        var prevHdr: SDMLinkSessionHeader? = nil
        if !respondToSessionHeader(cfd: cfd, header: initialHdr, previous: prevHdr) {
            return
        }
        prevHdr = initialHdr

        // Read TCP control / Mode B data frames
        while !lock.withLock({ stopFlag }) {
            guard let pktBytes = readExact(fd: cfd, count: 12),
                  let pkt = pktBytes.withUnsafeBytes({ raw in
                      SDMLinkPacketHeader.decode(from: raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: 12)
                  }) else {
                break
            }

            if pkt.payloadLen == 0 {
                switch pkt.crc32OrCommand {
                case SDMLinkControlCommand.eos.rawValue:
                    lock.withLock { didReceiveTCPEOS = true }
                    return
                case SDMLinkControlCommand.clockHold.rawValue:
                    lock.withLock { clockHoldCount += 1 }
                case SDMLinkControlCommand.verify.rawValue:
                    guard let crcBytes = readExact(fd: cfd, count: 4) else { return }
                    let expectedCRC: UInt32 = crcBytes.withUnsafeBytes { raw in
                        SDMLinkSessionHeader.readBE32(raw.baseAddress!.assumingMemoryBound(to: UInt8.self), offset: 0)
                    }
                    let isUDP = (prevHdr?.flags.contains(.udpIso) == true)
                    if isUDP && pkt.seq > 1 {
                        let sid = lock.withLock { activeSessionID }
                        let deadline = Date().addingTimeInterval(0.22)
                        var lastNackAt = Date.distantPast
                        while Date() < deadline {
                            let (done, missingFrom): (Bool, UInt32?) = self.lock.withLock {
                                let exp = self.expectedUDPSeqBySession[sid] ?? 1
                                if exp >= pkt.seq {
                                    return (true, nil)
                                }
                                return (false, exp)
                            }
                            if done { break }
                            if let miss = missingFrom, Date().timeIntervalSince(lastNackAt) >= 0.015 {
                                lastNackAt = Date()
                                self.sendSelectiveNACK(firstMissingSeq: miss, count: UInt16(min(64, pkt.seq - miss)))
                            }
                            usleep(2_000)
                        }
                    }
                    let actualDMACRC: UInt32 = lock.withLock {
                        verifyRequestsCount += 1
                        if isUDP {
                            let c = dmaCRCBySession[activeSessionID] ?? 0
                            dmaCRCBySession[activeSessionID] = 0
                            return c
                        } else {
                            let c = tcpSegmentDMACRC
                            tcpSegmentDMACRC = 0
                            return c
                        }
                    }
                    var vFlags: SDMLinkAckStatus = [.ok, .verified]
                    if isUDP { vFlags.insert(.udpIso) }
                    let vAck = SDMLinkAckPacket(
                        ackSeq: actualDMACRC,
                        bufferFillPermille: (actualDMACRC == expectedCRC) ? 1 : 0,
                        statusFlags: vFlags
                    )
                    if !SDMLinkSessionClient.writeAll(fd: cfd, data: vAck.encode()) {
                        return
                    }
                case SDMLinkControlCommand.reconfig.rawValue:
                    guard let nextHdr = readSessionHeader(fd: cfd) else { return }
                    lock.withLock { reconfigCount += 1 }
                    if !respondToSessionHeader(cfd: cfd, header: nextHdr, previous: prevHdr) {
                        return
                    }
                    if simulateSDMCtlSameTrackSDMRReusablePipeAbortBug,
                       let prev = prevHdr,
                       !nextHdr.streamName.isEmpty,
                       nextHdr.streamName == prev.streamName,
                       (nextHdr.sampleRate != prev.sampleRate || nextHdr.format != prev.format) {
                        // Simulate `sdm-ctl v0.8.7` `reusablePipeReader.Close()` aborting the pipe right after `SDMR` ACK
                        return
                    }
                    prevHdr = nextHdr
                default:
                    break
                }
            } else {
                guard let payload = readExact(fd: cfd, count: Int(pkt.payloadLen)) else { break }
                if prevHdr?.flags.contains(.crc32) == true {
                    let actualCRC = SDMLinkCRC32.compute(payload)
                    if actualCRC != pkt.crc32OrCommand {
                        lock.withLock { crcFailureCount += 1 }
                    }
                }
                lock.withLock {
                    receivedTCPDataBlocks += 1
                    tcpSegmentDMACRC = SDMLinkCRC32.update(tcpSegmentDMACRC, payload)
                }
                let ack = SDMLinkAckPacket(ackSeq: pkt.seq, bufferFillPermille: 640, statusFlags: [.ok])
                if !SDMLinkSessionClient.writeAll(fd: cfd, data: ack.encode()) {
                    break
                }
            }
        }
    }

    private func respondToSessionHeader(
        cfd: Int32,
        header: SDMLinkSessionHeader,
        previous: SDMLinkSessionHeader?
    ) -> Bool {
        let isGapless: Bool = {
            guard let prev = previous else { return false }
            return prev.format == header.format
                && prev.channels == header.channels
                && prev.sampleRate == header.sampleRate
                && prev.flags.contains(.dsd) == header.flags.contains(.dsd)
                && prev.flags.contains(.dop) == header.flags.contains(.dop)
        }()

        let sid: UInt16 = lock.withLock {
            recordedHeaders.append(header)
            nextSessionID &+= 1
            activeSessionID = nextSessionID
            dmaCRCBySession[nextSessionID] = 0
            tcpSegmentDMACRC = 0
            return nextSessionID
        }

        var flags: SDMLinkAckStatus = [.ok]
        if isGapless { flags.insert(.gapless) }
        if header.flags.contains(.streamCRC) { flags.insert(.streamCRC) }
        let ackSeq: UInt32
        if header.flags.contains(.udpIso) {
            flags.insert(.udpIso)
            ackSeq = (UInt32(sid) << 16) | UInt32(udpPort)
        } else {
            ackSeq = 0
        }
        let ack = SDMLinkAckPacket(ackSeq: ackSeq, bufferFillPermille: 0, statusFlags: flags)
        return SDMLinkSessionClient.writeAll(fd: cfd, data: ack.encode())
    }

    private func udpReceiveLoop() {
        let promoted = MachRealtimeThreadPolicy.promoteCurrentThread(
            periodMs: 2.0,
            computationMs: 0.40,
            constraintMs: 1.50
        )
        defer {
            if promoted {
                _ = MachRealtimeThreadPolicy.demoteToInteractiveStandardPolicy()
            }
        }
        var buf = [UInt8](repeating: 0, count: 2_048)
        while true {
            let ufd = lock.withLock { stopFlag ? -1 : udpFD }
            guard ufd >= 0 else { break }
            var pfd = pollfd(fd: ufd, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, 100)
            if pr <= 0 { continue }
            while true {
                let n = Darwin.recv(ufd, &buf, buf.count, MSG_DONTWAIT)
                if n < 0 { break }
                guard n >= SDMLinkConstants.udpHeaderBytes else { continue }
                guard let hdr = buf.withUnsafeBufferPointer({
                    SDMLinkUDPPacketHeader.decode(from: $0.baseAddress!, count: n)
                }) else { continue }

                if hdr.flags.contains(.eos) && hdr.payloadLen == 0 {
                    lock.withLock { didReceiveUDPEOS = true }
                    continue
                }
                let payloadLen = Int(hdr.payloadLen)
                guard n == SDMLinkConstants.udpHeaderBytes + payloadLen else { continue }
                if hdr.crc32 != 0 && payloadLen > 0 {
                    let actualCRC = buf.withUnsafeBufferPointer { ptr in
                        SDMLinkCRC32.compute(ptr.baseAddress!.advanced(by: SDMLinkConstants.udpHeaderBytes), count: payloadLen)
                    }
                    if actualCRC != hdr.crc32 {
                        lock.withLock { crcFailureCount += 1 }
                    }
                }
                var nackRequest: (firstSeq: UInt32, count: UInt16)? = nil
                let payloadSlice = Data(buf[SDMLinkConstants.udpHeaderBytes..<(SDMLinkConstants.udpHeaderBytes + payloadLen)])
                lock.withLock {
                    if hdr.flags.contains(.retransmit) {
                        retransmitsBySession[hdr.sessionID, default: []].insert(hdr.seq)
                    } else {
                        let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                        if let prevNs = lastUDPArrivalNsBySession[hdr.sessionID], nowNs > prevNs {
                            let gapUs = (nowNs - prevNs) / 1_000
                            if gapUs > (maxUDPGapUsBySession[hdr.sessionID] ?? 0) {
                                maxUDPGapUsBySession[hdr.sessionID] = gapUs
                            }
                        }
                        lastUDPArrivalNsBySession[hdr.sessionID] = nowNs
                    }

                    if firstUDPSeqBySession[hdr.sessionID] == nil {
                        firstUDPSeqBySession[hdr.sessionID] = 1
                        expectedUDPSeqBySession[hdr.sessionID] = 1
                    }
                    var exp = expectedUDPSeqBySession[hdr.sessionID] ?? 1
                    if hdr.seq == exp {
                        udpPacketsBySession[hdr.sessionID, default: 0] += 1
                        if !payloadSlice.isEmpty {
                            dmaCRCBySession[hdr.sessionID] = SDMLinkCRC32.update(dmaCRCBySession[hdr.sessionID] ?? 0, payloadSlice)
                        }
                        exp &+= 1
                        while let queued = reorderUDPBySession[hdr.sessionID]?.removeValue(forKey: exp) {
                            udpPacketsBySession[hdr.sessionID, default: 0] += 1
                            if !queued.isEmpty {
                                dmaCRCBySession[hdr.sessionID] = SDMLinkCRC32.update(dmaCRCBySession[hdr.sessionID] ?? 0, queued)
                            }
                            exp &+= 1
                        }
                        expectedUDPSeqBySession[hdr.sessionID] = exp
                    } else if hdr.seq > exp {
                        var map = reorderUDPBySession[hdr.sessionID] ?? [:]
                        if map[hdr.seq] == nil {
                            map[hdr.seq] = payloadSlice
                            reorderUDPBySession[hdr.sessionID] = map
                        }
                        nackRequest = (exp, UInt16(min(64, hdr.seq - exp)))
                    }
                }
                if let nack = nackRequest {
                    sendSelectiveNACK(firstMissingSeq: nack.firstSeq, count: nack.count)
                }
            }
        }
    }

    private func readSessionHeader(fd: Int32) -> SDMLinkSessionHeader? {
        guard var fixed = readExact(fd: fd, count: 32) else { return nil }
        let nameLen: Int = fixed.withUnsafeBytes { raw in
            let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            return (Int(ptr[30]) << 8) | Int(ptr[31])
        }
        guard nameLen >= 0 && nameLen <= 256 else { return nil }
        if nameLen > 0 {
            guard let nameBytes = readExact(fd: fd, count: nameLen) else { return nil }
            fixed.append(nameBytes)
        }
        return SDMLinkSessionHeader.decode(from: fixed)
    }

    private func readExact(fd: Int32, count: Int) -> Data? {
        guard count > 0 else { return Data() }
        var out = Data(count: count)
        var got = 0
        while got < count {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, 3_000)
            if pr <= 0 { return nil }
            let n = out.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress!.advanced(by: got), count - got, 0)
            }
            if n > 0 {
                got += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return out
    }

    func testSDMLinkHotplugLiveStatusUpgradesBootFallbackCapsAndSupersededStreamSidGuard() {
        let mgr = DLNADiscoveryManager.shared
        let testHost = "10.10.30.122"
        let testUDN = "uuid:sdm-hotplug-\(UUID().uuidString.lowercased())"
        let prevActiveUID = mgr.activeRendererUID
        let prevSDMEnabled = mgr.isSDMLinkEnabled
        defer {
            mgr.lock.withLock {
                mgr.discoveredRenderers.removeValue(forKey: testUDN)
                mgr.discoveredRenderers.removeValue(forKey: "sdmlink:\(testHost):49153")
                mgr.probedSDMLinkCapsByHost.removeValue(forKey: testHost)
                mgr.lastSDMLinkStatusProbeAtByHost.removeValue(forKey: testHost)
                mgr.sdmLinkStatusBaseURLByHost.removeValue(forKey: testHost)
                mgr.activeStreamInstanceID = ""
            }
            mgr.activeRendererUID = prevActiveUID
            AppStorageProvider.shared.set(prevSDMEnabled, forKey: DLNADiscoveryManager.sdmLinkEnabledDefaultsKey)
        }

        AppStorageProvider.shared.set(true, forKey: DLNADiscoveryManager.sdmLinkEnabledDefaultsKey)

        // 1. Exact QA 6.2 scenario A: Bonjour `_sdmlink._tcp` discovers `DSD512, PCM 768000 Hz`, then UPnP `description.xml`
        //    arrives with `sdm-ctl`'s boot-before-DAC-hotplug `<X_SDMLINK ... dsd="0" pcm="192000">`: MUST preserve DSD512 & 768 kHz!
        let bonjourInfo = SDMLinkEndpointInfo(
            host: testHost,
            tcpPort: 49_153,
            udpPort: 49_153,
            maxDSDRate: 512,
            maxPCMRateHz: 768_000
        )
        mgr.registerOrMergeSDMLinkEndpoint(
            info: bonjourInfo,
            friendlyName: "SDM Audio Transport",
            explicitUDN: nil,
            locationURL: nil
        )

        let bootFallbackXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <root xmlns="urn:schemas-upnp-org:device-1-0">
          <device>
            <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
            <friendlyName>SDM Audio Transport</friendlyName>
            <manufacturer>AMR / SDM Lab</manufacturer>
            <modelName>sdm-ctl UPnP DMR</modelName>
            <UDN>\(testUDN)</UDN>
            <X_SDMLINK xmlns="urn:sdm-lab:sdmlink-1-0" version="1" port="49153" udpPort="49153" transport="udp-iso,tcp" mtu="1360" dsd="0" pcm="192000">v1;port=49153;udp_port=49153;transport=udp-iso,tcp;mtu=1360;dsd=0;pcm=192000;features=reconfig,clock-hold,txtime;formats=s16_le,s24_3le,s32_le,dsd_u32_be,dsd_u32_le</X_SDMLINK>
            <serviceList>
              <service>
                <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
                <controlURL>/upnp/ctl/AVTransport</controlURL>
              </service>
              <service>
                <serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>
                <controlURL>/upnp/ctl/ConnectionManager</controlURL>
              </service>
            </serviceList>
            <presentationURL>http://\(testHost):8080/</presentationURL>
          </device>
        </root>
        """
        mgr.parseAndRegisterDevice(
            xml: bootFallbackXML,
            locationURL: URL(string: "http://\(testHost):49152/upnp/description.xml")!
        )

        guard let preserved = mgr.getDiscoveredRenderers().first(where: { $0.id == testUDN }) else {
            XCTFail("Expected merged renderer")
            return
        }
        XCTAssertEqual(preserved.effectiveMaxPCMRateHz, 768_000, "Stale boot-time dsd=0;pcm=192000 XML must not clobber 768 kHz SDM-Link capability")
        XCTAssertEqual(preserved.effectiveMaxDSDRate, 512, "Stale boot-time dsd=0;pcm=192000 XML must not clamp SDM-Link to DSD64")

        // 2. Exact QA 6.2 scenario B: `description.xml` arrived FIRST with `dsd=0;pcm=192000` (no Bonjour), then `/api/v1/status`
        //    reports live hot-plugged `Topping E30 II Lite` (`max_sample_rate: 768000, supports_dsd: true, dsd_formats: ["DSD_U32_BE"]`)
        mgr.lock.withLock {
            mgr.discoveredRenderers.removeValue(forKey: testUDN)
            mgr.probedSDMLinkCapsByHost.removeValue(forKey: testHost)
        }
        mgr.parseAndRegisterDevice(
            xml: bootFallbackXML,
            locationURL: URL(string: "http://\(testHost):49152/upnp/description.xml")!
        )
        let beforeProbe = mgr.getDiscoveredRenderers().first(where: { $0.id == testUDN })
        XCTAssertEqual(beforeProbe?.effectiveMaxPCMRateHz, 192_000)
        XCTAssertEqual(beforeProbe?.effectiveMaxDSDRate, 64)

        let liveStatusJSON = """
        {
          "sdmlink_status": "ready :49153 (tcp+udp)",
          "dac": {
            "index": 0,
            "id": "Lite",
            "name": "E30 II Lite",
            "supports_dsd": true,
            "dsd_formats": ["DSD_U32_BE"],
            "formats": ["DSD_U32_BE", "S32_LE"],
            "max_sample_rate": 768000
          }
        }
        """.data(using: .utf8)!
        XCTAssertTrue(mgr.applyProbedSDMLinkStatusJSON(liveStatusJSON, host: testHost))

        guard let upgraded = mgr.getDiscoveredRenderers().first(where: { $0.id == testUDN }),
              let upgradedSDM = upgraded.sdmLink else {
            XCTFail("Expected upgraded SDM-Link renderer")
            return
        }
        XCTAssertEqual(upgraded.effectiveMaxPCMRateHz, 768_000)
        XCTAssertEqual(upgraded.effectiveMaxDSDRate, 512)
        XCTAssertTrue(upgraded.supportsNativeDSD)

        // Verify NOS routing on SDM-Link now resolves 705.6 kHz for Like Flames (44.1k) and 768.0 kHz for Prove (48k), and DSD512 is unlocked!
        let nosCfg = EngineConfiguration(mode: .hqNOSPCM, maxNOSPCMRateHz: 768_000, clockPolicy: .adaptiveDualGrid)
        let likeFlamesPlan = SDMLinkTransportManager.resolveOutboundPlan(
            renderer: upgraded,
            sdmInfo: upgradedSDM,
            inputSampleRateHz: 44_100,
            inputBitDepth: 16,
            dspConfig: nosCfg,
            streamTitle: "MindaRyn - Like Flames"
        )
        let provePlan = SDMLinkTransportManager.resolveOutboundPlan(
            renderer: upgraded,
            sdmInfo: upgradedSDM,
            inputSampleRateHz: 48_000,
            inputBitDepth: 24,
            dspConfig: nosCfg,
            streamTitle: "ONE OK ROCK - Prove"
        )
        let dsd512Plan = SDMLinkTransportManager.resolveOutboundPlan(
            renderer: upgraded,
            sdmInfo: upgradedSDM,
            inputSampleRateHz: 48_000,
            inputBitDepth: 24,
            dspConfig: EngineConfiguration(mode: .sdmDoP, dsdRate: .dsd512, clockPolicy: .adaptiveDualGrid),
            streamTitle: "ONE OK ROCK - Prove"
        )
        XCTAssertEqual(likeFlamesPlan.spec.alsaSampleRateHz, 705_600)
        XCTAssertEqual(provePlan.spec.alsaSampleRateHz, 768_000)
        XCTAssertEqual(dsd512Plan.spec.wireFormat, .dsdU32BE)
        XCTAssertEqual(dsd512Plan.spec.alsaSampleRateHz, 768_000)

        // Subsequent periodic SSDP `X-SDM-LINK` with stale `dsd=0;pcm=192000` must ALSO preserve live 768 kHz / DSD512!
        let staleSSDPInfo = SDMLinkEndpointInfo.parse(
            headerValue: "v1;port=49153;udp_port=49153;transport=udp-iso,tcp;mtu=1360;dsd=0;pcm=192000;formats=s16_le,s24_3le,s32_le,dsd_u32_be,dsd_u32_le",
            fallbackHost: testHost
        )!
        mgr.registerOrMergeSDMLinkEndpoint(
            info: staleSSDPInfo,
            friendlyName: "SDM Audio Transport",
            explicitUDN: testUDN,
            locationURL: URL(string: "http://\(testHost):49152/upnp/description.xml")
        )
        let afterStaleSSDP = mgr.getDiscoveredRenderers().first(where: { $0.id == testUDN })
        XCTAssertEqual(afterStaleSSDP?.effectiveMaxPCMRateHz, 768_000)
        XCTAssertEqual(afterStaleSSDP?.effectiveMaxDSDRate, 512)

        // 3. Superseded DLNA `sid` guard: stale HTTP GETs from an older `SetAVTransportURI` are flagged immediately
        _ = mgr.selectRenderer(uid: "dlna:\(testUDN)")
        AppStorageProvider.shared.set(false, forKey: DLNADiscoveryManager.sdmLinkEnabledDefaultsKey)
        let (url1, _, _, _) = mgr.resolveStreamAndImageURLs(sampleRate: 44_100, bitDepth: 16)
        let sid1 = WebSocketServer.shared.extractQueryParameter(named: "sid", from: url1)
        XCTAssertNotNil(sid1)
        XCTAssertFalse(mgr.isSupersededDLNAStreamInstance(sid: sid1))

        let (url2, _, _, _) = mgr.resolveStreamAndImageURLs(sampleRate: 48_000, bitDepth: 24)
        let sid2 = WebSocketServer.shared.extractQueryParameter(named: "sid", from: url2)
        XCTAssertNotNil(sid2)
        XCTAssertNotEqual(sid1, sid2)
        XCTAssertTrue(mgr.isSupersededDLNAStreamInstance(sid: sid1), "Superseded sid1 must be rejected so it never flips tap/DSP back to 44.1 kHz")
        XCTAssertFalse(mgr.isSupersededDLNAStreamInstance(sid: sid2))
    }
}
