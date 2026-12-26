//
//  DLNADiscoveryTests.swift
//  AMRMacTests
//
//  Tests for DLNA MediaRenderer discovery, anti-self-discovery filtering,
//  and Mock DLNA Renderer Server functionality.
//

import Network
import XCTest
@testable import AMRMac

final class DLNADiscoveryTests: XCTestCase {

    override func setUp() {
        super.setUp()
        // Save current user default
        AppStorageProvider.shared.removeObject(forKey: DLNADiscoveryManager.defaultsKey)
    }

    override func tearDown() {
        DLNADiscoveryManager.shared.stop()
        super.tearDown()
    }

    // MARK: - Anti-Self-Discovery Filter Tests

    func testAntiSelfDiscoveryFilterByUDN() {
        let manager = DLNADiscoveryManager.shared
        let selfUDN = SSDPService.shared.deviceUDN
        let selfUUID = SSDPService.shared.deviceUUID

        XCTAssertTrue(manager.isSelfDevice(udn: selfUDN, location: nil, friendlyName: "Some Name"),
                      "Must filter device matching exact self UDN")
        XCTAssertTrue(manager.isSelfDevice(udn: "uuid:\(selfUUID)::urn:schemas-upnp-org:device:MediaRenderer:1", location: nil, friendlyName: ""),
                      "Must filter device containing self UUID in USN/UDN")
    }

    func testAntiSelfDiscoveryFilterByLocationPort8090() {
        let manager = DLNADiscoveryManager.shared
        let localURL1 = URL(string: "http://127.0.0.1:8090/description.xml")!
        let localURL2 = URL(string: "http://localhost:8090/description.xml")!

        XCTAssertTrue(manager.isSelfDevice(udn: "uuid:random-other-device", location: localURL1, friendlyName: "Random"),
                      "Must filter device located at localhost:8090 (AMR's own UPnP server)")
        XCTAssertTrue(manager.isSelfDevice(udn: "uuid:random-other-device", location: localURL2, friendlyName: "Random"),
                      "Must filter device located at localhost:8090")
    }

    func testAntiSelfDiscoveryFilterByFriendlyName() {
        let manager = DLNADiscoveryManager.shared
        let selfName = SSDPService.shared.friendlyName

        XCTAssertTrue(manager.isSelfDevice(udn: "uuid:random", location: nil, friendlyName: selfName),
                      "Must filter device with identical friendly name")
    }

    func testAntiSelfDiscoveryAllowsExternalDevice() {
        let manager = DLNADiscoveryManager.shared
        let extURL = URL(string: "http://192.168.1.155:11000/description.xml")!

        XCTAssertFalse(manager.isSelfDevice(udn: "uuid:bluesound-node-nano-12345", location: extURL, friendlyName: "Bluesound NODE NANO"),
                       "External Bluesound streamer must NOT be filtered")
    }

    // MARK: - XML Parsing & Registration Tests

