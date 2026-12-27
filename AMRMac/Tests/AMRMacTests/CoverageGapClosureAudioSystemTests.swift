import AppKit
import AVFoundation
import CoreAudio
import Darwin
import Foundation
import XCTest
@testable import AMRMac

// MARK: - Ephemeral Loopback TCP Mock Amplifier Server (127.0.0.1:0)

private final class LoopbackRotelTCPServer: @unchecked Sendable {
    private var listenFD: Int32 = -1
    private let lock = NSLock()
    private var clientFDs: Set<Int32> = []
    private var isStopped = false
    private let queue = DispatchQueue(label: "com.amr.tests.loopback-rotel-server", qos: .userInitiated)
    private(set) var port: UInt16 = 0
    private(set) var receivedCommands: [String] = []

    func start() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "LoopbackRotelTCPServer", code: Int(errno))
        }
        var reuse: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "LoopbackRotelTCPServer", code: Int(errno))
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &addrLen)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    private func acceptLoop() {
        while true {
            let lfd = lock.withLock { isStopped ? -1 : listenFD }
            guard lfd >= 0 else { break }
            var cliAddr = sockaddr_in()
            var cliLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &cliAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(lfd, $0, &cliLen)
                }
            }
            guard cfd >= 0 else { break }
            var noSigPipe: Int32 = 1
            _ = Darwin.setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            let inserted = lock.withLock { () -> Bool in
                guard !isStopped else { return false }
                clientFDs.insert(cfd)
                return true
            }
            guard inserted else {
                Darwin.close(cfd)
                break
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(cfd)
            }
        }
    }

    private func handleClient(_ cfd: Int32) {
        var buf = [UInt8](repeating: 0, count: 512)
        while true {
            let n = Darwin.read(cfd, &buf, buf.count)
            guard n > 0 else { break }
            let chunk = String(decoding: buf[0..<n], as: UTF8.self)
            lock.withLock { receivedCommands.append(chunk) }

            var reply = ""
            if chunk.contains("get_current_power") || chunk.contains("get_volume") || chunk.contains("get_mute_status") || chunk.contains("power?") || chunk.contains("volume?") || chunk.contains("mute?") {
                reply += "power=on$volume=36$mute=off$"
            }
            if chunk.contains("power_on!") {
                reply += "power=on$"
            }
            if chunk.contains("power_off!") {
                reply += "power=standby$"
            }
            if chunk.contains("mute_on!") {
                reply += "mute=on$"
            }
            if chunk.contains("mute_off!") {
                reply += "mute=off$"
            }
            if let range = chunk.range(of: #"vol_[0-9]+!"#, options: .regularExpression) {
                let token = String(chunk[range])
                let digits = token.filter(\.isNumber)
                if let v = Int(digits) {
                    reply += String(format: "volume=%02d$", v)
                }
            }
            if !reply.isEmpty {
                let bytes = Array(reply.utf8)
                _ = Darwin.write(cfd, bytes, bytes.count)
            }
        }
        let shouldClose = lock.withLock { clientFDs.remove(cfd) != nil }
        if shouldClose {
            Darwin.close(cfd)
        }
    }

    func pushStatusToAllClients(_ payload: String) {
        let fds = lock.withLock { Array(clientFDs) }
        let bytes = Array(payload.utf8)
        for fd in fds where fd >= 0 {
            _ = Darwin.write(fd, bytes, bytes.count)
        }
    }

    func stop() {
        let (lfd, cfds) = lock.withLock { () -> (Int32, [Int32]) in
            isStopped = true
            let l = listenFD
            listenFD = -1
            let c = Array(clientFDs)
            clientFDs.removeAll()
            return (l, c)
        }
        if lfd >= 0 {
            _ = Darwin.shutdown(lfd, SHUT_RDWR)
            Darwin.close(lfd)
        }
        for c in cfds where c >= 0 {
            _ = Darwin.shutdown(c, SHUT_RDWR)
            Darwin.close(c)
        }
    }
}

// MARK: - Audio, DSP, DLNA, BitPerfectLogMonitor, ExternalAmp, WLED, Logger & Settings Tests

final class CoverageGapClosureAudioSystemTests: XCTestCase {

    override func tearDown() {
        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = nil
        BoundedNoRedirectHTTPClient.shared.mockFetchHandlerForTesting = nil
        RoomAcousticService.shared.stopTestSignal()
        DLNADiscoveryManager.shared.stopBluOSStatusMonitoring()
        DLNADiscoveryManager.shared.deselectRenderer()
        super.tearDown()
    }

    // MARK: - Helpers: Synthetic WAV & DSF Reference Files

