//
//  DLNADiscoveryManager+SSDPAndRegistry.swift
//  AMRMac
//
//  SSDP UDP M-SEARCH socket, BluOS probing, LAN SSRF URL validation, 512 KB
//  no-redirect description fetching, anti-self-discovery filter, and <=64 registry.
//

import Darwin
import Foundation

extension DLNADiscoveryManager {
    internal func setupUDPSocket() {
        if let existingSource = readSource {
            udpSocketFD = -1
            readSource = nil
            existingSource.cancel()
        } else if udpSocketFD >= 0 {
            close(udpSocketFD)
            udpSocketFD = -1
        }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            NSLog("[DLNADiscovery] ❌ Failed to create UDP socket: %d", errno)
            return
        }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0
        bindAddr.sin_addr.s_addr = in_addr_t(INADDR_ANY)

        let bindRes = withUnsafePointer(to: &bindAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bindRes < 0 {
            NSLog("[DLNADiscovery] ❌ Failed to bind UDP socket: %d", errno)
            close(fd)
            return
        }

        var loop: u_char = 1
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<u_char>.size))

        var ttl: u_char = 4
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<u_char>.size))

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        self.udpSocketFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.readIncomingDatagram()
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        self.readSource = source
    }

    public func sendMSearch() {
        queue.async { [weak self] in
            self?.sendMSearchOnQueue()
        }
    }

    internal func sendMSearchOnQueue() {
        guard udpSocketFD >= 0 else { return }

        let targets = [
            "urn:schemas-upnp-org:device:MediaRenderer:1",
            "urn:schemas-upnp-org:service:AVTransport:1",
            SDMLinkConstants.ssdpSearchTarget
        ]

        var destAddr = sockaddr_in()
        destAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destAddr.sin_family = sa_family_t(AF_INET)
        destAddr.sin_port = in_port_t(1900).bigEndian
        inet_pton(AF_INET, "239.255.255.250", &destAddr.sin_addr)

        for target in targets {
            let mx = (target == SDMLinkConstants.ssdpSearchTarget) ? 1 : 3
            let msearch = [
                "M-SEARCH * HTTP/1.1",
                "HOST: 239.255.255.250:1900",
                "MAN: \"ssdp:discover\"",
                "MX: \(mx)",
                "ST: \(target)",
                "",
                ""
            ].joined(separator: "\r\n")

            let data = Array(msearch.utf8)
            _ = withUnsafePointer(to: &destAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(udpSocketFD, data, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    // MARK: - Manual UPnP / DLNA Hosts (Cross-VLAN Unicast Discovery)

    public static let manualHostsDefaultsKey = "DLNAManualHosts"

    public var manualDLNAHosts: [String] {
        let raw = AppStorageProvider.shared.stringArray(forKey: Self.manualHostsDefaultsKey) ?? []
        var result: [String] = []
        for entry in raw {
            if let normalized = Self.normalizeManualHostEntry(entry), !result.contains(normalized) {
                result.append(normalized)
            }
        }
        return result
    }

    /// Validates and normalizes a manual UPnP/DLNA host entry:
    /// - Plain RFC1918 / ULA IP (`192.168.1.20`)
    /// - `IP:port` (`192.168.1.20:49152`)
    /// - Full `http(s)://ip[:port]/path` device description URL (`http://192.168.1.20:49152/upnp/description.xml`)
    public static func normalizeManualHostEntry(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("sdmlink://") {
            let rest = String(trimmed.dropFirst("sdmlink://".count))
            let hostPortPart = rest.split(separator: "/").first.map(String.init) ?? rest
            if hostPortPart.hasPrefix("["), let closeIdx = hostPortPart.firstIndex(of: "]") {
                let rawV6 = String(hostPortPart[hostPortPart.index(after: hostPortPart.startIndex)..<closeIdx])
                let after = hostPortPart[hostPortPart.index(after: closeIdx)...]
                guard let ip = normalizeLiteralIP(rawV6), isAllowedLANHostIP(ip) else { return nil }
                if after.isEmpty {
                    return "sdmlink://[\(ip)]:\(SDMLinkConstants.defaultTCPPort)"
                }
                if after.hasPrefix(":"), let port = Int(after.dropFirst()), (1024...65535).contains(port) {
                    return "sdmlink://[\(ip)]:\(port)"
                }
                return nil
            }
            if let ip = normalizeLiteralIP(hostPortPart), isAllowedLANHostIP(ip) {
                let hostBracketed = ip.contains(":") ? "[\(ip)]" : ip
                return "sdmlink://\(hostBracketed):\(SDMLinkConstants.defaultTCPPort)"
            }
            let colonParts = hostPortPart.split(separator: ":", omittingEmptySubsequences: false)
            if colonParts.count == 2,
               let port = Int(colonParts[1]),
               (1024...65535).contains(port),
               let ip = normalizeLiteralIP(String(colonParts[0])),
               !ip.contains(":"),
               isAllowedLANHostIP(ip) {
                return "sdmlink://\(ip):\(port)"
            }
            return nil
        }

        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            guard let url = URL(string: trimmed), isAllowedLANRendererURL(url) else {
                return nil
            }
            return url.absoluteString
        }

        if trimmed.hasPrefix("["), let closeIdx = trimmed.firstIndex(of: "]") {
            let rawV6 = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
            let after = trimmed[trimmed.index(after: closeIdx)...]
            guard let ip = normalizeLiteralIP(rawV6), isAllowedLANHostIP(ip) else { return nil }
            if after.isEmpty {
                return ip
            }
            if after.hasPrefix(":"), let port = Int(after.dropFirst()), (1024...65535).contains(port) {
                return "[\(ip)]:\(port)"
            }
            return nil
        }

        if let ip = normalizeLiteralIP(trimmed) {
            let probeURLStr = ip.contains(":") ? "http://[\(ip)]:1900" : "http://\(ip):1900"
            guard let probeURL = URL(string: probeURLStr), isAllowedLANRendererURL(probeURL) else {
                return nil
            }
            return ip
        }

        // Check `IPv4:port` format
        let colonParts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        if colonParts.count == 2,
           let port = Int(colonParts[1]),
           (1024...65535).contains(port),
           let ip = normalizeLiteralIP(String(colonParts[0])),
           !ip.contains(":"),
           let probeURL = URL(string: "http://\(ip):\(port)"),
           isAllowedLANRendererURL(probeURL) {
            return "\(ip):\(port)"
        }

        return nil
    }

    public static func parseManualHostList(_ rawText: String) -> (valid: [String], invalid: [String]) {
        let separators = CharacterSet(charactersIn: ",;\n\t ")
        let tokens = rawText
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var valid: [String] = []
        var invalid: [String] = []
        for token in tokens {
            if let norm = normalizeManualHostEntry(token) {
                if !valid.contains(norm) {
                    valid.append(norm)
                }
            } else {
                invalid.append(token)
            }
        }
        return (valid, invalid)
    }

    @discardableResult
    public func setManualDLNAHosts(_ rawEntries: [String]) -> [String] {
        var normalized: [String] = []
        for entry in rawEntries {
            if let norm = Self.normalizeManualHostEntry(entry), !normalized.contains(norm) {
                normalized.append(norm)
            }
        }
        AppStorageProvider.shared.set(normalized, forKey: Self.manualHostsDefaultsKey)
        if isEnabled && !normalized.isEmpty {
            queue.async { [weak self] in
                self?.probeKnownDLNAHosts()
            }
        }
        return normalized
    }

    public func refreshDiscovery() {
        guard isEnabled else { return }
        queue.async { [weak self] in
            guard let self = self, self.isEnabled else { return }
            if self.udpSocketFD < 0 {
                self.setupUDPSocket()
            }
            let manualCount = self.manualDLNAHosts.count
            NSLog("[DLNADiscovery] 🔄 Manual discovery refresh (multicast M-SEARCH + %d manual UPnP hosts)", manualCount)
            self.sendMSearchOnQueue()
            self.probeKnownDLNAHosts()
            self.probeKnownBluOSHosts()
        }
    }

    public func probeKnownDLNAHosts() {
        let hosts = manualDLNAHosts
        guard !hosts.isEmpty else { return }
        for entry in hosts {
            probeManualDLNAHost(entry)
        }
    }

    public func probeManualDLNAHost(_ entry: String) {
        guard let normalized = Self.normalizeManualHostEntry(entry) else { return }
        let lower = normalized.lowercased()
        if lower.hasPrefix("sdmlink://") {
            let rest = String(normalized.dropFirst("sdmlink://".count))
            var hostStr = rest
            var tcpPort = SDMLinkConstants.defaultTCPPort
            if rest.hasPrefix("["), let closeIdx = rest.firstIndex(of: "]") {
                hostStr = String(rest[rest.index(after: rest.startIndex)..<closeIdx])
                let after = rest[rest.index(after: closeIdx)...]
                if after.hasPrefix(":"), let p = UInt16(after.dropFirst()), p > 0 {
                    tcpPort = p
                }
            } else {
                let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
                if parts.count == 2, let p = UInt16(parts[1]), p > 0 {
                    hostStr = String(parts[0])
                    tcpPort = p
                }
            }
            if let ip = Self.normalizeLiteralIP(hostStr), Self.isAllowedLANHostIP(ip) {
                let info = SDMLinkEndpointInfo(host: ip, tcpPort: tcpPort, udpPort: tcpPort)
                registerOrMergeSDMLinkEndpoint(
                    info: info,
                    friendlyName: "SDM-Link (\(ip))",
                    explicitUDN: nil,
                    locationURL: nil
                )
                if !ip.contains(":") {
                    sendUnicastMSearch(to: ip, port: 1900)
                    if let descURL = URL(string: "http://\(ip):\(SDMLinkConstants.defaultUPnPDescriptionPort)/upnp/description.xml") {
                        fetchDeviceDescription(from: descURL)
                    }
                }
            }
            return
        }

        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            if let url = URL(string: normalized) {
                fetchDeviceDescription(from: url)
            }
            return
        }

        let parts = normalized.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2,
           let port = Int(parts[1]),
           !normalized.contains("["),
           let ip = Self.normalizeLiteralIP(String(parts[0])),
           !ip.contains(":") {
            sendUnicastMSearch(to: ip, port: 1900)
            for path in ["/upnp/description.xml", "/description.xml"] {
                if let url = URL(string: "http://\(ip):\(port)\(path)") {
                    fetchDeviceDescription(from: url)
                }
            }
            return
        }

        sendUnicastMSearch(to: normalized, port: 1900)
        if !normalized.contains(":"),
           let descURL = URL(string: "http://\(normalized):\(SDMLinkConstants.defaultUPnPDescriptionPort)/upnp/description.xml") {
            fetchDeviceDescription(from: descURL)
        }
    }

    public func sendUnicastMSearch(to hostIP: String, port: UInt16 = 1900) {
        guard let ip = Self.normalizeLiteralIP(hostIP), !ip.contains(":") else { return }
        let probeURLStr = "http://\(ip):\(port)"
        guard let probeURL = URL(string: probeURLStr), Self.isAllowedLANRendererURL(probeURL) else {
            return
        }

        let sendBlock: () -> Void = { [weak self] in
            guard let self = self else { return }
            if self.udpSocketFD < 0 {
                guard self.isEnabled else { return }
                self.setupUDPSocket()
            }
            guard self.udpSocketFD >= 0 else { return }

            let targets = [
                "urn:schemas-upnp-org:device:MediaRenderer:1",
                "urn:schemas-upnp-org:service:AVTransport:1",
                SDMLinkConstants.ssdpSearchTarget
            ]

            var destAddr = sockaddr_in()
            destAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            destAddr.sin_family = sa_family_t(AF_INET)
            destAddr.sin_port = in_port_t(port).bigEndian
            guard inet_pton(AF_INET, ip, &destAddr.sin_addr) == 1 else { return }

            for target in targets {
                let msearch = [
                    "M-SEARCH * HTTP/1.1",
                    "HOST: 239.255.255.250:1900",
                    "MAN: \"ssdp:discover\"",
                    "MX: 2",
                    "ST: \(target)",
                    "",
                    ""
                ].joined(separator: "\r\n")

                let data = Array(msearch.utf8)
                _ = withUnsafePointer(to: &destAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(self.udpSocketFD, data, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        queue.async(execute: sendBlock)
    }

    public func probeKnownBluOSHosts() {
        let hosts = AppStorageProvider.shared.stringArray(forKey: "BluOSKnownHosts") ?? []
        for host in hosts {
            probeBluOS(host: host)
        }
    }

    public func probeBluOS(host: String, port: Int = 11000) {
        guard (1...65535).contains(port),
              let syncURL = URL(string: "http://\(host):\(port)/SyncStatus"),
              let baseURL = URL(string: "http://\(host):\(port)"),
              Self.isAllowedLANRendererURL(syncURL),
              Self.isAllowedLANRendererURL(baseURL) else {
            return
        }
        var request = URLRequest(url: syncURL)
        request.timeoutInterval = 3.0
        BoundedNoRedirectHTTPClient.shared.fetch(request: request, maxBytes: 256 * 1024) { [weak self] data, response, error in
            guard let self = self,
                  error == nil,
                  response?.statusCode == 200,
                  let data = data,
                  let xml = String(data: data, encoding: .utf8),
                  (xml.contains("<SyncStatus") || xml.contains("<status")) else {
                return
            }

            let name = self.extractXMLAttribute(attr: "name", from: xml) ?? "Bluesound Player"
            let brand = self.extractXMLAttribute(attr: "brand", from: xml) ?? "Bluesound"
            let modelName = self.extractXMLAttribute(attr: "modelName", from: xml) ?? "NODE NANO"
            let mac = self.extractXMLAttribute(attr: "mac", from: xml) ?? host
            let cleanMac = mac.replacingOccurrences(of: ":", with: "").uppercased()

            let uid = "bluos:\(cleanMac)"
            let friendlyTitle = "\(name) (\(brand) \(modelName))"

            let renderer = DiscoveredDLNARenderer(
                id: uid,
                friendlyName: friendlyTitle,
                manufacturer: brand,
                modelName: modelName,
                locationURL: syncURL,
                avTransportControlURL: nil,
                renderingControlURL: nil,
                isBluOS: true,
                bluOSBaseURL: baseURL,
                lastSeen: Date()
            )

            var hosts = AppStorageProvider.shared.stringArray(forKey: "BluOSKnownHosts") ?? []
            if !hosts.contains(host) {
                hosts.append(host)
                AppStorageProvider.shared.set(hosts, forKey: "BluOSKnownHosts")
            }

            self.registerDevice(renderer)
        }
    }

    // MARK: - SSDP Parsing, SSRF Validation & Registry

    private static func extractSocketSenderIP(_ storage: inout sockaddr_storage) -> String? {
        return withUnsafePointer(to: &storage) { ptr in
            let family = Int32(ptr.pointee.ss_family)
            if family == AF_INET {
                return ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sinPtr in
                    var addr = sinPtr.pointee.sin_addr
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
                    return String(cString: buf)
                }
            } else if family == AF_INET6 {
                return ptr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6Ptr in
                    var addr6 = sin6Ptr.pointee.sin6_addr
                    var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    guard inet_ntop(AF_INET6, &addr6, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
                    let raw = String(cString: buf)
                    if let pct = raw.firstIndex(of: "%") {
                        return String(raw[..<pct])
                    }
                    return raw
                }
            }
            return nil
        }
    }

    internal static func normalizeLiteralIP(_ rawHost: String) -> String? {
        var clean = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[] \t\r\n")).lowercased()
        if let pct = clean.firstIndex(of: "%") {
            clean = String(clean[..<pct])
        }
        guard !clean.isEmpty else { return nil }
        if clean.hasPrefix("::ffff:") {
            clean = String(clean.dropFirst("::ffff:".count))
        }
        var addr4 = in_addr()
        if inet_pton(AF_INET, clean, &addr4) == 1 {
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &addr4, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                return String(cString: buf)
            }
            return clean
        }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, clean, &addr6) == 1 {
            let rawBytes = withUnsafeBytes(of: &addr6) { Array($0) }
            if rawBytes.count == 16 && rawBytes[0..<10].allSatisfy({ $0 == 0 }) && rawBytes[10] == 0xFF && rawBytes[11] == 0xFF {
                return "\(rawBytes[12]).\(rawBytes[13]).\(rawBytes[14]).\(rawBytes[15])"
            }
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if inet_ntop(AF_INET6, &addr6, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                return String(cString: buf).lowercased()
            }
            return clean
        }
        return nil
    }

    public static func isAllowedLANHostIP(_ rawHost: String) -> Bool {
        guard let ip = normalizeLiteralIP(rawHost) else {
            return false
        }

        var addr4 = in_addr()
        if inet_pton(AF_INET, ip, &addr4) == 1 {
            let hostOrder = UInt32(bigEndian: addr4.s_addr)
            let b0 = Int((hostOrder >> 24) & 0xFF)
            let b1 = Int((hostOrder >> 16) & 0xFF)
            let b2 = Int((hostOrder >> 8) & 0xFF)
            let b3 = Int(hostOrder & 0xFF)

            if b0 == 127 || b0 == 0 || b0 >= 224 || b3 == 255 {
                return false
            }
            if b0 == 169 && b1 == 254 && b2 == 169 && b3 == 254 {
                return false
            }
            if b0 == 10 { return true }
            if b0 == 172 && (16...31).contains(b1) { return true }
            if b0 == 192 && b1 == 168 { return true }
            if b0 == 169 && b1 == 254 { return true }
            return false
        }

        var addr6 = in6_addr()
        if inet_pton(AF_INET6, ip, &addr6) == 1 {
            let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
            guard bytes.count == 16 else { return false }
            let isAllZero = bytes.allSatisfy { $0 == 0 }
            let isLoopback = bytes.dropLast().allSatisfy({ $0 == 0 }) && bytes[15] == 1
            if isAllZero || isLoopback || bytes[0] == 0xFF {
                return false
            }
            if (bytes[0] & 0xFE) == 0xFC { return true }
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }
            return false
        }

        return false
    }

    public static func isAllowedLANRendererURL(_ url: URL, expectedSenderIP: String? = nil) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        guard url.user == nil && url.password == nil else {
            return false
        }
        guard let rawHost = url.host, let ip = normalizeLiteralIP(rawHost) else {
            return false
        }

        if let senderRaw = expectedSenderIP, !senderRaw.isEmpty {
            guard let senderIP = normalizeLiteralIP(senderRaw), senderIP == ip else {
                return false
            }
        }

        return isAllowedLANHostIP(ip)
    }

    private func readIncomingDatagram() {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while udpSocketFD >= 0 {
            var srcAddr = sockaddr_storage()
            var addrLen = socklen_t(MemoryLayout<sockaddr_storage>.size)

            let bytesRead = withUnsafeMutablePointer(to: &srcAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(udpSocketFD, &buffer, buffer.count, 0, $0, &addrLen)
                }
            }

            guard bytesRead > 0 else { break }
            let senderIP = Self.extractSocketSenderIP(&srcAddr)
            if let text = String(bytes: buffer[0..<bytesRead], encoding: .utf8) {
                processSSDPMessage(text, senderIP: senderIP)
            }
        }
    }

    internal static func extractCanonicalUDN(fromUSN usn: String) -> String? {
        let trimmed = usn.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let range = trimmed.range(of: "::") {
            let prefix = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            return prefix.isEmpty ? nil : prefix
        }
        return trimmed
    }

    private static func isDifferentIPv4Slash24Subnet(_ ipA: String, _ ipB: String) -> Bool {
        var a4 = in_addr()
        var b4 = in_addr()
        guard inet_pton(AF_INET, ipA, &a4) == 1, inet_pton(AF_INET, ipB, &b4) == 1 else {
            return false
        }
        let ha = UInt32(bigEndian: a4.s_addr) & 0xFFFF_FF00
        let hb = UInt32(bigEndian: b4.s_addr) & 0xFFFF_FF00
        return ha != hb
    }

    public func registerOrMergeSDMLinkEndpoint(
        info: SDMLinkEndpointInfo,
        friendlyName: String?,
        explicitUDN: String?,
        locationURL: URL?,
        isCrossHostRelay: Bool = false
    ) {
        let cleanExplicitUDN = explicitUDN?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = friendlyName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostBracketed = info.host.contains(":") ? "[\(info.host)]" : info.host
        let fallbackLocURL = URL(string: "http://\(hostBracketed):\(SDMLinkConstants.defaultUPnPDescriptionPort)/upnp/description.xml")!
        let candidateLocURL = (locationURL != nil && Self.isAllowedLANRendererURL(locationURL!)) ? locationURL! : fallbackLocURL

        if isSelfDevice(
            udn: cleanExplicitUDN ?? "sdmlink:\(info.host):\(info.tcpPort)",
            location: candidateLocURL,
            friendlyName: cleanName ?? ""
        ) {
            return
        }

        var didChangeExistingCaps = false
        var migratedActiveUID = false

        lock.lock()
        // Anti-hijack guard: unauthenticated cross-host SSDP relay packet must never overwrite an existing UDN owned by a different IP
        if isCrossHostRelay,
           let udn = cleanExplicitUDN, !udn.isEmpty,
           let existingByUDN = discoveredRenderers[udn] {
            let existingHost = Self.normalizeLiteralIP(existingByUDN.locationURL.host ?? "") ?? existingByUDN.sdmLink?.host ?? ""
            if !existingHost.isEmpty && existingHost != info.host {
                lock.unlock()
                NSLog("[DLNADiscovery] 🛡️ Blocked cross-host SSDP X-SDM-LINK UDN hijack attempt for %@ (%@ vs existing %@)", udn, info.host, existingHost)
                return
            }
        }
        let matchedExisting: DiscoveredDLNARenderer? = {
            if let udn = cleanExplicitUDN, !udn.isEmpty, let byUDN = discoveredRenderers[udn] {
                return byUDN
            }
            if let byEndpoint = discoveredRenderers.values.first(where: {
                !$0.isBluOS && $0.sdmLink?.host == info.host && $0.sdmLink?.tcpPort == info.tcpPort
            }) {
                return byEndpoint
            }
            return discoveredRenderers.values.first(where: {
                !$0.isBluOS && Self.normalizeLiteralIP($0.locationURL.host ?? "") == info.host
            })
        }()

        let targetID: String = {
            if let udn = cleanExplicitUDN, !udn.isEmpty {
                return udn
            }
            if let existing = matchedExisting {
                return existing.id
            }
            return "sdmlink:\(info.host):\(info.tcpPort)"
        }()

        if let existing = matchedExisting, existing.id != targetID {
            discoveredRenderers.removeValue(forKey: existing.id)
            let activeRaw = AppStorageProvider.shared.string(forKey: Self.activeRendererDefaultsKey) ?? ""
            if activeRaw == existing.id || activeRaw == "dlna:\(existing.id)" {
                AppStorageProvider.shared.set("dlna:\(targetID)", forKey: Self.activeRendererDefaultsKey)
                migratedActiveUID = true
            }
            if let savedVol = rendererVolumesByUID.removeValue(forKey: existing.id), rendererVolumesByUID[targetID] == nil {
                rendererVolumesByUID[targetID] = savedVol
            }
        }

        let resolvedName: String = {
            if let n = cleanName, !n.isEmpty, !n.hasPrefix("SDM-Link (") {
                return n
            }
            if let ex = matchedExisting, !ex.friendlyName.isEmpty, ex.friendlyName != "Unknown DLNA Renderer" {
                return ex.friendlyName
            }
            if let n = cleanName, !n.isEmpty {
                return n
            }
            return "SDM Audio Transport (\(info.host))"
        }()

        let resolvedManufacturer: String = {
            if let ex = matchedExisting, !ex.manufacturer.isEmpty, ex.manufacturer != "Unknown" {
                return ex.manufacturer
            }
            return "SDM Lab"
        }()

        let resolvedModel: String = {
            if let ex = matchedExisting, !ex.modelName.isEmpty, ex.modelName != "MediaRenderer" {
                return ex.modelName
            }
            return "SDM-Link v1 ALSA Transport"
        }()

        let resolvedLocation: URL = {
            if let loc = locationURL, Self.isAllowedLANRendererURL(loc) {
                return loc
            }
            return matchedExisting?.locationURL ?? fallbackLocURL
        }()

        let resolvedSDMLink = resolveMergedSDMLinkEndpointLocked(
            incoming: info,
            existing: matchedExisting?.sdmLink
        )

        if let ex = matchedExisting {
            didChangeExistingCaps = (ex.sdmLink != resolvedSDMLink) || (ex.friendlyName != resolvedName) || migratedActiveUID
        }

        let merged = DiscoveredDLNARenderer(
            id: targetID,
            friendlyName: resolvedName,
            manufacturer: resolvedManufacturer,
            modelName: resolvedModel,
            locationURL: resolvedLocation,
            avTransportControlURL: matchedExisting?.avTransportControlURL,
            renderingControlURL: matchedExisting?.renderingControlURL,
            connectionManagerControlURL: matchedExisting?.connectionManagerControlURL,
            isBluOS: false,
            bluOSBaseURL: nil,
            supportsNativeDSD: matchedExisting?.upnpSupportsNativeDSD ?? false,
            preferredDSDContainer: matchedExisting?.preferredDSDContainer ?? .dff,
            preferredDSDMimeType: matchedExisting?.preferredDSDMimeType ?? "audio/x-dff",
            supportsHiResNOS: matchedExisting?.upnpSupportsHiResNOS ?? false,
            sinkProtocolInfo: matchedExisting?.sinkProtocolInfo ?? "",
            sdmLink: resolvedSDMLink,
            lastSeen: Date()
        )
        lock.unlock()

        registerDevice(merged, forceNotifyIfUpdated: didChangeExistingCaps)
        probeSDMLinkLiveStatusIfNeeded(host: resolvedSDMLink.host, force: false)
    }

    public func processSSDPMessage(_ text: String, senderIP: String? = nil) {
        guard text.contains("200 OK") || text.contains("NOTIFY") else { return }

        let locationURL = extractHeader("LOCATION", from: text).flatMap(URL.init(string:))
        let usn = extractHeader("USN", from: text) ?? ""

        // 1. SDM-Link v1 direct SSDP discovery (`X-SDM-LINK` + `X-SDM-LINK-NAME`, works across inter-VLAN SSDP relays without XML/mDNS)
        if let xSdmLink = extractHeader("X-SDM-LINK", from: text), !xSdmLink.isEmpty {
            let normSender = senderIP.flatMap(Self.normalizeLiteralIP)
            let senderAllowed = (senderIP == nil || senderIP!.isEmpty || (normSender != nil && Self.isAllowedLANHostIP(normSender!)))
            let locAllowed = (locationURL == nil || Self.isAllowedLANRendererURL(locationURL!))
            if senderAllowed && locAllowed,
               let sdmInfo = SDMLinkEndpointInfo.parse(
                   headerValue: xSdmLink,
                   locationURL: locationURL,
                   fallbackHost: senderIP
               ) {
                let isCrossHost = (normSender != nil && normSender != sdmInfo.host)
                // Same-subnet devices never relay SSDP for a different IP; only accept cross-host LOCATION across different /24 VLANs
                if !isCrossHost || Self.isDifferentIPv4Slash24Subnet(normSender!, sdmInfo.host) {
                    let sdmName = extractHeader("X-SDM-LINK-NAME", from: text)
                    let canonicalUDN = Self.extractCanonicalUDN(fromUSN: usn)
                    registerOrMergeSDMLinkEndpoint(
                        info: sdmInfo,
                        friendlyName: sdmName,
                        explicitUDN: canonicalUDN,
                        locationURL: locationURL,
                        isCrossHostRelay: isCrossHost
                    )
                } else {
                    NSLog("[DLNADiscovery] 🛡️ Blocked same-subnet spoofed X-SDM-LINK LOCATION (%@ from sender %@)", sdmInfo.host, normSender ?? "unknown")
                }
            }
        }

        guard let locationURL else {
            return
        }

        if isSelfDevice(udn: usn, location: locationURL, friendlyName: "") {
            return
        }

        guard Self.isAllowedLANRendererURL(locationURL, expectedSenderIP: senderIP) else {
            if extractHeader("X-SDM-LINK", from: text) == nil {
                NSLog("[DLNADiscovery] 🛡️ Blocked disallowed or spoofed SSDP LOCATION URL: %@ (sender: %@)", locationURL.absoluteString, senderIP ?? "unknown")
            }
            return
        }

        fetchDeviceDescription(from: locationURL)
    }

    public func fetchDeviceDescription(from url: URL) {
        guard Self.isAllowedLANRendererURL(url) else {
            NSLog("[DLNADiscovery] 🛡️ Blocked fetchDeviceDescription for disallowed URL: %@", url.absoluteString)
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 4.0
        BoundedNoRedirectHTTPClient.shared.fetch(request: request, maxBytes: 512 * 1024) { [weak self] data, response, error in
            guard let self = self,
                  error == nil,
                  let statusCode = response?.statusCode,
                  (200...299).contains(statusCode),
                  let data = data,
                  let xml = String(data: data, encoding: .utf8) else {
                return
            }
            self.parseAndRegisterDevice(xml: xml, locationURL: url)
        }
    }

    /// Анализирует UPnP `ConnectionManager:1#GetProtocolInfo` (`<Sink>`) и метаданные устройства,
    /// определяя поддержку потокового `Native DSD` (`.dff` / `.dsf`, вплоть до `DSD512`) и `HQ NOS PCM`.
    /// Для `BluOS` и обычных PCM-стримеров (`<= 192 кГц`) всегда возвращает `supportsNativeDSD = false`.
    public static func evaluateSinkProtocolInfo(
        _ sinkRaw: String,
        friendlyName: String = "",
        manufacturer: String = "",
        modelName: String = "",
        modelDescription: String = "",
        isBluOS: Bool = false
    ) -> (supportsNativeDSD: Bool, container: NetworkDSDContainer, mimeType: String, supportsHiResNOS: Bool) {
        if isBluOS {
            return (false, .dff, "audio/x-dff", false)
        }

        let unescapedSink = sinkRaw
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if !unescapedSink.isEmpty {
            var advertisedMimes: [String] = []
            var hasWildcardMime = false
            for entry in unescapedSink.split(separator: ",") {
                let parts = entry.split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count >= 3 else { continue }
                let proto = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard proto == "http-get" || proto == "*" else { continue }
                let rawMime = parts[2].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let cleanMime = rawMime.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? rawMime
                if cleanMime == "*" || cleanMime == "audio/*" {
                    hasWildcardMime = true
                } else if !cleanMime.isEmpty && !advertisedMimes.contains(cleanMime) {
                    advertisedMimes.append(cleanMime)
                }
            }

            let explicitDffCandidates = ["audio/x-dff", "audio/dff", "application/x-dff"]
            if let matchedDFF = explicitDffCandidates.first(where: { advertisedMimes.contains($0) }) {
                return (true, .dff, matchedDFF, true)
            }

            let explicitDsfCandidates = ["audio/x-dsf", "audio/dsf", "application/x-dsf"]
            if let matchedDSF = explicitDsfCandidates.first(where: { advertisedMimes.contains($0) }) {
                return (true, .dsf, matchedDSF, true)
            }

            let genericDsdCandidates = ["audio/x-dsd", "audio/dsd"]
            if let matchedGenericDSD = genericDsdCandidates.first(where: { advertisedMimes.contains($0) }) {
                return (true, .dff, matchedGenericDSD, true)
            }

            if !hasWildcardMime {
                // Конкретный непустой Sink без DSD MIME (например, WiiM / Smart TV / MPD без DSD-плагинов) -> строго блокируем DSD
                return (false, .dff, "audio/x-dff", false)
            }
        }

        // Если GetProtocolInfo ещё не опрошен или вернул wildcard `http-get:*:*:*`, проверяем явные сигнатуры Linux ALSA / MPD UPnP эндпоинтов
        let meta = "\(friendlyName) \(manufacturer) \(modelName) \(modelDescription)".lowercased()
        let nonDSDVendors = ["bluesound", "bluos", "wiim", "linkplay", "sonos", "heos", "airplay", "chromecast", "samsung", "lg webos"]
        if nonDSDVendors.contains(where: { meta.contains($0) }) {
            return (false, .dff, "audio/x-dff", false)
        }
        let linuxDSDMarkers = [
            "upmpdcli", "upmpd", "music player daemon", "volumio", "moode", "ropieee",
            "dietpi", "nanopi", "amr-naa", "amr naa", "network audio adapter", "hqplayer",
            "sdm-ctl", "sdm audio", "sdm lab", "sdmlink"
        ]
        if linuxDSDMarkers.contains(where: { meta.contains($0) }) {
            return (true, .dff, "audio/x-dff", true)
        }
        return (false, .dff, "audio/x-dff", false)
    }

    public func parseAndRegisterDevice(xml: String, locationURL: URL) {
        let hasSDMLinkTag = (xml.range(of: "<X_SDMLINK", options: .caseInsensitive) != nil)
        guard xml.contains("urn:schemas-upnp-org:device:MediaRenderer:1")
            || xml.contains("MediaRenderer")
            || hasSDMLinkTag else {
            return
        }

        let friendlyName = extractXMLTagValue(tag: "friendlyName", from: xml) ?? (hasSDMLinkTag ? "SDM Audio Transport" : "Unknown DLNA Renderer")
        let manufacturer = extractXMLTagValue(tag: "manufacturer", from: xml) ?? (hasSDMLinkTag ? "SDM Lab" : "Unknown")
        let modelName = extractXMLTagValue(tag: "modelName", from: xml) ?? (hasSDMLinkTag ? "SDM-Link v1 ALSA Transport" : "MediaRenderer")
        let modelDescription = extractXMLTagValue(tag: "modelDescription", from: xml) ?? ""
        let udn = extractXMLTagValue(tag: "UDN", from: xml) ?? locationURL.absoluteString

        if isSelfDevice(udn: udn, location: locationURL, friendlyName: friendlyName, manufacturer: manufacturer, modelName: modelName) {
            NSLog("[DLNADiscovery] 🛡️ Ignored self AMR UPnP instance: '%@' (%@)", friendlyName, udn)
            return
        }

        let avTransportControlURL = extractServiceControlURL(serviceType: "AVTransport", from: xml, baseURL: locationURL)
        let renderingControlURL = extractServiceControlURL(serviceType: "RenderingControl", from: xml, baseURL: locationURL)
        let connectionManagerControlURL = extractServiceControlURL(serviceType: "ConnectionManager", from: xml, baseURL: locationURL)
        let xmlSDMLink = SDMLinkEndpointInfo.parseFromUPnPXML(xml, locationURL: locationURL)
        let locHostIP = locationURL.host.flatMap(Self.normalizeLiteralIP)
        if let rawPres = extractXMLTagValue(tag: "presentationURL", from: xml),
           let presURL = URL(string: rawPres),
           Self.isAllowedLANRendererURL(presURL),
           let presHost = presURL.host.flatMap(Self.normalizeLiteralIP),
           presHost == (xmlSDMLink?.host ?? locHostIP) {
            lock.withLock {
                sdmLinkStatusBaseURLByHost[presHost] = presURL
            }
        }

        var didUpgradeSyntheticSDMID = false
        let (existingProbed, mergedSDMLink): (DiscoveredDLNARenderer?, SDMLinkEndpointInfo?) = lock.withLock {
            let found: DiscoveredDLNARenderer?
            if let exact = discoveredRenderers[udn] {
                found = exact
            } else {
                let matchedByHost = discoveredRenderers.values.first(where: {
                    guard !$0.isBluOS else { return false }
                    if let sdm = xmlSDMLink, $0.sdmLink?.host == sdm.host && $0.sdmLink?.tcpPort == sdm.tcpPort {
                        return true
                    }
                    if let ip = locHostIP, $0.id.hasPrefix("sdmlink:"), $0.sdmLink?.host == ip {
                        return true
                    }
                    return false
                })
                if let matched = matchedByHost, matched.id.hasPrefix("sdmlink:"), matched.id != udn {
                    discoveredRenderers.removeValue(forKey: matched.id)
                    let activeRaw = AppStorageProvider.shared.string(forKey: Self.activeRendererDefaultsKey) ?? ""
                    if activeRaw == matched.id || activeRaw == "dlna:\(matched.id)" {
                        AppStorageProvider.shared.set("dlna:\(udn)", forKey: Self.activeRendererDefaultsKey)
                    }
                    if let savedVol = rendererVolumesByUID.removeValue(forKey: matched.id), rendererVolumesByUID[udn] == nil {
                        rendererVolumesByUID[udn] = savedVol
                    }
                    didUpgradeSyntheticSDMID = true
                }
                found = matchedByHost
            }
            let cachedSink = found?.sinkProtocolInfo ?? ""
            let candidateSDM = xmlSDMLink
                ?? found?.sdmLink
                ?? SDMLinkEndpointInfo.parseFromSinkProtocolInfo(cachedSink, locationURL: locationURL)
            let resolvedSDM = candidateSDM.map {
                resolveMergedSDMLinkEndpointLocked(incoming: $0, existing: found?.sdmLink)
            }
            return (found, resolvedSDM)
        }
        let cachedSink = existingProbed?.sinkProtocolInfo ?? ""
        let initialCaps = Self.evaluateSinkProtocolInfo(
            cachedSink,
            friendlyName: friendlyName,
            manufacturer: manufacturer,
            modelName: modelName,
            modelDescription: modelDescription,
            isBluOS: false
        )

        let renderer = DiscoveredDLNARenderer(
            id: udn,
            friendlyName: friendlyName,
            manufacturer: manufacturer,
            modelName: modelName,
            locationURL: locationURL,
            avTransportControlURL: avTransportControlURL,
            renderingControlURL: renderingControlURL,
            connectionManagerControlURL: connectionManagerControlURL,
            isBluOS: false,
            bluOSBaseURL: nil,
            supportsNativeDSD: initialCaps.supportsNativeDSD,
            preferredDSDContainer: initialCaps.container,
            preferredDSDMimeType: initialCaps.mimeType,
            supportsHiResNOS: initialCaps.supportsHiResNOS,
            sinkProtocolInfo: cachedSink,
            sdmLink: mergedSDMLink,
            lastSeen: Date()
        )
        registerDevice(renderer, forceNotifyIfUpdated: didUpgradeSyntheticSDMID || (existingProbed?.sdmLink != mergedSDMLink))

        if let sdm = mergedSDMLink {
            probeSDMLinkLiveStatusIfNeeded(host: sdm.host, force: false)
        }
        if cachedSink.isEmpty, connectionManagerControlURL != nil {
            probeRendererProtocolInfo(renderer: renderer, modelDescription: modelDescription)
        }
    }

    public func probeRendererProtocolInfo(renderer: DiscoveredDLNARenderer, modelDescription: String = "") {
        guard !PlaybackRouter.shared.isTestingEnvironment,
              !renderer.isBluOS,
              let cmURL = renderer.connectionManagerControlURL,
              Self.isAllowedLANRendererURL(cmURL) else {
            return
        }

        var request = URLRequest(url: cmURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 3.5
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"urn:schemas-upnp-org:service:ConnectionManager:1#GetProtocolInfo\"", forHTTPHeaderField: "SOAPACTION")

        let envelope = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
          <s:Body>
            <u:GetProtocolInfo xmlns:u="urn:schemas-upnp-org:service:ConnectionManager:1">
            </u:GetProtocolInfo>
          </s:Body>
        </s:Envelope>
        """
        request.httpBody = Data(envelope.utf8)

        BoundedNoRedirectHTTPClient.shared.fetch(request: request, maxBytes: 256 * 1024) { [weak self] data, response, error in
            guard let self = self,
                  error == nil,
                  let statusCode = response?.statusCode,
                  (200..<300).contains(statusCode),
                  let data = data,
                  let xml = String(data: data, encoding: .utf8) else {
                return
            }
            let sinkRaw = self.extractXMLTagValue(tag: "Sink", from: xml) ?? ""
            guard !sinkRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            self.applyProbedSinkProtocolInfo(sinkRaw, forRendererID: renderer.id, modelDescription: modelDescription)
        }
    }

    public func applyProbedSinkProtocolInfo(_ sinkRaw: String, forRendererID rendererID: String, modelDescription: String = "") {
        var didChangeCapabilities = false
        var updatedList: [DiscoveredDLNARenderer] = []
        var isActiveChanged = false

        lock.lock()
        if let existing = discoveredRenderers[rendererID] {
            let caps = Self.evaluateSinkProtocolInfo(
                sinkRaw,
                friendlyName: existing.friendlyName,
                manufacturer: existing.manufacturer,
                modelName: existing.modelName,
                modelDescription: modelDescription,
                isBluOS: existing.isBluOS
            )
            let mergedSDM = existing.sdmLink ?? SDMLinkEndpointInfo.parseFromSinkProtocolInfo(sinkRaw, locationURL: existing.locationURL)
            let updated = DiscoveredDLNARenderer(
                id: existing.id,
                friendlyName: existing.friendlyName,
                manufacturer: existing.manufacturer,
                modelName: existing.modelName,
                locationURL: existing.locationURL,
                avTransportControlURL: existing.avTransportControlURL,
                renderingControlURL: existing.renderingControlURL,
                connectionManagerControlURL: existing.connectionManagerControlURL,
                isBluOS: existing.isBluOS,
                bluOSBaseURL: existing.bluOSBaseURL,
                supportsNativeDSD: caps.supportsNativeDSD,
                preferredDSDContainer: caps.container,
                preferredDSDMimeType: caps.mimeType,
                supportsHiResNOS: caps.supportsHiResNOS,
                sinkProtocolInfo: sinkRaw,
                sdmLink: mergedSDM,
                lastSeen: existing.lastSeen
            )
            didChangeCapabilities = (existing.supportsNativeDSD != updated.supportsNativeDSD)
                || (existing.upnpSupportsNativeDSD != updated.upnpSupportsNativeDSD)
                || (existing.preferredDSDContainer != updated.preferredDSDContainer)
                || (existing.preferredDSDMimeType != updated.preferredDSDMimeType)
                || (existing.supportsHiResNOS != updated.supportsHiResNOS)
                || (existing.upnpSupportsHiResNOS != updated.upnpSupportsHiResNOS)
                || (existing.sdmLink != updated.sdmLink)
            discoveredRenderers[rendererID] = updated
            updatedList = Array(discoveredRenderers.values)
            let activeRaw = AppStorageProvider.shared.string(forKey: Self.activeRendererDefaultsKey) ?? ""
            isActiveChanged = didChangeCapabilities && (activeRaw == rendererID || activeRaw == "dlna:\(rendererID)")
            if caps.supportsNativeDSD && didChangeCapabilities {
                NSLog("[DLNADiscovery] ✨ UPnP Native DSD endpoint verified: '%@' (container=.%@, mime=%@, up to DSD512)",
                      updated.friendlyName, caps.container.rawValue, caps.mimeType)
            }
        }
        lock.unlock()

        if didChangeCapabilities {
            onDevicesChanged?(updatedList)
            scheduleDebouncedBroadcastAudioDevices()
            if isActiveChanged {
                WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
                WebSocketServer.shared.broadcastStatus(includeQueue: false)
                Task {
                    if AudioEngineController.shared.currentConfigurationSnapshot().mode != .bitPerfectPassthrough {
                        _ = await AudioEngineController.shared.startOrReconfigurePipeline()
                    }
                    self.refreshActiveRendererStreamForDSPChange()
                    await MainActor.run {
                        MenuManager.shared.updateMenuState()
                        SettingsWindow.refreshIfVisible()
                    }
                }
            } else if !PlaybackRouter.shared.isTestingEnvironment {
                Task { @MainActor in
                    MenuManager.shared.updateMenuState()
                    SettingsWindow.refreshIfVisible()
                }
            }
        }
    }

    public func registerDevice(_ renderer: DiscoveredDLNARenderer, forceNotifyIfUpdated: Bool = false) {
        if isSelfDevice(udn: renderer.id, location: renderer.locationURL, friendlyName: renderer.friendlyName, manufacturer: renderer.manufacturer, modelName: renderer.modelName) {
            return
        }

        lock.lock()
        let isNew = discoveredRenderers[renderer.id] == nil
        if isNew && discoveredRenderers.count >= Self.maxDiscoveredRenderers {
            let activeRaw = AppStorageProvider.shared.string(forKey: Self.activeRendererDefaultsKey) ?? ""
            let candidates = discoveredRenderers.values
                .filter { $0.id != activeRaw && "dlna:\($0.id)" != activeRaw }
                .sorted { $0.lastSeen < $1.lastSeen }
            if let oldest = candidates.first {
                discoveredRenderers.removeValue(forKey: oldest.id)
            }
        }
        discoveredRenderers[renderer.id] = renderer
        let currentList = Array(discoveredRenderers.values)
        lock.unlock()

        resolveAndCacheHostIfNeeded(renderer.locationURL.host)
        resolveAndCacheHostIfNeeded(renderer.bluOSBaseURL?.host)
        resolveAndCacheHostIfNeeded(renderer.sdmLink?.host)

        let isPersistedActiveRenderer = (activeRendererUID == renderer.id || activeRendererUID == "dlna:\(renderer.id)")
        if isPersistedActiveRenderer {
            lock.lock()
            pendingRendererFallbackWorkItem?.cancel()
            pendingRendererFallbackWorkItem = nil
            lock.unlock()
        }
        if isNew || forceNotifyIfUpdated {
            if isNew {
                if let sdm = renderer.sdmLink {
                    NSLog(
                        "[DLNADiscovery] ⚡️ Discovered SDM-Link v1 Endpoint: '%@' (%@:%u, %@, DSD%d, PCM %d Hz)",
                        renderer.friendlyName,
                        sdm.host,
                        sdm.tcpPort,
                        sdm.supportsUDPIso ? "UDP-ISO" : "TCP",
                        renderer.effectiveMaxDSDRate,
                        renderer.effectiveMaxPCMRateHz
                    )
                } else {
                    NSLog("[DLNADiscovery] 🎵 Discovered DLNA MediaRenderer: '%@' (%@ - %@) at %@",
                          renderer.friendlyName, renderer.manufacturer, renderer.modelName, renderer.locationURL.absoluteString)
                }
            }
            onDevicesChanged?(currentList)
            scheduleDebouncedBroadcastAudioDevices()
            if isPersistedActiveRenderer {
                WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
                WebSocketServer.shared.broadcastStatus(includeQueue: false)
                if !PlaybackRouter.shared.isTestingEnvironment {
                    Task {
                        if renderer.supportsNetworkDSPEngine,
                           AudioEngineController.shared.currentConfigurationSnapshot().mode != .bitPerfectPassthrough {
                            _ = await AudioEngineController.shared.startOrReconfigurePipeline()
                        } else {
                            await AudioEngineController.shared.suspendForDLNARouting()
                        }
                        WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
                        WebSocketServer.shared.broadcastStatus(includeQueue: false)
                        await MainActor.run {
                            MenuManager.shared.updateMenuState()
                            SettingsWindow.refreshIfVisible()
                        }
                    }
                }
            } else if !PlaybackRouter.shared.isTestingEnvironment {
                Task { @MainActor in
                    MenuManager.shared.updateMenuState()
                    SettingsWindow.refreshIfVisible()
                }
            }
        }

        if renderer.isBluOS,
           isPersistedActiveRenderer,
           bluOSPollingTask == nil {
            startBluOSStatusMonitoring(renderer: renderer)
        }
    }

    internal func scheduleDebouncedBroadcastAudioDevices() {
        lock.lock()
        broadcastDebounceWorkItem?.cancel()
        let work = DispatchWorkItem {
            WebSocketServer.shared.broadcastAudioDevices()
        }
        broadcastDebounceWorkItem = work
        lock.unlock()
        queue.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    public func isSelfDevice(udn: String, location: URL?, friendlyName: String, manufacturer: String = "", modelName: String = "") -> Bool {
        let selfUdn = SSDPService.shared.deviceUDN.lowercased()
        let selfUuid = SSDPService.shared.deviceUUID.lowercased()
        let lowerUdn = udn.lowercased()

        if !selfUdn.isEmpty && (lowerUdn == selfUdn || lowerUdn.contains(selfUdn) || lowerUdn.contains(selfUuid)) {
            return true
        }

        var isLocalHostLocation = false
        if let loc = location, let host = loc.host?.lowercased() {
            let localIPs = Set(WebSocketServer.shared.getLANIPAddresses().map { $0.lowercased() })
            if host == "127.0.0.1" || host == "localhost" || host == "::1" || localIPs.contains(host) {
                isLocalHostLocation = true
                let port = loc.port ?? 80
                if port == SSDPService.shared.httpPort || port == Int(WebSocketServer.shared.port) || port == 8090 {
                    return true
                }
            }
        }

        let lowerMan = manufacturer.lowercased()
        let lowerModel = modelName.lowercased()
        if lowerMan.contains("audio & music remote")
            || lowerMan.contains("audio &amp; music remote")
            || lowerModel == "amr-mediarenderer"
            || lowerModel == "amr-upnp"
            || (isLocalHostLocation && lowerMan.hasPrefix("amr")) {
            return true
        }

        let selfName = SSDPService.shared.friendlyName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedFriendly = friendlyName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !selfName.isEmpty && (trimmedFriendly == selfName || trimmedFriendly == "amr" || trimmedFriendly == "amr — audio & music remote (mac)" || trimmedFriendly == "audio & music remote (mac)") {
            return true
        }
        return false
    }

    public func getDiscoveredRenderers() -> [DiscoveredDLNARenderer] {
        lock.lock()
        defer { lock.unlock() }
        return Array(discoveredRenderers.values).sorted(by: { $0.friendlyName < $1.friendlyName })
    }

    public func getDiscoveredDevices() -> [[String: Any]] {
        return getDiscoveredRenderers().map { $0.dictionary }
    }

    public func getDiscoveredCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return discoveredRenderers.count
    }

    internal func cleanupStaleDevices() {
        let cutoff = Date().addingTimeInterval(-300)
        let activeRaw = AppStorageProvider.shared.string(forKey: Self.activeRendererDefaultsKey) ?? ""
        lock.lock()
        let beforeCount = discoveredRenderers.count
        discoveredRenderers = discoveredRenderers.filter {
            $0.value.lastSeen >= cutoff || $0.key == activeRaw || "dlna:\($0.key)" == activeRaw
        }
        let afterCount = discoveredRenderers.count
        let changed = beforeCount != afterCount
        let currentList = Array(discoveredRenderers.values)
        lock.unlock()

        if changed {
            NSLog("[DLNADiscovery] 🧹 Cleaned up stale DLNA devices (Remaining: %d)", afterCount)
            onDevicesChanged?(currentList)
            scheduleDebouncedBroadcastAudioDevices()
        }
    }

    // MARK: - Live SDM-Link USB DAC Capability Sync (/api/v1/status Hot-Plug Refresh)

    /// Merges an incoming `SDMLinkEndpointInfo` (from SSDP `X-SDM-LINK`, UPnP `<X_SDMLINK>`, or Bonjour `_sdmlink._tcp`)
    /// with live `/api/v1/status` USB DAC telemetry and protects against stale boot-time `dsd=0;pcm=192000` announcements
    /// emitted when `sdm-ctl` started before a USB DAC was hot-plugged. Caller MUST hold `self.lock`.
    internal func resolveMergedSDMLinkEndpointLocked(
        incoming: SDMLinkEndpointInfo,
        existing: SDMLinkEndpointInfo?
    ) -> SDMLinkEndpointInfo {
        if let live = probedSDMLinkCapsByHost[incoming.host] {
            if live.hasConnectedDAC {
                return incoming.updatingHardwareCapabilities(
                    maxPCMRateHz: live.maxPCMRateHz,
                    maxDSDRate: live.maxDSDRate,
                    nativeDSDFormats: live.dsdFormats
                )
            }
            return incoming.updatingHardwareCapabilities(
                maxPCMRateHz: 192_000,
                maxDSDRate: 0
            )
        }
        if incoming.isBootNoDACFallbackSignature,
           let ex = existing,
           ex.host == incoming.host,
           (ex.maxPCMRateHz > incoming.maxPCMRateHz || ex.maxDSDRate > incoming.maxDSDRate) {
            return incoming.updatingHardwareCapabilities(
                maxPCMRateHz: ex.maxPCMRateHz,
                maxDSDRate: ex.maxDSDRate
            )
        }
        return incoming
    }

    public func refreshSDMLinkLiveCapabilitiesIfNeeded(for renderer: DiscoveredDLNARenderer, force: Bool = false) {
        guard let sdm = renderer.sdmLink else { return }
        probeSDMLinkLiveStatusIfNeeded(host: sdm.host, force: force)
    }

    internal func probeSDMLinkLiveStatusIfNeeded(host: String, force: Bool) {
        guard !PlaybackRouter.shared.isTestingEnvironment else { return }
        guard let cleanHost = Self.normalizeLiteralIP(host), Self.isAllowedLANHostIP(cleanHost) else { return }

        let now = Date()
        let minInterval: TimeInterval = force ? 0.5 : 8.0
        let statusURL: URL? = lock.withLock {
            if let last = lastSDMLinkStatusProbeAtByHost[cleanHost],
               now.timeIntervalSince(last) < minInterval {
                return nil
            }
            lastSDMLinkStatusProbeAtByHost[cleanHost] = now
            if let base = sdmLinkStatusBaseURLByHost[cleanHost] {
                var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)
                comps?.path = "/api/v1/status"
                comps?.query = nil
                return comps?.url
            }
            let bracketed = cleanHost.contains(":") ? "[\(cleanHost)]" : cleanHost
            return URL(string: "http://\(bracketed):8080/api/v1/status")
        }

        guard let url = statusURL, Self.isAllowedLANRendererURL(url) else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.8
        BoundedNoRedirectHTTPClient.shared.fetch(request: req, maxBytes: 128 * 1024) { [weak self] data, response, error in
            guard let self = self,
                  error == nil,
                  let code = response?.statusCode,
                  (200...299).contains(code),
                  let data = data else {
                return
            }
            _ = self.applyProbedSDMLinkStatusJSON(data, host: cleanHost)
        }
    }

    /// Parses `sdm-ctl` `GET /api/v1/status` JSON and updates all discovered `SDM-Link` renderers on `host`
    /// with the live USB DAC's actual `max_sample_rate` and `supports_dsd` / `dsd_formats` after USB hot-plug.
    @discardableResult
    public func applyProbedSDMLinkStatusJSON(_ data: Data, host: String) -> Bool {
        guard let cleanHost = Self.normalizeLiteralIP(host),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              root.keys.contains("sdmlink_status") || root.keys.contains("usb_health") || root.keys.contains("dac") else {
            return false
        }

        let probed: ProbedSDMLinkHardwareCaps
        if let dacDict = root["dac"] as? [String: Any] {
            let maxRate = max(44_100, min(1_536_000, (dacDict["max_sample_rate"] as? Int) ?? 192_000))
            let supportsDSD = (dacDict["supports_dsd"] as? Bool) ?? false
            let dsdFormats = (dacDict["dsd_formats"] as? [String]) ?? []
            let maxDSD: Int = {
                guard supportsDSD || !dsdFormats.isEmpty else { return 0 }
                if maxRate >= 705_600 { return 512 }
                if maxRate >= 352_800 { return 256 }
                if maxRate >= 176_400 { return 128 }
                return 64
            }()
            probed = ProbedSDMLinkHardwareCaps(
                hasConnectedDAC: true,
                maxPCMRateHz: maxRate,
                maxDSDRate: maxDSD,
                dsdFormats: dsdFormats,
                probedAt: Date()
            )
        } else {
            probed = ProbedSDMLinkHardwareCaps(
                hasConnectedDAC: false,
                maxPCMRateHz: 192_000,
                maxDSDRate: 0,
                dsdFormats: [],
                probedAt: Date()
            )
        }

        var didChangeAny = false
        var isActiveChanged = false
        var updatedList: [DiscoveredDLNARenderer] = []

        lock.lock()
        probedSDMLinkCapsByHost[cleanHost] = probed
        let activeRaw = AppStorageProvider.shared.string(forKey: Self.activeRendererDefaultsKey) ?? ""
        for (id, existing) in discoveredRenderers {
            guard !existing.isBluOS, let oldSDM = existing.sdmLink, oldSDM.host == cleanHost else { continue }
            let newSDM = resolveMergedSDMLinkEndpointLocked(incoming: oldSDM, existing: oldSDM)
            guard newSDM != oldSDM else { continue }
            let updated = DiscoveredDLNARenderer(
                id: existing.id,
                friendlyName: existing.friendlyName,
                manufacturer: existing.manufacturer,
                modelName: existing.modelName,
                locationURL: existing.locationURL,
                avTransportControlURL: existing.avTransportControlURL,
                renderingControlURL: existing.renderingControlURL,
                connectionManagerControlURL: existing.connectionManagerControlURL,
                isBluOS: existing.isBluOS,
                bluOSBaseURL: existing.bluOSBaseURL,
                supportsNativeDSD: existing.upnpSupportsNativeDSD,
                preferredDSDContainer: existing.preferredDSDContainer,
                preferredDSDMimeType: existing.preferredDSDMimeType,
                supportsHiResNOS: existing.upnpSupportsHiResNOS,
                sinkProtocolInfo: existing.sinkProtocolInfo,
                sdmLink: newSDM,
                lastSeen: Date()
            )
            discoveredRenderers[id] = updated
            didChangeAny = true
            if activeRaw == id || activeRaw == "dlna:\(id)" {
                isActiveChanged = true
            }
            NSLog(
                "[DLNADiscovery] 🔄 Synced live SDM-Link DAC capabilities for '%@' (%@): DSD%d, PCM %d Hz (dacAttached=%d)",
                updated.friendlyName,
                cleanHost,
                updated.effectiveMaxDSDRate,
                updated.effectiveMaxPCMRateHz,
                probed.hasConnectedDAC ? 1 : 0
            )
        }
        if didChangeAny {
            updatedList = Array(discoveredRenderers.values)
        }
        lock.unlock()

        if didChangeAny {
            onDevicesChanged?(updatedList)
            scheduleDebouncedBroadcastAudioDevices()
            if isActiveChanged {
                WebSocketServer.shared.broadcastEvent(name: "dsp_settings", data: WebSocketServer.buildDSPSettingsDictionary())
                WebSocketServer.shared.broadcastStatus(includeQueue: false)
                if !PlaybackRouter.shared.isTestingEnvironment {
                    Task {
                        await MainActor.run {
                            MenuManager.shared.updateMenuState()
                            SettingsWindow.refreshIfVisible()
                        }
                    }
                }
            } else if !PlaybackRouter.shared.isTestingEnvironment {
                Task { @MainActor in
                    MenuManager.shared.updateMenuState()
                    SettingsWindow.refreshIfVisible()
                }
            }
        }
        return didChangeAny
    }
}