    func testParseAndRegisterBluesoundNanoXML() {
        let manager = DLNADiscoveryManager.shared
        let location = URL(string: "http://192.168.1.55:8095/mock/description.xml")!

        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <root xmlns="urn:schemas-upnp-org:device-1-0">
          <device>
            <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
            <friendlyName>Living Room NODE NANO</friendlyName>
            <manufacturer>Bluesound</manufacturer>
            <modelName>NODE NANO</modelName>
            <UDN>uuid:node-nano-real-001</UDN>
            <serviceList>
              <service>
                <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
                <controlURL>/AVTransport/control</controlURL>
              </service>
              <service>
                <serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>
                <controlURL>/RenderingControl/control</controlURL>
              </service>
            </serviceList>
          </device>
        </root>
        """

        manager.parseAndRegisterDevice(xml: xml, locationURL: location)

        let renderers = manager.getDiscoveredRenderers()
        guard let device = renderers.first(where: { $0.id == "uuid:node-nano-real-001" }) else {
            XCTFail("Failed to register Bluesound device from XML")
            return
        }

        XCTAssertEqual(device.friendlyName, "Living Room NODE NANO")
        XCTAssertEqual(device.manufacturer, "Bluesound")
        XCTAssertEqual(device.modelName, "NODE NANO")
        XCTAssertEqual(device.avTransportControlURL?.absoluteString, "http://192.168.1.55:8095/AVTransport/control")

        let dict = device.dictionary
        XCTAssertEqual(dict["type"] as? String, "dlna")
        XCTAssertEqual(dict["icon"] as? String, "network")
        XCTAssertEqual(dict["manufacturer"] as? String, "Bluesound")
        XCTAssertEqual(dict["model"] as? String, "NODE NANO")
        XCTAssertEqual(dict["currentSampleRate"] as? Double, 192000.0)
    }

    func testSelfAMRInstanceIgnoredDuringParse() {
        let manager = DLNADiscoveryManager.shared
        let selfLocation = URL(string: "http://127.0.0.1:8090/description.xml")!
        let escapedFriendly = SSDPService.shared.friendlyName.replacingOccurrences(of: "&", with: "&amp;")
        let selfXML = """
        <?xml version="1.0" encoding="utf-8"?>
        <root xmlns="urn:schemas-upnp-org:device-1-0">
          <device>
            <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
            <friendlyName>\(escapedFriendly)</friendlyName>
            <manufacturer>AMR — Audio &amp; Music Remote</manufacturer>
            <modelName>AMR-UPnP</modelName>
            <UDN>\(SSDPService.shared.deviceUDN)</UDN>
          </device>
        </root>
        """

        let countBefore = manager.getDiscoveredCount()
        manager.parseAndRegisterDevice(xml: selfXML, locationURL: selfLocation)
        let countAfter = manager.getDiscoveredCount()

        XCTAssertEqual(countBefore, countAfter, "AMR's own instance must be rejected during parse")
    }

    // MARK: - Integration with Audio Devices List

    func testDLNADevicesIncludedInAudioDevicesListWhenEnabled() {
        let manager = DLNADiscoveryManager.shared

        // When disabled
        manager.setEnabled(false)
        XCTAssertFalse(manager.isEnabled)

        // When enabled
        manager.setEnabled(true)
        XCTAssertTrue(manager.isEnabled)

        // Register a mock device
        let testDev = DiscoveredDLNARenderer(
            id: "uuid:test-wiim-pro-001",
            friendlyName: "Office WiiM Pro",
            manufacturer: "Linkplay",
            modelName: "WiiM Pro",
            locationURL: URL(string: "http://192.168.1.120:49152/description.xml")!
        )
        manager.registerDevice(testDev)

        let devices = manager.getDiscoveredDevices()
        XCTAssertTrue(devices.contains(where: { ($0["uid"] as? String) == "dlna:uuid:test-wiim-pro-001" }))
        XCTAssertEqual(devices.first?["name"] as? String, "Office WiiM Pro")
        XCTAssertEqual(devices.first?["type"] as? String, "dlna")
    }

    // MARK: - Local Action Debounce Tracking

    func testLocalActionDebounceTiming() {
        let manager = DLNADiscoveryManager.shared

        manager.markLocalAction()
        let elapsedImmediately = manager.timeSinceLastLocalAction()
        XCTAssertLessThan(elapsedImmediately, 0.5, "Elapsed time right after markLocalAction should be < 0.5s")

        // Wait a tiny bit
        Thread.sleep(forTimeInterval: 0.05)
        let elapsedAfter = manager.timeSinceLastLocalAction()
        XCTAssertGreaterThanOrEqual(elapsedAfter, 0.04, "Elapsed time should track real elapsed duration")
    }

    func testResolveStreamAndImageURLs() {
        let manager = DLNADiscoveryManager.shared
        let (streamURL, imageURL, title, metadata) = manager.resolveStreamAndImageURLs(sampleRate: 96000)

        XCTAssertTrue(streamURL.contains("/stream/live.wav?rate=96000&bits=24&t="))
        XCTAssertFalse(imageURL.isEmpty)
        XCTAssertFalse(title.isEmpty)
        XCTAssertTrue(metadata.contains("<DIDL-Lite"))
        XCTAssertTrue(metadata.contains("<upnp:albumArtURI>"))
    }

    // MARK: - SSRF & Origin Hardening Tests

    func testAllowedLANRendererURLBlocksSSRFAndSenderSpoofing() {
        // Valid LAN literal URLs
        XCTAssertTrue(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://192.168.1.55:8095/desc.xml")!))
        XCTAssertTrue(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://10.10.30.16:49152/desc.xml")!, expectedSenderIP: "10.10.30.16"))
        XCTAssertTrue(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://172.20.0.15:1400/xml/device_description.xml")!))
        XCTAssertTrue(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://[fd00::1234]:8095/desc.xml")!, expectedSenderIP: "fd00::1234"))

        // Blocked loopback, cloud metadata, WAN, DNS hostnames, non-HTTP schemes, and spoofed sender IPs
        XCTAssertFalse(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://127.0.0.1:8080/api/status")!))
        XCTAssertFalse(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://[::1]:8080/api/status")!))
        XCTAssertFalse(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://169.254.169.254/latest/meta-data/")!))
        XCTAssertFalse(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://8.8.8.8:80/desc.xml")!))
        XCTAssertFalse(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "http://evil-rebind.example.com:8095/desc.xml")!))
        XCTAssertFalse(DLNADiscoveryManager.isAllowedLANRendererURL(URL(string: "file:///etc/passwd")!))
        XCTAssertFalse(DLNADiscoveryManager.isAllowedLANRendererURL(
            URL(string: "http://10.10.30.1:80/admin.xml")!,
            expectedSenderIP: "10.10.30.99"
        ))
    }

    func testExtractServiceControlURLRejectsCrossOriginTargets() {
        let manager = DLNADiscoveryManager.shared
        let baseURL = URL(string: "http://192.168.1.55:8095/mock/description.xml")!

        let sameOriginAbsXML = """
        <service>
          <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
          <controlURL>http://192.168.1.55:8095/AVTransport/control</controlURL>
        </service>
        """
        XCTAssertEqual(
            manager.extractServiceControlURL(serviceType: "AVTransport", from: sameOriginAbsXML, baseURL: baseURL)?.absoluteString,
            "http://192.168.1.55:8095/AVTransport/control"
        )

        let crossHostXML = """
        <service>
          <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
          <controlURL>http://127.0.0.1:8080/api/play</controlURL>
        </service>
        """
        XCTAssertNil(manager.extractServiceControlURL(serviceType: "AVTransport", from: crossHostXML, baseURL: baseURL))

        let crossPortXML = """
        <service>
          <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
          <controlURL>http://192.168.1.55:8080/AVTransport/control</controlURL>
        </service>
        """
        XCTAssertNil(manager.extractServiceControlURL(serviceType: "AVTransport", from: crossPortXML, baseURL: baseURL))
    }

    // MARK: - UPnP Native DSD (MPD / upmpdcli / NanoPi NEO3) Probing & Live .dff/.dsf Stream Tests

    func testUPnPNativeDSDProtocolInfoProbingAndDIDLLiteStreamGeneration() async {
        let manager = DLNADiscoveryManager.shared
        let prevConfig = AudioEngineController.shared.currentConfigurationSnapshot()
        defer {
            manager.activeRendererUID = nil
            Task { await AudioEngineController.shared.updateConfiguration(prevConfig) }
        }

        // 1. Anti-self filter must allow external LAN Linux endpoints named "AMR NAA"
        let nanoPiURL = URL(string: "http://192.168.1.77:49152/description.xml")!
        XCTAssertFalse(
            manager.isSelfDevice(udn: "uuid:upmpdcli-nanopi-neo3-001", location: nanoPiURL, friendlyName: "AMR NAA (NanoPi NEO3)"),
            "External LAN Linux endpoint named 'AMR NAA' must NOT be filtered as self"
        )

        // 2. ConnectionManager:1#GetProtocolInfo <Sink> evaluation
        let upmpdcliSink = "http-get:*:audio/flac:*,http-get:*:audio/wav:*,http-get:*:audio/x-wav:*,http-get:*:audio/L16:*,http-get:*:audio/L24:*,http-get:*:audio/x-dff:*,http-get:*:audio/x-dsf:*,http-get:*:audio/x-dsd:*"
        let evalUpmpd = DLNADiscoveryManager.evaluateSinkProtocolInfo(upmpdcliSink, isBluOS: false)
        XCTAssertTrue(evalUpmpd.supportsNativeDSD)
        XCTAssertEqual(evalUpmpd.container, .dff, "When both DFF and DSF are advertised (upmpdcli + MPD), low-latency MSB-first DFF must be preferred")
        XCTAssertEqual(evalUpmpd.mimeType, "audio/x-dff")
        XCTAssertTrue(evalUpmpd.supportsHiResNOS)

        let dsfOnlySink = "http-get:*:audio/wav:*,http-get:*:audio/x-dsf:*"
        let evalDsf = DLNADiscoveryManager.evaluateSinkProtocolInfo(dsfOnlySink, isBluOS: false)
        XCTAssertTrue(evalDsf.supportsNativeDSD)
        XCTAssertEqual(evalDsf.container, .dsf)
        XCTAssertEqual(evalDsf.mimeType, "audio/x-dsf")

        let pcmOnlySink = "http-get:*:audio/wav:*,http-get:*:audio/flac:*,http-get:*:audio/mpeg:*"
        let evalPcm = DLNADiscoveryManager.evaluateSinkProtocolInfo(pcmOnlySink, isBluOS: false)
        XCTAssertFalse(evalPcm.supportsNativeDSD)

        let evalBluOS = DLNADiscoveryManager.evaluateSinkProtocolInfo(upmpdcliSink, isBluOS: true)
        XCTAssertFalse(evalBluOS.supportsNativeDSD, "BluOS renderers must stay locked to Bit-Perfect PCM")

        // 3. Register NanoPi NEO3 UPnP DMR with ConnectionManager service and apply SinkProtocolInfo
        let nanoPiXML = """
        <?xml version="1.0" encoding="utf-8"?>
        <root xmlns="urn:schemas-upnp-org:device-1-0">
          <device>
            <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
            <friendlyName>NanoPi NEO3 (MPD)</friendlyName>
            <manufacturer>Lesbonscomptes</manufacturer>
            <modelName>upmpdcli</modelName>
            <UDN>uuid:nanopi-neo3-upmpdcli-dsd512</UDN>
            <serviceList>
              <service>
                <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
                <controlURL>/upnp/control/AVTransport</controlURL>
              </service>
              <service>
                <serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>
                <controlURL>/upnp/control/RenderingControl</controlURL>
              </service>
              <service>
                <serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>
                <controlURL>/upnp/control/ConnectionManager</controlURL>
              </service>
            </serviceList>
          </device>
        </root>
        """
        manager.setEnabled(true)
        manager.parseAndRegisterDevice(xml: nanoPiXML, locationURL: nanoPiURL)
        manager.applyProbedSinkProtocolInfo(upmpdcliSink, forRendererID: "uuid:nanopi-neo3-upmpdcli-dsd512")

        guard let nanoPi = manager.getDiscoveredRenderers().first(where: { $0.id == "uuid:nanopi-neo3-upmpdcli-dsd512" }) else {
            XCTFail("NanoPi NEO3 UPnP renderer must be registered")
            return
        }
        XCTAssertTrue(nanoPi.supportsNativeDSD)
        XCTAssertEqual(nanoPi.preferredDSDContainer, .dff)
        XCTAssertEqual(nanoPi.preferredDSDMimeType, "audio/x-dff")
        XCTAssertEqual(nanoPi.connectionManagerControlURL?.absoluteString, "http://192.168.1.77:49152/upnp/control/ConnectionManager")
        XCTAssertEqual(nanoPi.dictionary["protocol"] as? String, "upnp_native_dsd")
        XCTAssertEqual(nanoPi.dictionary["maxDSDRate"] as? Int, 512)

        // 4. Activate NanoPi NEO3 & select built-in DSD512 UPnP NAA preset -> verify DSD512 unlocks & DIDL-Lite emits /stream/live.dff
        XCTAssertNotNil(manager.selectRenderer(uid: "dlna:uuid:nanopi-neo3-upmpdcli-dsd512"))
        let outAvail = AudioEngineController.shared.currentOutputDSPAvailability(targetDeviceUID: nil)
        XCTAssertEqual(outAvail.activeTransportType, "upnp_native_dsd")
        XCTAssertTrue(outAvail.hasEligibleUSBDAC)
        XCTAssertEqual(outAvail.maxDSDRate, 512)
        XCTAssertTrue(outAvail.isModeSupported(.sdmDoP, dsdRate: .dsd512))

        let applied = await DSPPresetManager.shared.applyPreset(id: "builtin_dsd512_upnp_naa")
        XCTAssertNotNil(applied)

        let (stream44, _, _, meta44) = manager.resolveStreamAndImageURLs(sampleRate: 44_100, bitDepth: 16)
        XCTAssertTrue(stream44.contains("/stream/live.dff?dsd=512&rate=22579200&in_rate=44100"))
        XCTAssertTrue(meta44.contains("<res protocolInfo=\"http-get:*:audio/x-dff:*\" sampleFrequency=\"22579200\" bitsPerSample=\"1\" nrAudioChannels=\"2\">"))

        let (stream96, _, _, meta96) = manager.resolveStreamAndImageURLs(sampleRate: 96_000, bitDepth: 24)
        XCTAssertTrue(stream96.contains("/stream/live.dff?dsd=512&rate=24576000&in_rate=96000"))
        XCTAssertTrue(meta96.contains("sampleFrequency=\"24576000\" bitsPerSample=\"1\""))

        // 5. Verify resolveExpectedOutboundStreamSpec matches outbound DSD clock & path
        let spec96 = manager.resolveExpectedOutboundStreamSpec(inputSampleRate: 96_000, bitDepth: 24, renderer: nanoPi)
        XCTAssertTrue(spec96.isNetworkDSP)
        XCTAssertEqual(spec96.outRate, 24_576_000)
        XCTAssertEqual(spec96.outDepth, 1)
        XCTAssertEqual(spec96.outPath, "/stream/live.dff")

        let dictOnUPnP = WebSocketServer.buildDSPSettingsDictionary()
        XCTAssertEqual(dictOnUPnP["active_preset_id"] as? String, "builtin_dsd512_upnp_naa")
        XCTAssertEqual(dictOnUPnP["dsd_rate"] as? Int, 512)
        XCTAssertEqual(dictOnUPnP["configured_dsd_rate"] as? Int, 512)

        // 6. Deselect UPnP renderer while DSD512 is active -> must reset DSP to Bit-Perfect Passthrough (builtin_passthrough), never unsaved_custom
        manager.deselectRenderer()
        let dictOnLocal = WebSocketServer.buildDSPSettingsDictionary()
        XCTAssertEqual(dictOnLocal["mode"] as? String, DSPEngineMode.bitPerfectPassthrough.rawValue)
        XCTAssertEqual(dictOnLocal["configured_mode"] as? String, DSPEngineMode.bitPerfectPassthrough.rawValue)
        XCTAssertEqual(dictOnLocal["active_preset_id"] as? String, "builtin_passthrough")
        XCTAssertEqual(dictOnLocal["configured_preset_id"] as? String, "builtin_passthrough")
        XCTAssertNotEqual(dictOnLocal["active_preset_id"] as? String, DSPPresetManager.unsavedCustomPresetID)

        // 7. Persisted activeRendererUID before SSDP discovery arrives must report dlna_pending (never falling through to local USB Hog Mode)
        manager.activeRendererUID = "dlna:uuid:pending-ssdp-nanopi-neo3"
        XCTAssertTrue(manager.hasActiveRenderer)
        XCTAssertNil(manager.getActiveRenderer())
        let pendingAvail = AudioEngineController.shared.currentOutputDSPAvailability(targetDeviceUID: nil)
        XCTAssertEqual(pendingAvail.activeTransportType, "dlna_pending")
        XCTAssertFalse(pendingAvail.hasEligibleUSBDAC)
        XCTAssertEqual(pendingAvail.maxDSDRate, 0)

        // 8. Verify route-matched LAN IP resolution & XML 1.0 control-char sanitization + SPSC consumer discard
        let routedIP = WebSocketServer.shared.preferredLANIPAddress(forPeerHost: "192.168.1.77")
        XCTAssertFalse(routedIP.isEmpty)
        let dirtyTag = "Track\u{0000}\u{000B}\u{001F} & \"Live\" <DSD512>"
        let escapedTag = DLNADiscoveryManager.escapeXMLText(dirtyTag)
        XCTAssertEqual(escapedTag, "Track &amp; &quot;Live&quot; &lt;DSD512&gt;")

        let ring = SPSCStereoFloatRingBuffer(capacityFrames: 4096)
        let sampleL = [Float](repeating: 0.25, count: 512)
        let sampleR = [Float](repeating: -0.25, count: 512)
        _ = sampleL.withUnsafeBufferPointer { lp in
            sampleR.withUnsafeBufferPointer { rp in
                ring.writePlanar(left: lp.baseAddress!, right: rp.baseAddress!, frames: 512)
            }
        }
        XCTAssertEqual(ring.availableFramesToRead, 512)
        XCTAssertEqual(ring.discardAvailableForConsumer(), 512)
        XCTAssertEqual(ring.availableFramesToRead, 0)

        // 9. Verify trailing &ext=.dff suffix preservation for legacy/modern MPD and User-Agent Content-Type negotiation
        XCTAssertTrue(stream96.hasSuffix("&ext=.dff"))
        let parsedToken = WebSocketServer.shared.extractQueryParameter(named: "stream_token", from: stream96)
        XCTAssertNotNil(parsedToken)
        XCTAssertFalse(parsedToken?.contains("&") ?? true)
        XCTAssertEqual(
            WebSocketServer.resolveValidatedNetworkDSPMime(
                path: "/stream/live.dff",
                requestedMime: "audio/dff",
                userAgent: "Music Player Daemon 0.23.15"
            ),
            "application/x-dff"
        )
        XCTAssertEqual(
            WebSocketServer.resolveValidatedNetworkDSPMime(
                path: "/stream/live.dsf",
                requestedMime: "audio/dsf",
                userAgent: "Music Player Daemon 0.23.15"
            ),
            "application/x-dsf"
        )
        XCTAssertEqual(
            WebSocketServer.resolveValidatedNetworkDSPMime(
                path: "/stream/live.dff",
                requestedMime: "audio/x-dff",
                userAgent: "UPnP/1.0 DLNADOC/1.50"
            ),
            "audio/x-dff"
        )
    }

    func testPlayerStatusOverlayCarriesUPnPNativeDSDAndDirectRendererSwitchCleansBluOSMonitoring() throws {
        let dlna = DLNADiscoveryManager.shared
        let prevActive = dlna.activeRendererUID
        let prevCfg = AudioEngineController.shared.currentConfigurationSnapshot()
        defer {
            dlna.stop()
            dlna.activeRendererUID = prevActive
            Task {
                await AudioEngineController.shared.updateConfiguration(prevCfg)
            }
        }

        let bluOSNode = DiscoveredDLNARenderer(
            id: "bluos:PASS4NODE",
            friendlyName: "Living Room NODE",
            manufacturer: "Bluesound",
            modelName: "NODE",
            locationURL: URL(string: "http://192.168.1.50:11000/SyncStatus")!,
            isBluOS: true,
            bluOSBaseURL: URL(string: "http://192.168.1.50:11000")!
        )
        let nanoPiDSF = DiscoveredDLNARenderer(
            id: "uuid:nanopi-neo3-pass4",
            friendlyName: "NanoPi NEO3 NAA",
            manufacturer: "Linux UPnP / MPD",
            modelName: "upmpdcli",
            locationURL: URL(string: "http://192.168.1.77:49152/description.xml")!,
            avTransportControlURL: URL(string: "http://192.168.1.77:49152/ctl/AVTransport")!,
            renderingControlURL: URL(string: "http://192.168.1.77:49152/ctl/RenderingControl")!,
            supportsNativeDSD: true,
            preferredDSDContainer: .dsf,
            preferredDSDMimeType: "audio/x-dsf"
        )
        dlna.registerDevice(bluOSNode)
        dlna.registerDevice(nanoPiDSF)

        // 1. Select BluOS first: monitoring task starts, simulate paused + sent stream state
        _ = dlna.selectRenderer(uid: bluOSNode.id)
        XCTAssertNotNil(dlna.bluOSPollingTask)
        dlna.pause()
        dlna.lock.withLock {
            dlna.lastSentStreamPath = "/stream/live.wav"
            dlna.lastSentStreamRate = 44_100
        }
        XCTAssertTrue(dlna.isRendererPausedOrStopped)

        // 2. Directly switch to UPnP Native DSD renderer without deselecting in between:
        //    BluOS monitoring task must be cancelled, pause state cleared, and stream cache reset
        _ = dlna.selectRenderer(uid: nanoPiDSF.id)
        XCTAssertNil(dlna.bluOSPollingTask, "Switching from BluOS to UPnP Native DSD must cancel BluOS polling task")
        XCTAssertFalse(dlna.isRendererPausedOrStopped, "Switching to a new renderer must clear stale pause state")
        XCTAssertEqual(dlna.lock.withLock { dlna.lastSentStreamPath }, "")
        XCTAssertEqual(dlna.lock.withLock { dlna.lastSentStreamRate }, 0)

        // 3. PlayerStatus overlay must expose is_upnp_native_dsd & upnp_dsd_container immediately for initial PWA page load
        var status = PlayerStatus(
            playerState: "playing",
            dspTrellisOrder: 8,
            dspTrellisBranches: 16,
            dspConfiguredTrellisBranches: 32,
            dspTrellisGovernorActive: true
        )
        _ = PlayerStatusEngine.shared.applyLiveAudioPipelineOverlay(to: &status, updateTapFormatIfNeeded: false)
        XCTAssertEqual(status.isDlnaActive, true)
        XCTAssertEqual(status.isUpnpNativeDsd, true)
        XCTAssertEqual(status.upnpDsdContainer, "dsf")

        let encoded = try JSONEncoder().encode(status)
        let decoded = try JSONDecoder().decode(PlayerStatus.self, from: encoded)
        XCTAssertEqual(decoded.isDlnaActive, true)
        XCTAssertEqual(decoded.isUpnpNativeDsd, true)
        XCTAssertEqual(decoded.upnpDsdContainer, "dsf")
        XCTAssertEqual(decoded.dspTrellisOrder, status.dspTrellisOrder)
        XCTAssertEqual(decoded.dspTrellisBranches, status.dspTrellisBranches)
        XCTAssertEqual(decoded.dspConfiguredTrellisBranches, status.dspConfiguredTrellisBranches)
        XCTAssertEqual(decoded.dspTrellisGovernorActive, status.dspTrellisGovernorActive)
    }

    func testPass5LiveStreamTCPConnectionUntrackingAndMutingGuardZeroFillAndActorRouteSync() async {
        let ws = WebSocketServer.shared
        let dlna = DLNADiscoveryManager.shared
        let controller = AudioEngineController.shared
        let prevActive = dlna.activeRendererUID
        let prevCfg = controller.currentConfigurationSnapshot()
        defer {
            dlna.stop()
            dlna.activeRendererUID = prevActive
            Task {
                await controller.updateConfiguration(prevCfg)
            }
        }

        // 1. Verify closeLiveStreamConnections() untracks NWConnection from activeTCPConnections (preventing 128-slot leak)
        let clientId = UUID()
        let subId = UUID()
        let dummyConn = NWConnection(host: "127.0.0.1", port: 65531, using: .tcp)
        ws.clientLock.withLock {
            ws.activeTCPConnections[clientId] = dummyConn
        }
        ws.liveStreamLock.withLock {
            ws.liveStreamConnections[subId] = dummyConn
        }
        controller.addNetworkDSPStreamSubscriber(id: subId, format: .dsdiff) { _ in }

        ws.closeLiveStreamConnections()

        let stillTracked: Bool = ws.clientLock.withLock {
            ws.activeTCPConnections[clientId] != nil
        }
        XCTAssertFalse(stillTracked, "closeLiveStreamConnections() must untrack closed stream sockets from activeTCPConnections")
        XCTAssertEqual(controller.networkSubscriberCount, 0)

        // 2. Verify actor-serialized ensureNetworkPipelineReady aligns active network route & feedZeroFramesFromTap writes silence
        let nanoPi = DiscoveredDLNARenderer(
            id: "uuid:nanopi-neo3-pass5",
            friendlyName: "NanoPi NEO3 Pass5",
            manufacturer: "Linux UPnP / MPD",
            modelName: "upmpdcli",
            locationURL: URL(string: "http://192.168.1.78:49152/description.xml")!,
            avTransportControlURL: URL(string: "http://192.168.1.78:49152/ctl/AVTransport")!,
            supportsNativeDSD: true,
            preferredDSDContainer: .dff,
            preferredDSDMimeType: "audio/x-dff"
        )
        dlna.registerDevice(nanoPi)
        _ = dlna.selectRenderer(uid: nanoPi.id)

        await controller.updateConfiguration(EngineConfiguration(mode: .sdmDoP, profile: .balanced, dsdRate: .dsd512))
        await controller.ensureNetworkPipelineReady(inputSampleRateHz: 96_000)
        XCTAssertTrue(controller.isNetworkTransportActive)
        let tel96Sacd = controller.latestTelemetrySnapshot()
        XCTAssertEqual(tel96Sacd.inputSampleRateHz, 96_000)
        XCTAssertEqual(tel96Sacd.outputSampleRateHz, 22_579_200)

        await controller.updateConfiguration(EngineConfiguration(mode: .sdmDoP, profile: .balanced, dsdRate: .dsd512, clockPolicy: .adaptiveDualGrid))
        await controller.ensureNetworkPipelineReady(inputSampleRateHz: 96_000)
        let tel96 = controller.latestTelemetrySnapshot()
        XCTAssertEqual(tel96.inputSampleRateHz, 96_000)
        XCTAssertEqual(tel96.outputSampleRateHz, 24_576_000)

        // Muting guard zero-fill feeds exact digital zero frames without leaking unmuted audio
        AudioProcessTapService.shared.setMutingGuardZeroFill(true)
        XCTAssertTrue(AudioProcessTapService.shared.isZeroFillingForMutingGuard)
        controller.feedZeroFramesFromTap(frames: 256)
        AudioProcessTapService.shared.setMutingGuardZeroFill(false)
        XCTAssertFalse(AudioProcessTapService.shared.isZeroFillingForMutingGuard)

        let isolatedRing = SPSCStereoFloatRingBuffer(capacityFrames: 1024)
        XCTAssertEqual(isolatedRing.writeZeros(frameCount: 128), 128)
        var readL = [Float](repeating: 1.0, count: 128)
        var readR = [Float](repeating: -1.0, count: 128)
        let readCount = readL.withUnsafeMutableBufferPointer { lp in
            readR.withUnsafeMutableBufferPointer { rp in
                isolatedRing.readPlanar(intoLeft: lp.baseAddress!, intoRight: rp.baseAddress!, maxFrames: 128)
            }
        }
        XCTAssertEqual(readCount, 128)
        XCTAssertTrue(readL.allSatisfy { $0 == 0.0 })
        XCTAssertTrue(readR.allSatisfy { $0 == 0.0 })

        await controller.updateConfiguration(EngineConfiguration(mode: .bitPerfectPassthrough))
    }

    func testPass6SingleTransportPlayAndNativeDSDMuteZeroFillAndActiveTapRateDictionary() async {
        let dlna = DLNADiscoveryManager.shared
        let tap = AudioProcessTapService.shared
        let prevActive = dlna.activeRendererUID
        let prevTapFmt = tap.currentFormatSync()
        defer {
            dlna.setMute(false)
            tap.setMutingGuardZeroFill(false)
            _ = tap.setFormatSync(sampleRate: prevTapFmt.sampleRate, bitDepth: prevTapFmt.bitDepth)
            dlna.stop()
            dlna.activeRendererUID = prevActive
        }

        let nanoPi = DiscoveredDLNARenderer(
            id: "uuid:nanopi-neo3-pass6",
            friendlyName: "NanoPi NEO3 Pass6",
            manufacturer: "Linux UPnP / MPD",
            modelName: "upmpdcli",
            locationURL: URL(string: "http://192.168.1.79:49152/description.xml")!,
            avTransportControlURL: URL(string: "http://192.168.1.79:49152/ctl/AVTransport")!,
            supportsNativeDSD: true,
            preferredDSDContainer: .dff,
            preferredDSDMimeType: "audio/x-dff"
        )
        dlna.registerDevice(nanoPi)
        _ = tap.setFormatSync(sampleRate: 96_000, bitDepth: 24)

        // Unselected renderer exposes maxSampleRate (768 kHz)
        XCTAssertEqual(nanoPi.dictionary["maxSampleRate"] as? Double, 768_000.0)
        XCTAssertEqual(nanoPi.dictionary["currentSampleRate"] as? Double, 768_000.0)

        // Once selected, currentSampleRate matches the active Process Tap rate (96 kHz) so Passthrough Signal Path never flashes a false 768 kHz resampling warning
        _ = dlna.selectRenderer(uid: nanoPi.id)
        XCTAssertEqual(nanoPi.dictionary["currentSampleRate"] as? Double, 96_000.0)
        XCTAssertEqual(nanoPi.dictionary["maxSampleRate"] as? Double, 768_000.0)

        // Custom overrideTitle embeds into DIDL-Lite <dc:title>, and sendTransportPlayOnly() preserves activeStreamInstanceID & lastSentStreamTitle without issuing a 2nd SetAVTransportURI
        let pinkTitle = "AMR — Reference Pink Noise (Room EQ)"
        let (uri, img, fullTitle, meta) = dlna.resolveStreamAndImageURLs(sampleRate: 96_000, bitDepth: 24, overrideTitle: pinkTitle)
        XCTAssertEqual(fullTitle, pinkTitle)
        XCTAssertTrue(meta.contains("<dc:title>\(pinkTitle)</dc:title>"))
        let sidBefore = dlna.lock.withLock { dlna.activeStreamInstanceID }
        dlna.setAVTransportURI(uri: uri, metadata: meta, imageURL: img, title: fullTitle)
        dlna.sendTransportPlayOnly()
        let (sidAfter, sentTitleAfter, pausedAfter) = dlna.lock.withLock {
            (dlna.activeStreamInstanceID, dlna.lastSentStreamTitle, dlna.isExplicitlyPaused)
        }
        XCTAssertEqual(sidAfter, sidBefore, "sendTransportPlayOnly() must not regenerate activeStreamInstanceID or re-send SetAVTransportURI")
        XCTAssertEqual(sentTitleAfter, pinkTitle)
        XCTAssertFalse(pausedAfter)

        // Native DSD fixed-0dB endpoint mute engages zero-fill guard and clears cleanly on unmute or volume > 0
        dlna.setMute(true)
        XCTAssertTrue(dlna.isRendererMuted)
        XCTAssertTrue(tap.isZeroFillingForMutingGuard)

        dlna.setVolume(40)
        XCTAssertFalse(dlna.isRendererMuted)
        XCTAssertFalse(tap.isZeroFillingForMutingGuard)
    }

    func testForensicDSFMimePriorityOverGenericDSDAndGaplessVsManualTrackContinuity() async {
        let dlna = DLNADiscoveryManager.shared
        let ws = WebSocketServer.shared
        let controller = AudioEngineController.shared
        let prevActive = dlna.activeRendererUID
        let prevCfg = controller.currentConfigurationSnapshot()
        defer {
            ws.closeLiveStreamConnections()
            dlna.stop()
            dlna.activeRendererUID = prevActive
            Task {
                await controller.updateConfiguration(prevCfg)
            }
        }

        // 1. DSF-only renderer that also advertises generic `audio/x-dsd` must select `.dsf` (`audio/x-dsf`), NOT `.dff`
        let dsfAndGenericCaps = DLNADiscoveryManager.evaluateSinkProtocolInfo(
            "http-get:*:audio/flac:*,http-get:*:audio/x-dsd:*,http-get:*:audio/x-dsf:*"
        )
        XCTAssertTrue(dsfAndGenericCaps.supportsNativeDSD)
        XCTAssertEqual(dsfAndGenericCaps.container, .dsf)
        XCTAssertEqual(dsfAndGenericCaps.mimeType, "audio/x-dsf")

        // Generic-only DSD Sink falls back cleanly to `.dff` (`audio/x-dsd`)
        let genericOnlyCaps = DLNADiscoveryManager.evaluateSinkProtocolInfo(
            "http-get:*:audio/wav:*,http-get:*:audio/x-dsd:*"
        )
        XCTAssertTrue(genericOnlyCaps.supportsNativeDSD)
        XCTAssertEqual(genericOnlyCaps.container, .dff)
        XCTAssertEqual(genericOnlyCaps.mimeType, "audio/x-dsd")

        // 2. Gapless natural end-of-track continuation preserves live stream sid, whereas manual skip rotates sid
        let nanoPi = DiscoveredDLNARenderer(
            id: "uuid:nanopi-neo3-gapless",
            friendlyName: "NanoPi NEO3 Gapless",
            manufacturer: "Linux UPnP / MPD",
            modelName: "upmpdcli",
            locationURL: URL(string: "http://192.168.1.80:49152/description.xml")!,
            avTransportControlURL: URL(string: "http://192.168.1.80:49152/ctl/AVTransport")!,
            supportsNativeDSD: true,
            preferredDSDContainer: .dff,
            preferredDSDMimeType: "audio/x-dff"
        )
        dlna.registerDevice(nanoPi)
        _ = dlna.selectRenderer(uid: nanoPi.id)
        await controller.updateConfiguration(EngineConfiguration(mode: .sdmDoP, profile: .balanced, dsdRate: .dsd512))
        BitPerfectLogMonitor.shared.currentIsLossless = true
        BitPerfectLogMonitor.shared.currentDetectedSampleRate = 44_100
        BitPerfectLogMonitor.shared.currentDetectedBitDepth = 16

        let subId = UUID()
        let dummyConn = NWConnection(host: "127.0.0.1", port: 65530, using: .tcp)
        ws.liveStreamLock.withLock {
            ws.liveStreamConnections[subId] = dummyConn
        }

        let track1 = TrackInfo(id: "t1", name: "Speak to Me", artist: "Pink Floyd", album: "DSOTM", duration: 90.0, sampleRate: 44_100, bitDepth: 16)
        let status1Start = PlayerStatus(playerState: "playing", position: 1.0, duration: 90.0, volume: 50, audioQuality: "Lossless 16-bit/44.1 kHz", track: track1)
        dlna.handleTrackChanged(status: status1Start)
        let sidTrack1 = dlna.lock.withLock { dlna.activeStreamInstanceID }
        XCTAssertFalse(sidTrack1.isEmpty)

        // Advance Track 1 position to 88.5s / 90.0s (within natural EOF window), then transition naturally to Track 2 (same 44.1 kHz rate)
        let status1NearEOF = PlayerStatus(playerState: "playing", position: 88.5, duration: 90.0, volume: 50, audioQuality: "Lossless 16-bit/44.1 kHz", track: track1)
        dlna.handleTrackChanged(status: status1NearEOF)

        let track2 = TrackInfo(id: "t2", name: "Breathe", artist: "Pink Floyd", album: "DSOTM", duration: 169.0, sampleRate: 44_100, bitDepth: 16)
        let status2Gapless = PlayerStatus(playerState: "playing", position: 0.2, duration: 169.0, volume: 50, audioQuality: "Lossless 16-bit/44.1 kHz", track: track2)
        dlna.handleTrackChanged(status: status2Gapless)

        let sidAfterGapless = dlna.lock.withLock { dlna.activeStreamInstanceID }
        XCTAssertEqual(sidAfterGapless, sidTrack1, "Natural same-rate album progression must preserve continuous DSD512 stream without tearing down SetAVTransportURI")

        // Manual user skip mid-track (or even near EOF when noteManualTrackDiscontinuity() is called) MUST re-push SetAVTransportURI with a fresh sid
        dlna.noteManualTrackDiscontinuity()
        let track3 = TrackInfo(id: "t3", name: "On the Run", artist: "Pink Floyd", album: "DSOTM", duration: 216.0, sampleRate: 44_100, bitDepth: 16)
        let status3Manual = PlayerStatus(playerState: "playing", position: 0.1, duration: 216.0, volume: 50, audioQuality: "Lossless 16-bit/44.1 kHz", track: track3)
        dlna.handleTrackChanged(status: status3Manual)

        let sidAfterManualSkip = dlna.lock.withLock { dlna.activeStreamInstanceID }
        XCTAssertNotEqual(sidAfterManualSkip, sidTrack1, "Manual skip must flush buffer and push a fresh stream URI")

        await controller.updateConfiguration(EngineConfiguration(mode: .bitPerfectPassthrough))
    }

    func testPass8MutedRendererVolumeOverlayDuckingGuardAndPinkNoiseDSPStreamRefresh() async {
        let dlna = DLNADiscoveryManager.shared
        let duck = AudioDuckingController.shared
        let room = RoomAcousticService.shared
        let controller = AudioEngineController.shared
        let prevActive = dlna.activeRendererUID
        let prevLock100 = PlaybackStateStore.shared.isVolumeLockedTo100
        let prevCfg = controller.currentConfigurationSnapshot()
        defer {
            room.stopTestSignal()
            _ = duck.deactivate()
            dlna.setMute(false)
            AudioProcessTapService.shared.setMutingGuardZeroFill(false)
            PlaybackStateStore.shared.isVolumeLockedTo100 = prevLock100
            dlna.stop()
            dlna.activeRendererUID = prevActive
            Task {
                await controller.updateConfiguration(prevCfg)
            }
        }

        let nanoPi = DiscoveredDLNARenderer(
            id: "uuid:nanopi-neo3-pass8",
            friendlyName: "NanoPi NEO3 Pass8",
            manufacturer: "Linux UPnP / MPD",
            modelName: "upmpdcli",
            locationURL: URL(string: "http://192.168.1.81:49152/description.xml")!,
            avTransportControlURL: URL(string: "http://192.168.1.81:49152/ctl/AVTransport")!,
            supportsNativeDSD: true,
            preferredDSDContainer: .dff,
            preferredDSDMimeType: "audio/x-dff"
        )
        dlna.registerDevice(nanoPi)
        _ = dlna.selectRenderer(uid: nanoPi.id)
        dlna.setVolume(60)
        PlaybackStateStore.shared.isVolumeLockedTo100 = true

        // 1. Muting the active UPnP Native DSD renderer must report volume == 0 in PlayerStatus overlay (even with lockVolume100 = true)
        dlna.setMute(true)
        var mutedStatus = PlayerStatus(playerState: "playing", volume: 100)
        _ = PlayerStatusEngine.shared.applyLiveAudioPipelineOverlay(to: &mutedStatus, updateTapFormatIfNeeded: false)
        XCTAssertEqual(mutedStatus.volume, 0, "Muted UPnP renderer must report volume 0 in PlayerStatus overlay")

        // 2. Voice assistant ducking must NOT unmute an already-muted UPnP renderer, nor blast volume on deactivate() if muted mid-duck
        let duckWhileMuted = duck.activate(reductionPercent: 80.0)
        XCTAssertFalse(duckWhileMuted.success, "Ducking must not activate or unmute an explicitly muted UPnP renderer")
        XCTAssertTrue(dlna.isRendererMuted)

        dlna.setMute(false)
        PlaybackStateStore.shared.isVolumeLockedTo100 = false
        let duckActive = duck.activate(reductionPercent: 80.0)
        XCTAssertTrue(duckActive.success)
        XCTAssertEqual(duckActive.duckedVolume, 12)
        // User explicitly mutes while ducked -> deactivate() must preserve mute!
        dlna.setMute(true)
        let unduckRes = duck.deactivate()
        XCTAssertTrue(unduckRes.success)
        XCTAssertEqual(unduckRes.restoredVolume, 0)
        XCTAssertTrue(dlna.isRendererMuted, "Deactivating ducking must not unmute a renderer muted by the user during ducking")
        dlna.setMute(false)

        // 3. Starting Room EQ Pink Noise and switching DSP mode/container mid-calibration must re-push Pink Noise SetAVTransportURI without dropping calibration
        await controller.updateConfiguration(EngineConfiguration(mode: .sdmDoP, profile: .balanced, dsdRate: .dsd256))
        room.startTestSignal(durationSeconds: 10.0)
        XCTAssertTrue(room.isTestSignalPlaying)
        let (initURI, initImg, initTitle, initMeta) = dlna.resolveStreamAndImageURLs(overrideTitle: "AMR — Reference Pink Noise (Room EQ)")
        dlna.setAVTransportURI(uri: initURI, metadata: initMeta, imageURL: initImg, title: initTitle)
        let sidPinkDFF = dlna.lock.withLock { dlna.activeStreamInstanceID }
        XCTAssertFalse(sidPinkDFF.isEmpty)
        XCTAssertEqual(dlna.lock.withLock { dlna.lastSentStreamPath }, "/stream/live.dff")

        // Probe updates container from .dff -> .dsf while Music.app is stopped/paused and Pink Noise is running
        dlna.applyProbedSinkProtocolInfo("http-get:*:audio/x-dsf:*", forRendererID: nanoPi.id)
        try? await Task.sleep(nanoseconds: 120_000_000)
        let (sidPinkDSF, pathPinkDSF, titlePinkDSF) = dlna.lock.withLock {
            (dlna.activeStreamInstanceID, dlna.lastSentStreamPath, dlna.lastSentStreamTitle)
        }
        XCTAssertNotEqual(sidPinkDSF, sidPinkDFF, "refreshActiveRendererStreamForDSPChange must keep Pink Noise alive across container/DSP transitions")
        XCTAssertEqual(pathPinkDSF, "/stream/live.dsf")
        XCTAssertTrue(titlePinkDSF.contains("Pink Noise") || titlePinkDSF.contains("розовый шум"))

        room.stopTestSignal()
        await controller.updateConfiguration(EngineConfiguration(mode: .bitPerfectPassthrough))
    }

    func testManualCrossVLANDLNAHostsNormalizationPersistenceAndRefreshDiscovery() {
        let manager = DLNADiscoveryManager.shared
        let prevManual = manager.manualDLNAHosts
        let prevEnabled = manager.isEnabled
        defer {
            _ = manager.setManualDLNAHosts(prevManual)
            manager.setEnabled(prevEnabled)
        }

        // 1. Validate allowed RFC1918 / ULA manual host entries & SSRF rejections
        XCTAssertEqual(DLNADiscoveryManager.normalizeManualHostEntry(" 10.10.30.22 "), "10.10.30.22")
        XCTAssertEqual(DLNADiscoveryManager.normalizeManualHostEntry("10.10.30.22:49152"), "10.10.30.22:49152")
        XCTAssertEqual(
            DLNADiscoveryManager.normalizeManualHostEntry("http://10.10.30.22:49152/upnp/description.xml"),
            "http://10.10.30.22:49152/upnp/description.xml"
        )
        XCTAssertNil(DLNADiscoveryManager.normalizeManualHostEntry("127.0.0.1"))
        XCTAssertNil(DLNADiscoveryManager.normalizeManualHostEntry("8.8.8.8"))
        XCTAssertNil(DLNADiscoveryManager.normalizeManualHostEntry("169.254.169.254"))
        XCTAssertNil(DLNADiscoveryManager.normalizeManualHostEntry("evil.example.com"))
        XCTAssertNil(DLNADiscoveryManager.normalizeManualHostEntry("http://user:pass@10.10.30.22:49152/upnp/description.xml"))
        XCTAssertNil(DLNADiscoveryManager.normalizeManualHostEntry("10.10.30.22:99999"))

        let parsed = DLNADiscoveryManager.parseManualHostList("10.10.30.22, 10.10.30.22 ; 192.168.1.50:49152\n8.8.8.8")
        XCTAssertEqual(parsed.valid, ["10.10.30.22", "192.168.1.50:49152"])
        XCTAssertEqual(parsed.invalid, ["8.8.8.8"])

        // 2. Persist & deduplicate manual hosts
        let saved = manager.setManualDLNAHosts(["10.10.30.22", "10.10.30.22", "8.8.8.8", "http://10.10.30.22:49152/upnp/description.xml"])
        XCTAssertEqual(saved, ["10.10.30.22", "http://10.10.30.22:49152/upnp/description.xml"])
        XCTAssertEqual(manager.manualDLNAHosts, saved)

        // 3. Verify real sdm-ctl UPnP DMR XML on cross-VLAN IP 10.10.30.22 is NOT blocked by isSelfDevice and resolves Native DSD
        let sdmCtlURL = URL(string: "http://10.10.30.22:49152/upnp/description.xml")!
        XCTAssertTrue(DLNADiscoveryManager.isAllowedLANRendererURL(sdmCtlURL, expectedSenderIP: "10.10.30.22"))
        let sdmCtlXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <root xmlns="urn:schemas-upnp-org:device-1-0">
          <device>
            <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
            <friendlyName>SDM Audio Transport</friendlyName>
            <manufacturer>AMR / SDM Lab</manufacturer>
            <modelDescription>Bit-Perfect Direct ALSA DSD512 / PCM Network Audio Transport</modelDescription>
            <modelName>sdm-ctl UPnP DMR</modelName>
            <UDN>uuid:b62bffe1-6644-5f42-a579-3a5bb18986d2</UDN>
            <serviceList>
              <service>
                <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
                <controlURL>/upnp/ctl/AVTransport</controlURL>
              </service>
              <service>
                <serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>
                <controlURL>/upnp/ctl/RenderingControl</controlURL>
              </service>
              <service>
                <serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>
                <controlURL>/upnp/ctl/ConnectionManager</controlURL>
              </service>
            </serviceList>
          </device>
        </root>
        """
        manager.setEnabled(true)
        manager.parseAndRegisterDevice(xml: sdmCtlXML, locationURL: sdmCtlURL)
        manager.applyProbedSinkProtocolInfo(
            "http-get:*:audio/x-dff:*,http-get:*:audio/dff:*,http-get:*:audio/x-dsf:*,http-get:*:audio/wav:*",
            forRendererID: "uuid:b62bffe1-6644-5f42-a579-3a5bb18986d2"
        )
        let discovered = manager.getDiscoveredRenderers().first(where: { $0.id == "uuid:b62bffe1-6644-5f42-a579-3a5bb18986d2" })
        XCTAssertNotNil(discovered, "Cross-VLAN sdm-ctl UPnP DMR on 10.10.30.22 must register without being filtered as self-device")
        XCTAssertEqual(discovered?.friendlyName, "SDM Audio Transport")
        XCTAssertTrue(discovered?.supportsNativeDSD ?? false)
        XCTAssertEqual(discovered?.preferredDSDContainer, .dff)
        XCTAssertEqual(discovered?.avTransportControlURL?.absoluteString, "http://10.10.30.22:49152/upnp/ctl/AVTransport")

        // 4. Triggering manual refreshDiscovery() must execute cleanly without crashing
        manager.refreshDiscovery()
    }