    private static func makeTempStereoWAV(at url: URL, sampleRate: Double = 44_100.0, frames: AVAudioFrameCount = 4_096) throws {
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames),
              let ch = buf.floatChannelData else {
            throw NSError(domain: "CoverageAudioTests", code: -10)
        }
        buf.frameLength = frames
        for i in 0..<Int(frames) {
            let phase = Double(i) * 2.0 * .pi * 997.0 / sampleRate
            ch[0][i] = Float(0.25 * sin(phase))
            ch[1][i] = Float(0.25 * cos(phase))
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buf)
    }

    private static func makeTempSonyDSF(at url: URL, dsdRateHz: UInt32 = 2_822_400, blockSize: UInt32 = 4096) throws {
        let payloadBytes = Int(blockSize) * 2
        let totalFileSize = UInt64(92 + payloadBytes)
        var d = Data()
        func appendLE32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func appendLE64(_ v: UInt64) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        // 'DSD ' chunk (28 bytes)
        d.append(contentsOf: Array("DSD ".utf8))
        appendLE64(28)
        appendLE64(totalFileSize)
        appendLE64(0)
        // 'fmt ' chunk (52 bytes)
        d.append(contentsOf: Array("fmt ".utf8))
        appendLE64(52)
        appendLE32(1)          // format version
        appendLE32(0)          // format ID: DSD raw
        appendLE32(2)          // channel type: stereo
        appendLE32(2)          // channel num: 2
        appendLE32(dsdRateHz)  // sampling frequency (offset 56)
        appendLE32(1)          // bits per sample: 1
        appendLE64(UInt64(blockSize) * 8) // sample count per channel
        appendLE32(blockSize)  // block size per channel (offset 68)
        appendLE32(0)          // reserved
        // 'data' chunk header (12 bytes)
        d.append(contentsOf: Array("data".utf8))
        appendLE64(UInt64(12 + payloadBytes)) // offset 84
        // Alternating 0x69 / 0x96 zero-DC DSD bitstream
        var block = [UInt8](repeating: 0x69, count: payloadBytes)
        for idx in stride(from: 1, to: payloadBytes, by: 2) {
            block[idx] = 0x96
        }
        d.append(contentsOf: block)
        try d.write(to: url)
    }

    // MARK: - 1. Network UPnP SDM/NOS DSP Pipeline, RealtimeWorker, Pink Noise, RingBuffers & LocalAudioFileSource

    func testAudioEngineNetworkPipelinesRealtimeWorkerAndLocalReferenceReaders() async throws {
        let origConfig = AudioEngineController.shared.currentConfigurationSnapshot()

        BoundedNoRedirectHTTPClient.shared.mockFetchHandlerForTesting = { req in
            let url = req.url ?? URL(string: "http://192.168.88.50:49152")!
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
            return (Data("<ok/>".utf8), resp, nil)
        }

        let naaUID = "uuid:amr-naa-nanopi-neo3-test"
        let naaRenderer = DiscoveredDLNARenderer(
            id: naaUID,
            friendlyName: "AMR NAA NanoPi NEO3 (upmpdcli)",
            manufacturer: "FriendlyELEC",
            modelName: "NanoPi NEO3",
            locationURL: URL(string: "http://192.168.88.50:49152/description.xml")!,
            avTransportControlURL: URL(string: "http://192.168.88.50:49152/AVTransport/ctrl")!,
            renderingControlURL: URL(string: "http://192.168.88.50:49152/RenderingControl/ctrl")!,
            connectionManagerControlURL: URL(string: "http://192.168.88.50:49152/ConnectionManager/ctrl")!,
            isBluOS: false,
            bluOSBaseURL: nil,
            supportsNativeDSD: true,
            preferredDSDContainer: .dff,
            preferredDSDMimeType: "audio/x-dff",
            supportsHiResNOS: true,
            sinkProtocolInfo: "http-get:*:audio/x-dff:*,http-get:*:audio/x-dsf:*,http-get:*:audio/wav:*",
            lastSeen: Date()
        )
        DLNADiscoveryManager.shared.registerDevice(naaRenderer)
        _ = DLNADiscoveryManager.shared.selectRenderer(uid: "dlna:\(naaUID)")

        let chunkLock = NSLock()
        nonisolated(unsafe) var dffBytes = 0
        nonisolated(unsafe) var dsfBytes = 0
        nonisolated(unsafe) var pcmBytes = 0

        let dffSubID = UUID()
        let dsfSubID = UUID()
        let pcmSubID = UUID()

        AudioEngineController.shared.addNetworkDSPStreamSubscriber(id: dffSubID, format: .dsdiff) { chunk in
            chunkLock.withLock { dffBytes += chunk.count }
        }
        AudioEngineController.shared.addNetworkDSPStreamSubscriber(id: dsfSubID, format: .dsf) { chunk in
            chunkLock.withLock { dsfBytes += chunk.count }
        }

        defer {
            AudioEngineController.shared.removeNetworkDSPStreamSubscriber(id: dffSubID)
            AudioEngineController.shared.removeNetworkDSPStreamSubscriber(id: dsfSubID)
            AudioEngineController.shared.removeNetworkDSPStreamSubscriber(id: pcmSubID)
        }

        // A. Start UPnP Native DSD128 SDM7 pipeline (exercises worker thread, .dff + .dsf accumulators, live params, standby)
        var sdmCfg = EngineConfiguration()
        sdmCfg.mode = .sdmDoP
        sdmCfg.dsdRate = .dsd128
        sdmCfg.profile = .balanced
        sdmCfg.trellisOrder = .m4
        sdmCfg.clockPolicy = .strictSACD44k1
        sdmCfg.headroomDB = -3.5
        sdmCfg.ispProtectionEnabled = true
        await AudioEngineController.shared.updateConfiguration(sdmCfg, inputSampleRateHz: 48_000)
        await AudioEngineController.shared.ensureNetworkPipelineReady(inputSampleRateHz: 48_000)

        let blockN = 2048
        var leftBlock = [Float](repeating: 0, count: blockN)
        var rightBlock = [Float](repeating: 0, count: blockN)
        var interleavedBlock = [Float](repeating: 0, count: blockN * 2)
        for i in 0..<blockN {
            let s = Float(0.30 * sin(Double(i) * 2.0 * .pi * 1000.0 / 48_000.0))
            let c = Float(0.30 * cos(Double(i) * 2.0 * .pi * 1000.0 / 48_000.0))
            leftBlock[i] = s
            rightBlock[i] = c
            interleavedBlock[i * 2] = s
            interleavedBlock[i * 2 + 1] = c
        }

        for _ in 0..<4 {
            leftBlock.withUnsafeBufferPointer { lPtr in
                rightBlock.withUnsafeBufferPointer { rPtr in
                    AudioEngineController.shared.feedPlanarFloat32FromTap(
                        left: lPtr.baseAddress!,
                        right: rPtr.baseAddress!,
                        frames: blockN,
                        peakAbs: 0.30
                    )
                }
            }
        }
        interleavedBlock.withUnsafeBufferPointer { iPtr in
            AudioEngineController.shared.feedInterleavedFloat32FromTap(
                interleaved: iPtr.baseAddress!,
                frames: blockN,
                channels: 2,
                peakAbs: 0.30
            )
        }

        try? await Task.sleep(nanoseconds: 140_000_000)

        // Live in-place parameter update without restarting worker (`needsHardwareRestart == false`)
        sdmCfg.profile = .superWide
        sdmCfg.trellisOrder = .m1
        sdmCfg.isiRegularizerEnabled = true
        sdmCfg.headroomDB = -4.0
        await AudioEngineController.shared.updateConfiguration(sdmCfg)
        AudioEngineController.shared.requestDiscontinuityFlush()

        leftBlock.withUnsafeBufferPointer { lPtr in
            rightBlock.withUnsafeBufferPointer { rPtr in
                AudioEngineController.shared.feedPlanarFloat32FromTap(
                    left: lPtr.baseAddress!,
                    right: rPtr.baseAddress!,
                    frames: blockN,
                    peakAbs: 0.30
                )
            }
        }
        try? await Task.sleep(nanoseconds: 90_000_000)

        // Feed > 20,000 zero frames to trigger silent standby entry on worker thread, then wake up with signal
        for _ in 0..<12 {
            AudioEngineController.shared.feedZeroFramesFromTap(frames: 2048)
        }
        try? await Task.sleep(nanoseconds: 90_000_000)
        // Zero-peak call while in standby should return fast, then non-zero wakes it
        leftBlock.withUnsafeBufferPointer { lPtr in
            rightBlock.withUnsafeBufferPointer { rPtr in
                AudioEngineController.shared.feedPlanarFloat32FromTap(
                    left: lPtr.baseAddress!,
                    right: rPtr.baseAddress!,
                    frames: 256,
                    peakAbs: 0.0
                )
                AudioEngineController.shared.feedPlanarFloat32FromTap(
                    left: lPtr.baseAddress!,
                    right: rPtr.baseAddress!,
                    frames: blockN,
                    peakAbs: 0.30
                )
            }
        }

        // Calibrated Pink Noise into active network DSP pipeline (zero physical speaker output)
        let testClientID = UUID()
        RoomAcousticService.shared.startTestSignal(durationSeconds: 6.0, initiatingClientID: testClientID)
        XCTAssertTrue(RoomAcousticService.shared.isTestSignalPlaying)
        try? await Task.sleep(nanoseconds: 90_000_000)
        RoomAcousticService.shared.stopTestSignalIfInitiatedBy(clientID: UUID()) // non-matching client ID leaves it running
        XCTAssertTrue(RoomAcousticService.shared.isTestSignalPlaying)
        RoomAcousticService.shared.stopTestSignalIfInitiatedBy(clientID: testClientID)
        XCTAssertFalse(RoomAcousticService.shared.isTestSignalPlaying)

        let pink16 = RoomAcousticService.shared.makePinkNoiseWAVChunk(sampleRate: 44_100, bitDepth: 16, frameCount: 128)
        let pink24 = RoomAcousticService.shared.makePinkNoiseWAVChunk(sampleRate: 48_000, bitDepth: 24, frameCount: 128)
        XCTAssertEqual(pink16.count, 128 * 4)
        XCTAssertEqual(pink24.count, 128 * 6)

        // Dynamic source rate changes on active network pipeline
        AudioEngineController.shared.requestSourceSampleRateChange(96_000.0)
        await AudioEngineController.shared.notifySourceSampleRateChanged(44_100.0)

        // B. Switch network UPnP pipeline to HQ NOS PCM (`.pcm24LE` subscriber + live NOS shaper/ZOH update)
        AudioEngineController.shared.removeNetworkDSPStreamSubscriber(id: dffSubID)
        AudioEngineController.shared.removeNetworkDSPStreamSubscriber(id: dsfSubID)
        AudioEngineController.shared.addNetworkDSPStreamSubscriber(id: pcmSubID, format: .pcm24LE) { chunk in
            chunkLock.withLock { pcmBytes += chunk.count }
        }

        var nosCfg = EngineConfiguration()
        nosCfg.mode = .hqNOSPCM
        nosCfg.maxNOSPCMRateHz = 352_800
        nosCfg.nosDitherMode = .lns15R2R20
        nosCfg.zohCompensationEnabled = true
        nosCfg.oversamplerBackend = .metalOverlapSave
        nosCfg.phaseMode = .linearPhase
        await AudioEngineController.shared.updateConfiguration(nosCfg, inputSampleRateHz: 44_100)

        for _ in 0..<3 {
            leftBlock.withUnsafeBufferPointer { lPtr in
                rightBlock.withUnsafeBufferPointer { rPtr in
                    AudioEngineController.shared.feedPlanarFloat32FromTap(
                        left: lPtr.baseAddress!,
                        right: rPtr.baseAddress!,
                        frames: blockN,
                        peakAbs: 0.30
                    )
                }
            }
        }
        try? await Task.sleep(nanoseconds: 100_000_000)

        // Live HQ NOS shaper & ZOH update without hardware restart
        nosCfg.nosDitherMode = .ns9R2R20
        nosCfg.zohCompensationEnabled = false
        await AudioEngineController.shared.updateConfiguration(nosCfg)
        leftBlock.withUnsafeBufferPointer { lPtr in
            rightBlock.withUnsafeBufferPointer { rPtr in
                AudioEngineController.shared.feedPlanarFloat32FromTap(
                    left: lPtr.baseAddress!,
                    right: rPtr.baseAddress!,
                    frames: blockN,
                    peakAbs: 0.30
                )
            }
        }
        try? await Task.sleep(nanoseconds: 80_000_000)

        let tel = AudioEngineController.shared.latestTelemetrySnapshot()
        XCTAssertTrue(tel.isRunning)

        // Suspend for non-DSD DLNA & return to Bit-Perfect Passthrough
        await AudioEngineController.shared.suspendForDLNARouting()
        await AudioEngineController.shared.updateConfiguration(origConfig)
        DLNADiscoveryManager.shared.deselectRenderer()

        let (gotDFF, gotDSF, gotPCM) = chunkLock.withLock { (dffBytes, dsfBytes, pcmBytes) }
        XCTAssertGreaterThan(gotDFF, 0)
        XCTAssertGreaterThan(gotDSF, 0)
        XCTAssertGreaterThan(gotPCM, 0)

        // C. LocalAudioFileSource (.wav + Sony .dsf + error guards) & SPSC ring buffer FP64 conversion
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("amr-ref-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let wavURL = tmpDir.appendingPathComponent("ref44k.wav")
        let dsfURL = tmpDir.appendingPathComponent("ref64.dsf")
        let badDsfURL = tmpDir.appendingPathComponent("corrupt.dsf")
        try Self.makeTempStereoWAV(at: wavURL)
        try Self.makeTempSonyDSF(at: dsfURL)
        try Data("NOT_A_VALID_DSF_HEADER_0123456789".utf8).write(to: badDsfURL)

        let fileSource = LocalAudioFileSource()
        let floatRing = SPSCStereoFloatRingBuffer(capacityFrames: 8192)
        try fileSource.open(url: wavURL)
        XCTAssertFalse(fileSource.isNativeDSD)
        XCTAssertEqual(fileSource.sampleRateHz, 44_100)
        let readPCM = fileSource.readNextPCMChunk(into: floatRing, maxFrames: 1024)
        XCTAssertEqual(readPCM, 1024)

        var fp64L = [Double](repeating: 0, count: 512)
        var fp64R = [Double](repeating: 0, count: 512)
        var maxAbs = 0.0
        let converted = fp64L.withUnsafeMutableBufferPointer { lBuf in
            fp64R.withUnsafeMutableBufferPointer { rBuf in
                floatRing.readConvertedFP64(
                    intoLeft: lBuf.baseAddress!,
                    intoRight: rBuf.baseAddress!,
                    frameCount: 512,
                    linearGain: 0.5,
                    outMaxAbsSample: &maxAbs
                )
            }
        }
        XCTAssertEqual(converted, 512)
        XCTAssertGreaterThan(maxAbs, 0.05)
        let discarded = floatRing.discardAvailableForConsumer()
        XCTAssertEqual(discarded, 512)

        try fileSource.open(url: dsfURL)
        XCTAssertTrue(fileSource.isNativeDSD)
        XCTAssertEqual(fileSource.sampleRateHz, 2_822_400)
        let dopRing = SPSCAtomicRingBuffer(capacityWords: 16_384)
        var dopPacker = DoPPackerState()
        let dopFrames = fileSource.readNextDSFDoPWords(into: dopRing, dopPackerState: &dopPacker, maxDoPFrames: 4096)
        XCTAssertEqual(dopFrames, 2048)
        fileSource.close()

        XCTAssertThrowsError(try fileSource.open(url: badDsfURL))
    }

    // MARK: - 2. DLNADiscoveryManager Transport, BluOS, SSDP & SOAP 701 Retry via Mock HTTP

    func testDLNATransportBluOSAndUPnPLoopbackViaMockHTTP() throws {
        PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = false

        let reqLock = NSLock()
        nonisolated(unsafe) var firstSetURI701 = true
        nonisolated(unsafe) var recordedActions: [String] = []

        BoundedNoRedirectHTTPClient.shared.mockFetchHandlerForTesting = { req in
            let url = req.url ?? URL(string: "http://192.168.88.20:49152")!
            let path = url.path
            let soapAction = req.value(forHTTPHeaderField: "SOAPACTION") ?? ""

            reqLock.withLock {
                recordedActions.append("\(req.httpMethod ?? "GET") \(path) \(soapAction)")
            }

            let makeResp: (Int, String) -> (Data?, HTTPURLResponse?, Error?) = { code, body in
                let http = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/xml"])
                return (Data(body.utf8), http, nil)
            }

            if path == "/SyncStatus" {
                return makeResp(200, #"<SyncStatus name="Living Room NODE" brand="Bluesound" modelName="NODE X" mac="AA:BB:CC:11:22:33" volume="28" mute="0"/>"#)
            }
            if path == "/Volume" {
                return makeResp(200, #"<volume level="33" mute="0">33</volume>"#)
            }
            if path == "/Pause" || path == "/Play" {
                return makeResp(200, #"<state>pause</state>"#)
            }
            if path == "/description.xml" {
                let desc = """
                <?xml version="1.0"?>
                <root xmlns="urn:schemas-upnp-org:device-1-0">
                  <device>
                    <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
                    <friendlyName>AMR NAA Endpoint</friendlyName>
                    <manufacturer>AMR</manufacturer>
                    <modelName>upmpdcli</modelName>
                    <UDN>uuid:upnp-test-renderer-8820</UDN>
                    <serviceList>
                      <service>
                        <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
                        <controlURL>/AVTransport/ctrl</controlURL>
                      </service>
                      <service>
                        <serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>
                        <controlURL>/RenderingControl/ctrl</controlURL>
                      </service>
                      <service>
                        <serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>
                        <controlURL>/ConnectionManager/ctrl</controlURL>
                      </service>
                    </serviceList>
                  </device>
                </root>
                """
                return makeResp(200, desc)
            }
            if soapAction.contains("GetProtocolInfo") {
                let xml = """
                <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
                  <s:Body><u:GetProtocolInfoResponse xmlns:u="urn:schemas-upnp-org:service:ConnectionManager:1">
                    <Source></Source>
                    <Sink>http-get:*:audio/x-dff:*,http-get:*:audio/wav:*</Sink>
                  </u:GetProtocolInfoResponse></s:Body>
                </s:Envelope>
                """
                return makeResp(200, xml)
            }
            if soapAction.contains("SetAVTransportURI") {
                let shouldFail701 = reqLock.withLock { () -> Bool in
                    if firstSetURI701 {
                        firstSetURI701 = false
                        return true
                    }
                    return false
                }
                if shouldFail701 {
                    let fault = """
                    <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
                      <s:Body><s:Fault><detail><UPnPError><errorCode>701</errorCode></UPnPError></detail></s:Fault></s:Body>
                    </s:Envelope>
                    """
                    return makeResp(500, fault)
                }
                return makeResp(200, "<s:Envelope><s:Body><SetAVTransportURIResponse/></s:Body></s:Envelope>")
            }
            if soapAction.contains("GetVolume") {
                return makeResp(200, "<s:Envelope><s:Body><CurrentVolume>41</CurrentVolume></s:Body></s:Envelope>")
            }
            return makeResp(200, "<s:Envelope><s:Body><OK/></s:Body></s:Envelope>")
        }

        // 1. SSDP -> fetchDeviceDescription -> parseAndRegisterDevice -> probeRendererProtocolInfo
        let ssdpPacket = [
            "HTTP/1.1 200 OK",
            "LOCATION: http://192.168.88.20:49152/description.xml",
            "USN: uuid:upnp-test-renderer-8820::urn:schemas-upnp-org:device:MediaRenderer:1",
            "ST: urn:schemas-upnp-org:device:MediaRenderer:1",
            "", ""
        ].joined(separator: "\r\n")
        DLNADiscoveryManager.shared.processSSDPMessage(ssdpPacket, senderIP: "192.168.88.20")

        // Spoofed sender IP must be blocked by SSRF guard
        DLNADiscoveryManager.shared.processSSDPMessage(ssdpPacket, senderIP: "192.168.88.99")
        XCTAssertFalse(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://127.0.0.1:49152/desc.xml")!))
        XCTAssertFalse(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://169.254.169.254/latest")!))
        XCTAssertTrue(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://192.168.88.20:49152/desc.xml")!))

        var selectedUPnP: DiscoveredDLNARenderer?
        let upnpDeadline = Date().addingTimeInterval(1.5)
        while Date() < upnpDeadline {
            if let r = DLNADiscoveryManager.shared.selectRenderer(uid: "dlna:uuid:upnp-test-renderer-8820"),
               r.supportsNativeDSD {
                selectedUPnP = r
                break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        if selectedUPnP == nil {
            selectedUPnP = DLNADiscoveryManager.shared.selectRenderer(uid: "dlna:uuid:upnp-test-renderer-8820")
        }
        XCTAssertNotNil(selectedUPnP)
        XCTAssertEqual(selectedUPnP?.supportsNativeDSD, true)

        // UPnP Play triggers SetAVTransportURI (hits 701 fault -> Stop -> retry SetAVTransportURI -> Play!)
        let playExp = expectation(description: "UPnP play with 701 retry")
        DLNADiscoveryManager.shared.play(forceStreamRefresh: true) { ok, _ in
            XCTAssertTrue(ok)
            playExp.fulfill()
        }
        wait(for: [playExp], timeout: 3.0)

        let volExp = expectation(description: "UPnP SetVolume")
        DLNADiscoveryManager.shared.setVolume(45) { ok, _ in
            XCTAssertTrue(ok)
            volExp.fulfill()
        }
        wait(for: [volExp], timeout: 2.0)

        if let active = DLNADiscoveryManager.shared.getActiveRenderer() {
            DLNADiscoveryManager.shared.fetchUPnPRendererVolume(renderer: active, ignoreSuppressionWindow: true)
        }

        let muteExp = expectation(description: "UPnP SetMute")
        DLNADiscoveryManager.shared.setMute(true) { _, _ in muteExp.fulfill() }
        wait(for: [muteExp], timeout: 2.0)

        let unmuteExp = expectation(description: "UPnP Unmute")
        DLNADiscoveryManager.shared.setMute(false) { _, _ in unmuteExp.fulfill() }
        wait(for: [unmuteExp], timeout: 2.0)

        let pauseExp = expectation(description: "UPnP Pause")
        DLNADiscoveryManager.shared.pause { ok, _ in
            XCTAssertTrue(ok)
            pauseExp.fulfill()
        }
        wait(for: [pauseExp], timeout: 2.0)

        let stopExp = expectation(description: "UPnP Stop")
        DLNADiscoveryManager.shared.stop { ok, _ in
            XCTAssertTrue(ok)
            stopExp.fulfill()
        }
        wait(for: [stopExp], timeout: 2.0)

        // 2. BluOS Probe + BluOS Transport commands
        DLNADiscoveryManager.shared.probeBluOS(host: "192.168.88.21", port: 11000)
        var bluSelected: DiscoveredDLNARenderer?
        let bluDeadline = Date().addingTimeInterval(1.5)
        while Date() < bluDeadline {
            if let r = DLNADiscoveryManager.shared.selectRenderer(uid: "dlna:bluos:AABBCC112233") {
                bluSelected = r
                break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertNotNil(bluSelected)
        DLNADiscoveryManager.shared.stopBluOSStatusMonitoring()

        let bluVolExp = expectation(description: "BluOS volume")
        DLNADiscoveryManager.shared.setVolume(30) { ok, _ in
            XCTAssertTrue(ok)
            bluVolExp.fulfill()
        }
        wait(for: [bluVolExp], timeout: 2.0)

        if let blu = bluSelected {
            DLNADiscoveryManager.shared.fetchBluOSRendererVolumeOnce(renderer: blu)
            DLNADiscoveryManager.shared.handleBluOSVolumeFromXML(
                xml: "<status><volume>37</volume><mute>1</mute></status>",
                rendererID: blu.id,
                ignoreSuppressionWindow: true
            )
            DLNADiscoveryManager.shared.handleBluOSStateUpdate(state: "pause", service: "", notifyURL: "")
            DLNADiscoveryManager.shared.handleBluOSStateUpdate(state: "play", service: "Spotify", notifyURL: "")
            DLNADiscoveryManager.shared.stopSpecificRenderer(blu)
        }

        let bluPauseExp = expectation(description: "BluOS pause")
        DLNADiscoveryManager.shared.pausePlayback { ok, _ in
            XCTAssertTrue(ok)
            bluPauseExp.fulfill()
        }
        wait(for: [bluPauseExp], timeout: 2.0)

        let bluStopExp = expectation(description: "BluOS stop")
        DLNADiscoveryManager.shared.stopPlayback { ok, _ in
            XCTAssertTrue(ok)
            bluStopExp.fulfill()
        }
        wait(for: [bluStopExp], timeout: 2.0)

        DLNADiscoveryManager.shared.deselectRenderer()
        let actions = reqLock.withLock { recordedActions }
        XCTAssertTrue(actions.contains(where: { $0.contains("SetAVTransportURI") }))
        XCTAssertTrue(actions.contains(where: { $0.contains("SetVolume") }))
    }

    // MARK: - 3. Real Loopback TCP Socket Test for ExternalAmpTCPController

    func testExternalAmpTCPLoopbackSocketAndPowerLifecycle() async throws {
        let amp = ExternalAmpTCPController.shared
        let prevLock100 = PlaybackStateStore.shared.isVolumeLockedTo100
        let prevEnabled = amp.isEnabled
        let prevProfile = amp.profile
        let prevHost = amp.host
        let prevPort = amp.port
        let prevMaxCap = amp.maxVolumeCap

        let server = LoopbackRotelTCPServer()
        try server.start()

        defer {
            server.stop()
            amp.allowWarmupInTesting = false
            amp.customWarmupDurationOverrideForTesting = nil
            amp.updateConfiguration(
                profile: prevProfile,
                host: prevHost,
                port: prevPort,
                maxVolumeCap: prevMaxCap,
                isEnabled: prevEnabled
            )
            PlaybackStateStore.shared.isVolumeLockedTo100 = prevLock100
        }

        PlaybackStateStore.shared.isVolumeLockedTo100 = true

        // 1. Empty host validation & closed-port multi-attempt retry failure
        let emptyHostExp = expectation(description: "Empty host rejected")
        amp.testConnection(profile: .rotel, host: "   ", port: 9590, maxAttempts: 1) { ok, _ in
            XCTAssertFalse(ok)
            emptyHostExp.fulfill()
        }
        await fulfillment(of: [emptyHostExp], timeout: 2.0)

        let closedServer = LoopbackRotelTCPServer()
        try closedServer.start()
        let closedPort = closedServer.port
        closedServer.stop()

        let retryFailExp = expectation(description: "Closed port retries & fails")
        amp.testConnection(profile: .rotel, host: "127.0.0.1", port: closedPort, maxAttempts: 2, retryDelaySec: 0.05) { ok, _ in
            XCTAssertFalse(ok)
            retryFailExp.fulfill()
        }
        await fulfillment(of: [retryFailExp], timeout: 3.0)

        // 2. Live connection probe + persistent socket lifecycle on loopback Rotel server
        amp.updateConfiguration(
            profile: .rotel,
            host: "127.0.0.1",
            port: server.port,
            maxVolumeCap: 80,
            isEnabled: true
        )

        let probeOkExp = expectation(description: "Loopback Rotel TCP probe succeeds")
        amp.testConnection(profile: .rotel, host: "127.0.0.1", port: server.port, maxAttempts: 2, retryDelaySec: 0.05) { ok, msg in
            XCTAssertTrue(ok, "Expected probe success, got: \(msg)")
            probeOkExp.fulfill()
        }
        await fulfillment(of: [probeOkExp], timeout: 3.0)

        try? await Task.sleep(nanoseconds: 120_000_000)

        // Exercise volume, SoundCheck, stepVolume, mute, power, and fragmented push feedback from hardware knob
        amp.setVolume(42)
        amp.stepVolume(by: 2)
        amp.isSoundCheckEnabled = true
        amp.applyTrackSoundCheck(trackKey: "one ok rock:prove", gainDb: -4.2, crestFactorDb: 7.5)
        amp.updateLiveTrackDynamics(trackKey: "one ok rock:prove", crestFactorDb: 6.4, digitalSoundCheckAlreadyActive: false)
        amp.setMuted(true)
        amp.setMuted(false)
        amp.requestStatusPoll()
        try? await Task.sleep(nanoseconds: 90_000_000)

        server.pushStatusToAllClients("volume=48$mute=on$")
        server.pushStatusToAllClients("mute=off$power=standby$")
        for _ in 0..<50 {
            if amp.isPoweredOn == false { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(amp.isPoweredOn, false)

        // Auto-Wake with real short warm-up countdown, plus cancellation path
        amp.isAutoWakeOnPlayEnabled = true
        amp.allowWarmupInTesting = true
        amp.customWarmupDurationOverrideForTesting = 0.08
        let woke = await amp.ensurePoweredOnBeforePlayback()
        XCTAssertTrue(woke)
        XCTAssertEqual(amp.isPoweredOn, true)

        _ = amp.setPower(false, reason: "test-standby")
        amp.customWarmupDurationOverrideForTesting = 0.60
        let cancelTask = Task {
            await amp.ensurePoweredOnBeforePlayback()
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        amp.cancelPendingWarmupWait()
        let cancelledResult = await cancelTask.value
        XCTAssertFalse(cancelledResult)

        // Auto-idle standby timer fire
        _ = amp.setPower(true, reason: "test-on")
        amp.idleStandbySeconds = 60
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isUserPaused = true
        }
        amp.notifyPlaybackState(isPlaying: true)
        amp.notifyPlaybackState(isPlaying: false)
        amp.scheduleIdleStandbyTimerIfNeeded(resetStartTime: true, customTimeoutForTesting: 0.06)
        for _ in 0..<75 {
            if amp.isPoweredOn == false { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(amp.isPoweredOn, false)
    }

    // MARK: - 4. BitPerfectLogMonitor Stream Buffer, Parsers, Mid-Track Guard & ApplyFormat

    func testBitPerfectLogMonitorParsingFormatsAndApplyFormatBranches() {
        let mon = BitPerfectLogMonitor.shared
        let prevEnabled = mon.isEnabled
        defer {
            mon.isEnabled = prevEnabled
            PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = nil
            mon.queue.sync {
                mon.buffer.removeAll()
                mon.bufferReadOffset = 0
                mon.resetTrackState(trackKey: nil)
            }
        }

        mon.isEnabled = true
        var smartBeganFired = false
        var scheduledCutoff: Double?
        mon.onSmartTransitionBegan = { smartBeganFired = true }
        mon.onSmartTransitionScheduleDetected = { scheduledCutoff = $0 }
        defer {
            mon.onSmartTransitionBegan = nil
            mon.onSmartTransitionScheduleDetected = nil
        }

        mon.queue.sync {
            mon.resetTrackState(trackKey: "one ok rock:prove", catalogId: "1640000112")

            // Feed JSON log lines, CRLF lines, ignored lines, Smart Transition lines, Atmos, AAC -> ALAC upgrade
            let lines = [
                "Filtering the log data using \"process == 'Music'\"",
                "{\"eventMessage\":\"AUHAL default-output mDeviceSampleRate 48000\"}",
                "{\"eventMessage\":\"Observe transition start: 214.500\"}",
                "smartTransitionWillBegin - <ITMPAVItem: 0x100> (1) Prove [214.50s] -> <ITMPAVItem: 0x200> (2) Vandalize [0.01s]",
                "Input format: 6 ch, 48000 Hz, 'qec3'",
                "fpfs_ReportAudioPlaybackThroughFigLog: qaac [SampleRate 44100] [BitDepth 16]",
                "subaq_buildCAAudioQueue: Creating AudioQueue with format:'qlac', sampleRate:48000",
                "faq->srcASBD->mSampleRate 48000",
                "ACAppleLosslessDecoder Input format: 2 ch, 48000 Hz, alac from 24-bit",
                "fpfs_ReportAudioPlaybackThroughFigLog: qlac [SampleRate 96000] [BitDepth 0]",
                "Input format: 2 ch, 96000 Hz, alac (0x00000003)"
            ]
            let payload = lines.joined(separator: "\r\n") + "\r\n"
            mon.buffer.append(Data(payload.utf8))
            mon.drainBuffer()
        }

        XCTAssertTrue(smartBeganFired)
        XCTAssertEqual(scheduledCutoff ?? 0, 214.5, accuracy: 0.01)
        XCTAssertEqual(mon.currentDetectedSampleRate, 96_000.0)
        XCTAssertEqual(mon.currentDetectedBitDepth, 24)
        XCTAssertTrue(mon.currentIsLossless)

        // Test > 8192-byte partial buffer compaction & ALAC flag variants (1=16, 2=20, 4=32) + mid-track prebuffer isolation
        mon.queue.sync {
            mon.resetTrackState(trackKey: "ash da hero:judgement")
            mon.handleLine("Input format: 2 ch, 44100 Hz, alac (0x00000001)")
            mon.lockTimestamp = Date().addingTimeInterval(-8.0)
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.isUserPaused = false
                PlaybackStateStore.shared.lastSeekCommandTime = .distantPast
            }
            // Mid-track lossy next-track prebuffer (>5s after authoritative lossless lock)
            mon.handleLine("subaq_buildCAAudioQueue: Created new AudioQueue with format:'aac ', sampleRate:48000")
            mon.handleLine("Input format: 2 ch, 44100 Hz, 'aac'")
            mon.handleLine("Input format: 6 ch, 48000 Hz, 'ec-3'")

            let hugePadding = String(repeating: "x", count: 9_000)
            let partialNoNewline = "partial_tail_without_newline"
            mon.buffer.append(Data((hugePadding + "\n" + partialNoNewline).utf8))
            mon.drainBuffer()
            XCTAssertEqual(String(data: mon.buffer, encoding: .utf8), partialNoNewline)
            mon.buffer.removeAll()
            mon.bufferReadOffset = 0

            // Mid-playback (>2.2s into song) hardware switch suppression
            PlaybackRouter.shared.overrideIsTestingEnvironmentForTesting = false
            mon.lastResetTimestamp = Date().addingTimeInterval(-10.0)
            let playingTrack = TrackInfo(name: "Judgement", artist: "ASH DA HERO", album: "HYPERBEAT", duration: 220.0)
            let playingStatus = PlayerStatus(
                playerState: "playing",
                position: 18.0,
                duration: 220.0,
                volume: 100,
                shuffle: false,
                repeatMode: "off",
                playlist: "",
                isRadio: false,
                audioQuality: "44.1 kHz",
                isVolumeLockedTo100: true,
                track: playingTrack
            )
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.isStagingCloudTrack = false
                PlaybackStateStore.shared.lastKnownPosition = 18.0
                PlaybackStateStore.shared.lastPlayerStatusCache = (timestamp: Date(), status: playingStatus)
            }
            mon.confirmSampleRate(88_200.0, bitDepth: 24, isLossless: true, reason: "LateNonUpgradeTest")

            // Exercise applyFormat local & DLNA branches safely (CoreAudioDeviceManager.setFormat is XCTest-guarded)
            mon.applyFormat(rate: 96_000.0, bitDepth: 24)
        }

        XCTAssertTrue(mon.formatQualityString(rate: 192_000, bitDepth: 24, isLossless: true).contains("192"))
        XCTAssertTrue(mon.formatQualityString(rate: 44_100, bitDepth: 16, isLossless: true).contains("44.1"))
        XCTAssertFalse(mon.formatQualityString(rate: 48_000, bitDepth: 16, isLossless: false).isEmpty)
    }

    // MARK: - 5. DiagnosticLogger Rotation, AMRHiResBridgeManager, Permissions, WLED & SettingsWindow UI

    @MainActor
    func testDiagnosticLoggerMultiGenRotationWLEDBridgeAndSettingsWindowUI() async throws {
        // A. Isolated multi-generation DiagnosticLogger rotation & legacy migration
        let logTmp = FileManager.default.temporaryDirectory.appendingPathComponent("amr-log-rot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: logTmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: logTmp) }

        let legacyOld = logTmp.appendingPathComponent("amr.old.log")
        try Data("legacy rotated content\n".utf8).write(to: legacyOld)

        let logger = DiagnosticLogger(
            customDirectoryURL: logTmp,
            maxLogFileBytesOverride: 1024,
            maxBackupCountOverride: 3,
            storageKeyPrefix: "AMRTestRot_\(UUID().uuidString.prefix(8))",
            installStdioTeeAllowed: false
        )
        logger.isEnabled = true
        XCTAssertTrue(FileManager.default.fileExists(atPath: logger.archiveFileURL(index: 1).path))

        let chunkLine = String(repeating: "A", count: 380)
        for idx in 0..<14 {
            logger.appendDiagnosticLineForTesting("[\(idx)] \(chunkLine)")
        }
        let archivesBeforePrune = logger.rotatedArchiveURLs()
        XCTAssertLessThanOrEqual(archivesBeforePrune.count, 3)
        XCTAssertGreaterThanOrEqual(archivesBeforePrune.count, 2)
        XCTAssertFalse(logger.logFileSizeDescription().isEmpty)

        logger.updateRotationPolicy(maxFileSizeMB: 2, maxBackupCount: 1)
        XCTAssertEqual(logger.maxFileSizeMB, 2)
        XCTAssertEqual(logger.maxBackupCount, 1)
        XCTAssertTrue(logger.rotateNow())

        for i in 0..<35 {
            logger.logClientEvent(device: "iPhone\n15\tPro", level: "info", message: "Test event #\(i)")
        }
        for preset in LogRotationPreset.presets {
            XCTAssertFalse(preset.localizedTitle(isEn: true).isEmpty)
            XCTAssertFalse(preset.localizedTitle(isEn: false).isEmpty)
        }
        XCTAssertFalse(DiagnosticLogger.formatByteCount(0, isEn: true).isEmpty)
        XCTAssertFalse(DiagnosticLogger.formatByteCount(512, isEn: false).isEmpty)
        XCTAssertFalse(DiagnosticLogger.formatByteCount(20_480, isEn: true).isEmpty)
        XCTAssertFalse(DiagnosticLogger.formatByteCount(5_242_880, isEn: false).isEmpty)

        logger.openLogFile()
        logger.revealInFinder()
        logger.clearLog()
        logger.isEnabled = false

        // B. AMRHiResBridgeManager safe read-only bundle & version helpers + SystemPermissionsManager
        let fakeDriverURL = logTmp.appendingPathComponent("AMRHiResBridge.driver", isDirectory: true)
        let contentsDir = fakeDriverURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)
        let plistDict: [String: Any] = [
            "CFBundleShortVersionString": "1.0.1",
            "CFBundleVersion": "2",
            "AMRDriverSourceSHA256": AMRHiResBridgeManager.baselineBuild2SourceSHA256
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
        try plistData.write(to: contentsDir.appendingPathComponent("Info.plist"))

        let parsedVer = AMRHiResBridgeManager.readDriverVersionInfo(at: fakeDriverURL)
        XCTAssertEqual(parsedVer?.shortVersion, "1.0.1")
        XCTAssertEqual(parsedVer?.buildNumber, 2)
        if let v = parsedVer {
            let legacyBuild2 = AMRHiResBridgeManager.DriverVersionInfo(shortVersion: "1.0.1", buildNumber: 2, sourceSHA256: nil)
            let newHash = AMRHiResBridgeManager.DriverVersionInfo(shortVersion: "1.0.2", buildNumber: 3, sourceSHA256: "deadbeef")
            XCTAssertFalse(AMRHiResBridgeManager.isDriverUpdateRequired(installed: v, bundled: v))
            XCTAssertFalse(AMRHiResBridgeManager.isDriverUpdateRequired(installed: legacyBuild2, bundled: v))
            XCTAssertTrue(AMRHiResBridgeManager.isDriverUpdateRequired(installed: v, bundled: newHash))
        }
        AMRHiResBridgeManager.shared.invalidateBridgeLookupCache()
        _ = AMRHiResBridgeManager.lookupRawCoreAudioOutputDeviceID(byUID: "nonexistent.uid.for.test")
        _ = AMRHiResBridgeManager.shared.locateBundledDriverURL()
        _ = AMRHiResBridgeManager.shared.resolveUIState()

        let permSnap = SystemPermissionsManager.shared.currentSnapshotWithoutPrompting()
        _ = permSnap
        XCTAssertFalse(SystemPermissionsManager.shared.formattedStatusLine(isEn: true).isEmpty)
        XCTAssertFalse(SystemPermissionsManager.shared.formattedStatusLine(isEn: false).isEmpty)

        // C. WLEDDDPController modes, cover palette & settings dictionary
        let prevWled = WLEDDDPController.shared.getSettingsDictionary()
        defer {
            _ = WLEDDDPController.shared.updateSettings(
                enabled: prevWled["enabled"] as? Bool ?? false,
                ip: prevWled["ip"] as? String ?? "",
                mode: prevWled["mode"] as? String ?? "vu_center",
                ledCount: prevWled["led_count"] as? Int ?? 120,
                brightness: prevWled["brightness"] as? Double ?? 0.85,
                idleAutoOffSeconds: prevWled["idle_auto_off_seconds"] as? Int ?? 60
            )
        }
        WLEDDDPController.shared.updateCoverPalette(
            ambientRGB: [[240, 60, 110], [40, 130, 250], [250, 190, 40], [30, 220, 150]],
            spatialZones: Array(repeating: [220, 80, 140], count: 16)
        )
        for mode in ["vu_center", "shockwave", "harmonic", "supernova", "prism_center", "duet_wings", "spectrum", "breathing", "ambilight", "static", "off"] {
            _ = WLEDDDPController.shared.updateSettings(
                enabled: mode != "off",
                ip: "127.0.0.1",
                mode: mode,
                ledCount: 90,
                brightness: 0.75,
                idleAutoOffSeconds: 30
            )
            WLEDDDPController.shared.notifyPlaybackActiveIfNeeded()
        }

        // D. @MainActor SettingsWindow tabs, Signal Path sheet & action handlers
        let prevTopoCatalog = SignalPathTopologyStore.shared.catalogSnapshot
        let prevBitPerfect = BitPerfectLogMonitor.shared.isEnabled
        let prevMutingGuard = CoreAudioDeviceManager.shared.isMutingGuardEnabled
        let prevDeClip = MasteringRestorationService.shared.deClipMode
        let prevDeEsser = MasteringRestorationService.shared.deEsserMode
        let prevDRC = LateNightDRCService.shared.mode
        defer {
            SignalPathTopologyStore.shared.replaceCatalog(prevTopoCatalog)
            BitPerfectLogMonitor.shared.isEnabled = prevBitPerfect
            CoreAudioDeviceManager.shared.isMutingGuardEnabled = prevMutingGuard
            MasteringRestorationService.shared.setDeClipMode(prevDeClip)
            MasteringRestorationService.shared.setDeEsserMode(prevDeEsser)
            LateNightDRCService.shared.setMode(prevDRC)
        }

        let win = SettingsWindow.shared
        for tab in SettingsTab.allCases {
            win.selectTab(tab, animated: false)
        }
        win.refreshState()

        // Playback tab handlers
        win.selectTab(.playback, animated: false)
        if let bpSwitch = win.bitPerfectSwitch {
            bpSwitch.state = NSControl.StateValue.on
            win.bitPerfectToggled(bpSwitch)
        }
        if let guardSwitch = win.dacMutingGuardSwitch {
            guardSwitch.state = NSControl.StateValue.on
            win.dacMutingGuardToggled(guardSwitch)
        }
        if let guardPop = win.dacMutingGuardPopUp, guardPop.numberOfItems > 1 {
            guardPop.selectItem(at: 1)
            win.dacMutingGuardDurationChanged(guardPop)
        }
        if let srPop = win.sampleRatePopUp, srPop.numberOfItems > 0 {
            srPop.selectItem(at: 0)
            win.sampleRateSelectionChanged(srPop)
        }

        // Signal Path topology sheet lifecycle
        win.openSignalPathConfigClicked()
        win.signalPathDacOverrideField?.stringValue = "LAiV Harmony DAC 2"
        win.signalPathDacConnField?.stringValue = "I²S LVDS"
        win.signalPathDacOverrideEditingEnded()
        if let rolePop = win.signalPathNewRolePopUp, rolePop.numberOfItems > 1 {
            rolePop.selectItem(at: 1)
            win.signalPathNewRoleChanged(rolePop)
        }
        win.signalPathNewNameField?.stringValue = "Singxer SU-6"
        win.addSignalPathNodeClicked()
        win.signalPathNewNameField?.stringValue = "Holo Serene"
        win.addSignalPathNodeClicked()
        let nodesAfterAdd = SignalPathTopologyStore.shared.current.nodes
        XCTAssertGreaterThanOrEqual(nodesAfterAdd.count, 2)
        if let secondID = nodesAfterAdd.last?.id {
            let dummyBtn = NSButton()
            dummyBtn.identifier = NSUserInterfaceItemIdentifier(secondID)
            dummyBtn.state = .off
            win.moveSignalPathNodeUpClicked(dummyBtn)
            win.moveSignalPathNodeDownClicked(dummyBtn)
            win.toggleSignalPathNodeClicked(dummyBtn)
            win.removeSignalPathNodeClicked(dummyBtn)
        }
        win.resetSignalPathTopologyClicked()
        win.saveAndCloseSignalPathSheet()

        // DSP & Pre-DSP tab handlers
        win.selectTab(.dsp, animated: false)
        if let deClipPop = win.dspDeClipPopUp, deClipPop.numberOfItems > 1 {
            deClipPop.selectItem(at: 1)
            win.dspDeClipModeChanged(deClipPop)
        }
        if let deEsserPop = win.dspDeEsserPopUp, deEsserPop.numberOfItems > 1 {
            deEsserPop.selectItem(at: 1)
            win.dspDeEsserModeChanged(deEsserPop)
        }
        if let drcPop = win.dspLateNightPopUp, drcPop.numberOfItems > 1 {
            drcPop.selectItem(at: 1)
            win.dspLateNightModeChanged(drcPop)
        }
        win.dspSettingsControlChanged(nil)

        // Advanced tab handlers
        win.selectTab(.advanced, animated: false)
        win.refreshCloudSyncStatusLabel()
        win.copyUpnpUrlClicked()
        if let rotPop = win.fileLoggingRotationPopUp, rotPop.numberOfItems > 0 {
            rotPop.selectItem(at: 0)
            win.fileLoggingRotationChanged(rotPop)
        }
        win.window?.orderOut(nil)
    }
}