    @MainActor
    func testSwitchingFromUPnPAndSDMLinkDSD512ToUSBDACResetsDSPToBitPerfectPassthrough() async {
        let manager = DLNADiscoveryManager.shared
        let prevEnabled = manager.isEnabled
        let prevActiveUID = manager.activeRendererUID
        let prevConfig = AudioEngineController.shared.currentConfigurationSnapshot()
        defer {
            manager.activeRendererUID = prevActiveUID
            manager.setEnabled(prevEnabled)
        }

        let upnpDSD512 = DiscoveredDLNARenderer(
            id: "uuid:upnp-dsd512-reset-test",
            friendlyName: "UPnP DSD512 Transport",
            manufacturer: "AMR Lab",
            modelName: "upmpdcli",
            locationURL: URL(string: "http://192.168.254.77:49152/description.xml")!,
            avTransportControlURL: URL(string: "http://192.168.254.77:49152/ctl/AVTransport")!,
            supportsNativeDSD: true,
            preferredDSDContainer: .dff,
            preferredDSDMimeType: "audio/x-dff"
        )
        let sdmLinkDSD512 = DiscoveredDLNARenderer(
            id: "uuid:sdmlink-dsd512-reset-test",
            friendlyName: "SDM-Link DSD512 Transport",
            manufacturer: "AMR Lab",
            modelName: "sdm-ctl",
            locationURL: URL(string: "http://192.168.254.22:49152/upnp/description.xml")!,
            supportsNativeDSD: true,
            preferredDSDContainer: .dff,
            preferredDSDMimeType: "audio/x-dff",
            sdmLink: SDMLinkEndpointInfo(
                host: "192.168.254.22",
                tcpPort: 49153,
                udpPort: 49153,
                supportsUDPIso: true,
                supportsTCP: true,
                maxDSDRate: 512,
                maxPCMRateHz: 768_000
            )
        )
        manager.registerDevice(upnpDSD512)
        manager.registerDevice(sdmLinkDSD512)

        // 1. UPnP Native DSD + built-in DSD512 preset -> switch to local CoreAudio / USB DAC -> resets to Bit-Perfect
        XCTAssertNotNil(manager.selectRenderer(uid: "dlna:\(upnpDSD512.id)"))
        let appliedUPnP = await DSPPresetManager.shared.applyPreset(id: "builtin_dsd512_upnp_naa")
        XCTAssertEqual(appliedUPnP?.id, "builtin_dsd512_upnp_naa")
        XCTAssertEqual(AudioEngineController.shared.currentConfigurationSnapshot().mode, .sdmDoP)
        XCTAssertEqual(AudioEngineController.shared.currentConfigurationSnapshot().dsdRate, .dsd512)

        manager.deselectRenderer()
        let postUPnPCfg = AudioEngineController.shared.currentConfigurationSnapshot()
        XCTAssertEqual(postUPnPCfg.mode, .bitPerfectPassthrough)
        XCTAssertEqual(DSPPresetManager.shared.matchingPreset(for: postUPnPCfg)?.id, "builtin_passthrough")
        let postUPnPDict = WebSocketServer.buildDSPSettingsDictionary()
        XCTAssertEqual(postUPnPDict["active_preset_id"] as? String, "builtin_passthrough")
        XCTAssertEqual(postUPnPDict["configured_preset_id"] as? String, "builtin_passthrough")
        XCTAssertNotEqual(postUPnPDict["active_preset_id"] as? String, DSPPresetManager.unsavedCustomPresetID)

        // 2. SDM-Link + custom DSD512 configuration -> switch to local CoreAudio / USB DAC -> resets to Bit-Perfect & SettingsWindow never selects unsaved_custom
        XCTAssertNotNil(manager.selectRenderer(uid: "dlna:\(sdmLinkDSD512.id)"))
        var customDSD512Cfg = EngineConfiguration(
            mode: .sdmDoP,
            profile: .superWide,
            dsdRate: .dsd512,
            clockPolicy: .adaptiveDualGrid,
            oversamplerBackend: .metalOverlapSave,
            phaseMode: .linearPhase,
            trellisOrder: .m8
        )
        customDSD512Cfg.targetDeviceUID = nil
        await AudioEngineController.shared.updateConfiguration(customDSD512Cfg)
        XCTAssertEqual(AudioEngineController.shared.currentConfigurationSnapshot().dsdRate, .dsd512)

        let settings = SettingsWindow.shared
        settings.selectTabForTesting(.dsp)
        manager.deselectRenderer()
        settings.performRefreshState()
        MenuManager.shared.updateMenuState()

        let postSDMCfg = AudioEngineController.shared.currentConfigurationSnapshot()
        XCTAssertEqual(postSDMCfg.mode, .bitPerfectPassthrough, "Switching from SDM-Link DSD512 to local CoreAudio / USB DAC must reset mode to Bit-Perfect Passthrough")
        XCTAssertEqual(DSPPresetManager.shared.matchingPreset(for: postSDMCfg)?.id, "builtin_passthrough")
        let selectedPresetRep = settings.dspPresetPopUp?.selectedItem?.representedObject as? String
        XCTAssertEqual(selectedPresetRep, "builtin_passthrough", "SettingsWindow DSP preset popup must select builtin_passthrough, never unsaved_custom")
        XCTAssertNotEqual(selectedPresetRep, DSPPresetManager.unsavedCustomPresetID)

        // 3. Defensive fallback: if DSD512 is somehow staged while no network renderer is active, handleHardwareDeviceChange resets to Bit-Perfect
        AudioEngineController.shared.withStateLock {
            AudioEngineController.shared._cachedConfig = customDSD512Cfg
        }
        await AudioEngineController.shared.handleHardwareDeviceChange()
        XCTAssertEqual(AudioEngineController.shared.currentConfigurationSnapshot().mode, .bitPerfectPassthrough)
        XCTAssertEqual(DSPPresetManager.shared.matchingPreset(for: AudioEngineController.shared.currentConfigurationSnapshot())?.id, "builtin_passthrough")

        // 4. Switching from SDM-Link with DSD256 (supported by USB DAC DoP <= 256) must preserve DSD256 preset
        XCTAssertNotNil(manager.selectRenderer(uid: "dlna:\(sdmLinkDSD512.id)"))
        _ = await DSPPresetManager.shared.applyPreset(id: "builtin_dsd256_sacd")
        manager.deselectRenderer()
        let postDSD256Cfg = AudioEngineController.shared.currentConfigurationSnapshot()
        XCTAssertEqual(postDSD256Cfg.mode, .sdmDoP)
        XCTAssertEqual(postDSD256Cfg.dsdRate, .dsd256)
        XCTAssertEqual(DSPPresetManager.shared.matchingPreset(for: postDSD256Cfg)?.id, "builtin_dsd256_sacd")

        await AudioEngineController.shared.updateConfiguration(prevConfig)
    }

    @MainActor
    func testOfflinePersistedDLNARendererNeverDisplaysGhostNetworkDACAndFallsBackToLocalCoreAudio() async {
        let manager = DLNADiscoveryManager.shared
        let prevEnabled = manager.isEnabled
        let prevActiveUID = manager.activeRendererUID
        let prevConfig = AudioEngineController.shared.currentConfigurationSnapshot()
        let prevDLNAMuted = PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isDLNAMuted }
        defer {
            manager.stop()
            manager.isEnabled = prevEnabled
            manager.activeRendererUID = prevActiveUID
            PlaybackStateStore.shared.withLock {
                PlaybackStateStore.shared.isDLNAMuted = prevDLNAMuted
            }
        }

        manager.isEnabled = true
        manager.lock.withLock {
            manager.discoveredRenderers.removeAll()
        }

        // 1. Simulate cold launch with a persisted ActiveDLNARendererUID whose renderer is offline / unreachable
        manager.activeRendererUID = "dlna:uuid:offline-sdm-transport-10-10-30-22"
        PlaybackStateStore.shared.withLock {
            PlaybackStateStore.shared.isDLNAMuted = true
        }
        var dsd512Cfg = EngineConfiguration(mode: .sdmDoP, profile: .superWide, dsdRate: .dsd512)
        dsd512Cfg.targetDeviceUID = nil
        AudioEngineController.shared.withStateLock {
            AudioEngineController.shared._cachedConfig = dsd512Cfg
        }

        XCTAssertTrue(manager.hasActiveRenderer)
        XCTAssertNil(manager.getActiveRenderer())

        // Even during the 0..4.5s startup grace window before timeout, PlayerStatus must NEVER report
        // ghost `isDlnaActive = true` + placeholder `"Аудиоустройство"` ("СЕТЕВОЙ ЦАП / 48 кГц / Аудиоустройство").
        var status = PlayerStatus(
            playerState: "playing",
            position: 12.0,
            duration: 210.0,
            volume: 100,
            shuffle: false,
            repeatMode: "off",
            playlist: "",
            isRadio: false,
            audioQuality: "Lossless (ALAC 24-bit/48kHz)",
            track: TrackInfo(
                id: "local-mac-speakers-qa81",
                name: "Prove",
                artist: "ONE OK ROCK",
                album: "Luxury Disease",
                duration: 210.0,
                isLocal: true,
                sampleRate: 48_000,
                bitDepth: 24
            ),
            audioDeviceName: "Аудиоустройство",
            audioDeviceSampleRate: 44100.0,
            audioDeviceBitDepth: 16,
            isBitPerfect: false
        )
        _ = PlayerStatusEngine.shared.applyLiveAudioPipelineOverlay(to: &status, updateTapFormatIfNeeded: false)
        XCTAssertEqual(status.isDlnaActive, false, "Offline persisted DLNA UID must never mark PlayerStatus.isDlnaActive = true")
        if let localDef = CoreAudioDeviceManager.shared.getDefaultOutputDevice() {
            XCTAssertEqual(status.audioDeviceName, localDef.name, "Local Mac speakers / CoreAudio default output name must be shown instead of 'Аудиоустройство'")
            let resolvedTopoDev = SignalPathTopologyStore.resolveActiveOutputDevice()
            XCTAssertFalse(resolvedTopoDev?.key.hasPrefix("dlna:") ?? false)
            XCTAssertEqual(resolvedTopoDev?.name, localDef.name)
        }

        // 2. Startup discovery timeout fires -> cleanly deselects offline renderer, clears DLNA mute, and resets DSD512 to Bit-Perfect
        XCTAssertTrue(manager.fallbackFromOfflinePersistedRendererIfNeeded())
        XCTAssertNil(manager.activeRendererUID)
        XCTAssertFalse(manager.hasActiveRenderer)
        XCTAssertFalse(PlaybackStateStore.shared.withLock { PlaybackStateStore.shared.isDLNAMuted })
        XCTAssertEqual(AudioEngineController.shared.currentConfigurationSnapshot().mode, .bitPerfectPassthrough)
        XCTAssertFalse(manager.fallbackFromOfflinePersistedRendererIfNeeded(), "Second fallback call with no persisted UID must be a no-op")

        // 3. When the persisted renderer IS online and discovered, fallback must NOT deselect it
        let onlineRenderer = DiscoveredDLNARenderer(
            id: "uuid:online-sdm-transport-qa81",
            friendlyName: "SDM Audio Transport",
            manufacturer: "SDM Lab",
            modelName: "sdm-ctl",
            locationURL: URL(string: "http://192.168.254.22:49152/upnp/description.xml")!
        )
        manager.registerDevice(onlineRenderer)
        XCTAssertNotNil(manager.selectRenderer(uid: "dlna:\(onlineRenderer.id)"))
        XCTAssertFalse(manager.fallbackFromOfflinePersistedRendererIfNeeded())
        XCTAssertEqual(manager.getActiveRenderer()?.friendlyName, "SDM Audio Transport")

        await AudioEngineController.shared.updateConfiguration(prevConfig)
    }
}
