//
//  ExternalAmpProfile.swift
//  AMRMac
//
//  Supported ASCII / Text-over-TCP & eISCP Amplifier Protocols:
//  Rotel, Denon/Marantz, Hegel, NAD, Lyngdorf, Yamaha (YNCA),
//  Onkyo/Integra/Pioneer (eISCP), Anthem, McIntosh, and Cambridge Audio.
//

import Foundation

/// Supported network TCP amplifier / preamplifier control protocols.
public enum ExternalAmpProfile: String, CaseIterable, Codable, Sendable {
    case rotel = "rotel"
    case denonMarantz = "denon_marantz"
    case hegel = "hegel"
    case nad = "nad"
    case lyngdorf = "lyngdorf"
    case yamaha = "yamaha"
    case onkyoPioneer = "onkyo_pioneer"
    case anthem = "anthem"
    case mcintosh = "mcintosh"
    case cambridge = "cambridge"

    public var displayName: String {
        switch self {
        case .rotel:
            return "Rotel"
        case .denonMarantz:
            return "Denon / Marantz"
        case .hegel:
            return "Hegel"
        case .nad:
            return "NAD"
        case .lyngdorf:
            return "Lyngdorf"
        case .yamaha:
            return "Yamaha"
        case .onkyoPioneer:
            return "Onkyo / Pioneer"
        case .anthem:
            return "Anthem"
        case .mcintosh:
            return "McIntosh"
        case .cambridge:
            return "Cambridge Audio"
        }
    }

    public var menuTitle: String {
        switch self {
        case .rotel:
            return "Rotel (ASCII TCP :9590)"
        case .denonMarantz:
            return "Denon / Marantz (ASCII TCP :23)"
        case .hegel:
            return "Hegel (ASCII TCP :50001)"
        case .nad:
            return "NAD (ASCII TCP :30000)"
        case .lyngdorf:
            return "Lyngdorf (ASCII TCP :84)"
        case .yamaha:
            return "Yamaha YNCA (ASCII TCP :50000)"
        case .onkyoPioneer:
            return "Onkyo / Integra / Pioneer (eISCP :60128)"
        case .anthem:
            return "Anthem STR / AVM / MRX (ASCII TCP :14999)"
        case .mcintosh:
            return "McIntosh MA / C-Series (ASCII TCP :5002)"
        case .cambridge:
            return "Cambridge Audio (ASCII TCP :23)"
        }
    }

    public var defaultPort: UInt16 {
        switch self {
        case .rotel:
            return 9590
        case .denonMarantz:
            return 23
        case .hegel:
            return 50001
        case .nad:
            return 30000
        case .lyngdorf:
            return 84
        case .yamaha:
            return 50000
        case .onkyoPioneer:
            return 60128
        case .anthem:
            return 14999
        case .mcintosh:
            return 5002
        case .cambridge:
            return 23
        }
    }

    public var nativeMaxVolume: Int {
        switch self {
        case .rotel, .cambridge:
            return 96
        case .denonMarantz:
            return 98
        case .mcintosh:
            return 99
        case .hegel, .nad, .lyngdorf, .yamaha, .onkyoPioneer, .anthem:
            return 100
        }
    }

    /// Frame delimiters used to split incoming TCP stream chunks into discrete response tokens.
    public var tokenDelimiters: Set<Character> {
        switch self {
        case .rotel:
            return ["$", "!", ";", "\r", "\n"]
        case .anthem:
            return [";", "\r", "\n"]
        case .mcintosh:
            return [")", "\r", "\n"]
        case .onkyoPioneer:
            return ["\r", "\n", "\u{1A}"]
        default:
            return ["\r", "\n", "$"]
        }
    }

    /// Builds the ASCII command to power the amplifier ON (wake) or place it into Standby.
    public func buildPowerCommand(on: Bool) -> String {
        switch self {
        case .rotel:
            return on ? "power_on!" : "power_off!"
        case .denonMarantz:
            return on ? "PWON\r" : "PWSTANDBY\r"
        case .hegel:
            return on ? "-p.1\r" : "-p.0\r"
        case .nad:
            return on ? "Main.Power=On\r\n" : "Main.Power=Off\r\n"
        case .lyngdorf:
            return on ? "!ON\r" : "!OFF\r"
        case .yamaha:
            return on ? "@MAIN:PWR=On\r\n" : "@MAIN:PWR=Standby\r\n"
        case .onkyoPioneer:
            return on ? "!1PWR01\r" : "!1PWR00\r"
        case .anthem:
            return on ? "Z1POW1;" : "Z1POW0;"
        case .mcintosh:
            return on ? "(PWR 1)\r" : "(PWR 0)\r"
        case .cambridge:
            return on ? "#01,01,1\r" : "#01,01,0\r"
        }
    }

    /// Builds the ASCII command to set the hardware volume to `volume`.
    public func buildSetVolumeCommand(_ volume: Int) -> String {
        let clamped = max(0, min(nativeMaxVolume, volume))
        switch self {
        case .rotel:
            return String(format: "vol_%02d!", clamped)
        case .denonMarantz:
            return String(format: "MV%02d\r", clamped)
        case .hegel:
            return "-v.\(clamped)\r"
        case .nad:
            return "Main.Volume=\(clamped)\r\n"
        case .lyngdorf:
            let dbTenths = (clamped - 100) * 8 // 0..100 -> -800..0 (-80.0dB .. 0.0dB)
            return "!VOL(\(dbTenths))\r"
        case .yamaha:
            // Maps 0..100 bijectively to -80.0..0.0 dB in 0.5 dB YNCA steps
            let halfDbSteps = Int((Double(clamped - 100) * 1.6).rounded())
            let db = Double(halfDbSteps) * 0.5
            return String(format: "@MAIN:VOL=%.1f\r\n", db)
        case .onkyoPioneer:
            return String(format: "!1MVL%02X\r", clamped)
        case .anthem:
            // Maps 0..100 bijectively to -90.0..0.0 dB in 0.5 dB Anthem steps
            let halfDbSteps = Int((Double(clamped - 100) * 1.8).rounded())
            let db = Double(halfDbSteps) * 0.5
            return String(format: "Z1VOL%.1f;", db)
        case .mcintosh:
            return "(VOL \(clamped))\r"
        case .cambridge:
            return String(format: "#01,04,%02d\r", clamped)
        }
    }

    /// Builds the ASCII command to step volume up or down.
    public func buildStepVolumeCommand(up: Bool) -> String {
        switch self {
        case .rotel:
            return up ? "vol_up!" : "vol_dwn!"
        case .denonMarantz:
            return up ? "MVUP\r" : "MVDOWN\r"
        case .hegel:
            return up ? "-v.u\r" : "-v.d\r"
        case .nad:
            return up ? "Main.Volume+\r\n" : "Main.Volume-\r\n"
        case .lyngdorf:
            return up ? "!VOLUP\r" : "!VOLDN\r"
        case .yamaha:
            return up ? "@MAIN:VOL=Up\r\n" : "@MAIN:VOL=Down\r\n"
        case .onkyoPioneer:
            return up ? "!1MVLUP\r" : "!1MVLDOWN\r"
        case .anthem:
            return up ? "Z1VUP;" : "Z1VDN;"
        case .mcintosh:
            return up ? "(VOL U)\r" : "(VOL D)\r"
        case .cambridge:
            return up ? "#01,05,0\r" : "#01,05,1\r"
        }
    }

    /// Builds the ASCII command to set or toggle mute state.
    public func buildMuteCommand(muted: Bool? = nil) -> String {
        switch self {
        case .rotel:
            if let muted {
                return muted ? "mute_on!" : "mute_off!"
            }
            return "mute!"
        case .denonMarantz:
            let target = muted ?? true
            return target ? "MUON\r" : "MUOFF\r"
        case .hegel:
            if let muted {
                return muted ? "-m.1\r" : "-m.0\r"
            }
            return "-m.t\r"
        case .nad:
            let target = muted ?? true
            return target ? "Main.Mute=On\r\n" : "Main.Mute=Off\r\n"
        case .lyngdorf:
            let target = muted ?? true
            return target ? "!MUTEON\r" : "!MUTEOFF\r"
        case .yamaha:
            let target = muted ?? true
            return target ? "@MAIN:MUTE=On\r\n" : "@MAIN:MUTE=Off\r\n"
        case .onkyoPioneer:
            let target = muted ?? true
            return target ? "!1AMT01\r" : "!1AMT00\r"
        case .anthem:
            let target = muted ?? true
            return target ? "Z1MUT1;" : "Z1MUT0;"
        case .mcintosh:
            let target = muted ?? true
            return target ? "(MUT 1)\r" : "(MUT 0)\r"
        case .cambridge:
            let target = muted ?? true
            return target ? "#01,03,1\r" : "#01,03,0\r"
        }
    }

    /// Builds the periodic status query command to poll current volume, mute, and (optionally) power state.
    public func buildQueryStatusCommand(includePower: Bool = false) -> String {
        switch self {
        case .rotel:
            return includePower ? "power?volume?mute?" : "volume?mute?"
        case .denonMarantz:
            return includePower ? "PW?\rMV?\rMU?\r" : "MV?\rMU?\r"
        case .hegel:
            return includePower ? "-p.?\r-v.?\r-m.?\r" : "-v.?\r-m.?\r"
        case .nad:
            return includePower ? "Main.Power?\r\nMain.Volume?\r\nMain.Mute?\r\n" : "Main.Volume?\r\nMain.Mute?\r\n"
        case .lyngdorf:
            return includePower ? "!PWR?\r!VOL?\r!MUTE?\r" : "!VOL?\r!MUTE?\r"
        case .yamaha:
            return includePower ? "@MAIN:PWR=?\r\n@MAIN:VOL=?\r\n@MAIN:MUTE=?\r\n" : "@MAIN:VOL=?\r\n@MAIN:MUTE=?\r\n"
        case .onkyoPioneer:
            return includePower ? "!1PWRQSTN\r!1MVLQSTN\r!1AMTQSTN\r" : "!1MVLQSTN\r!1AMTQSTN\r"
        case .anthem:
            return includePower ? "Z1POW?;Z1VOL?;Z1MUT?;" : "Z1VOL?;Z1MUT?;"
        case .mcintosh:
            return includePower ? "(PWR ?)\r(VOL ?)\r(MUT ?)\r" : "(VOL ?)\r(MUT ?)\r"
        case .cambridge:
            return includePower ? "#01,01\r#01,04\r#01,03\r" : "#01,04\r#01,03\r"
        }
    }

    /// Optional legacy status query syntax used as a fallback poll when an older firmware revision
    /// (e.g. legacy Rotel RS232 v1 vs modern Rotel ASCII v2 `:9590`) ignores primary `?` queries.
    internal var legacyFallbackQueryStatusCommand: String? {
        switch self {
        case .rotel:
            return "get_current_power!get_current_volume!get_mute_status!"
        default:
            return nil
        }
    }

    /// Encodes a command string into wire bytes (applying 16-byte binary eISCP framing for Onkyo/Integra/Pioneer).
    public func encodeWireData(_ command: String) -> Data? {
        if self == .onkyoPioneer {
            let parts = command
                .split(whereSeparator: { $0 == "\r" || $0 == "\n" })
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !parts.isEmpty else { return nil }
            var out = Data()
            for part in parts {
                let payload = Array((part + "\r").utf8)
                let len = UInt32(payload.count)
                // Standard 16-byte eISCP header: "ISCP" + headerSize(16) + dataSize + version(1) + reserved(0,0,0)
                let header: [UInt8] = [
                    0x49, 0x53, 0x43, 0x50,
                    0x00, 0x00, 0x00, 0x10,
                    UInt8((len >> 24) & 0xFF),
                    UInt8((len >> 16) & 0xFF),
                    UInt8((len >> 8) & 0xFF),
                    UInt8(len & 0xFF),
                    0x01, 0x00, 0x00, 0x00
                ]
                out.append(contentsOf: header)
                out.append(contentsOf: payload)
            }
            return out
        }
        return command.data(using: .utf8)
    }

    /// Decodes a raw incoming TCP byte chunk into clean ASCII text, stripping binary eISCP 16-byte headers if present.
    public func decodeWireChunk(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        if self == .onkyoPioneer {
            let bytes = [UInt8](data)
            var cleaned = [UInt8]()
            cleaned.reserveCapacity(bytes.count)
            var idx = 0
            while idx < bytes.count {
                if idx + 16 <= bytes.count,
                   bytes[idx] == 0x49, bytes[idx + 1] == 0x53, bytes[idx + 2] == 0x43, bytes[idx + 3] == 0x50,
                   bytes[idx + 4] == 0x00, bytes[idx + 5] == 0x00, bytes[idx + 6] == 0x00, bytes[idx + 7] == 0x10 {
                    idx += 16
                    continue
                }
                let b = bytes[idx]
                if b == 0x1A || b == 0x0D || b == 0x0A {
                    cleaned.append(0x0A)
                } else if b >= 0x20 && b < 0x7F {
                    cleaned.append(b)
                }
                idx += 1
            }
            return String(bytes: cleaned, encoding: .ascii)
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    /// Strictly parses an unsigned ASCII integer (`0...999`) without stripping or concatenating
    /// embedded non-digit characters (preventing corrupted/concatenated frames like `volume=08freq=48k`
    /// or dB tokens like `volume=-65.5dB` from ever collapsing into `848` / `655` -> max volume!).
    private static func parseStrictUnsignedInt(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 3, trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        return Int(trimmed)
    }

    /// Backward-compatible tuple parser returning `(volume, muted)`.
    public func parseToken(_ rawToken: String) -> (volume: Int?, muted: Bool?) {
        let full = parseStatusToken(rawToken)
        return (full.volume, full.muted)
    }

    /// Parses a single ASCII response token into `(volume, muted, poweredOn)`.
    public func parseStatusToken(_ rawToken: String) -> (volume: Int?, muted: Bool?, poweredOn: Bool?) {
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return (nil, nil, nil) }
        let lower = token.lowercased()

        switch self {
        case .rotel:
            // Examples: "power=on", "power=standby", "volume=45", "vol=45", "mute=on", "mute=off"
            if lower.hasPrefix("power=") {
                let valStr = String(lower.dropFirst("power=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if valStr == "on" || valStr == "1" {
                    return (nil, nil, true)
                } else if valStr == "standby" || valStr == "off" || valStr == "0" {
                    return (nil, nil, false)
                }
            }
            if lower.hasPrefix("volume=") || lower.hasPrefix("vol=") {
                let parts = lower.split(separator: "=", maxSplits: 1).map(String.init)
                if parts.count == 2 {
                    let valStr = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                    if valStr == "min" {
                        return (0, nil, nil)
                    } else if valStr == "max" {
                        return (nativeMaxVolume, nil, nil)
                    }
                    if let v = Self.parseStrictUnsignedInt(valStr), v >= 0, v <= nativeMaxVolume {
                        return (v, nil, nil)
                    }
                }
            }
            if lower.hasPrefix("mute=") {
                let parts = lower.split(separator: "=", maxSplits: 1).map(String.init)
                if parts.count == 2 {
                    let valStr = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                    if valStr == "on" || valStr == "1" {
                        return (nil, true, nil)
                    } else if valStr == "off" || valStr == "0" {
                        return (nil, false, nil)
                    }
                }
            }
            return (nil, nil, nil)

        case .denonMarantz:
            // Examples: "PWON", "PWSTANDBY", "ZMON", "ZMOFF", "MV45", "MV455", "MUON", "MUOFF"
            let upper = token.uppercased()
            if upper == "PWON" || upper == "ZMON" {
                return (nil, nil, true)
            }
            if upper == "PWSTANDBY" || upper == "PWOFF" || upper == "ZMOFF" {
                return (nil, nil, false)
            }
            if upper == "MUON" {
                return (nil, true, nil)
            }
            if upper == "MUOFF" {
                return (nil, false, nil)
            }
            if upper.hasPrefix("MV"), !upper.hasPrefix("MVMAX") {
                let digits = String(upper.dropFirst(2)).prefix(while: { $0.isNumber })
                if let rawVal = Int(digits) {
                    let normalized = digits.count >= 3 ? (rawVal / 10) : rawVal
                    return (max(0, min(nativeMaxVolume, normalized)), nil, nil)
                }
            }
            return (nil, nil, nil)

        case .hegel:
            // Examples: "-p.1", "-p.0", "-v.45", "-m.1", "-m.0"
            if lower.hasPrefix("-p.") {
                let flag = String(lower.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                if flag == "1" || flag == "on" {
                    return (nil, nil, true)
                } else if flag == "0" || flag == "off" || flag == "standby" {
                    return (nil, nil, false)
                }
            }
            if lower.hasPrefix("-v.") {
                let rawVal = String(lower.dropFirst(3))
                if let v = Self.parseStrictUnsignedInt(rawVal), v >= 0, v <= nativeMaxVolume {
                    return (v, nil, nil)
                }
            }
            if lower.hasPrefix("-m.") {
                let flag = String(lower.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                if flag == "1" || flag == "on" {
                    return (nil, true, nil)
                } else if flag == "0" || flag == "off" {
                    return (nil, false, nil)
                }
            }
            return (nil, nil, nil)

        case .nad:
            // Examples: "Main.Power=On", "Main.Power=Off", "Main.Volume=45", "Main.Mute=On", "Main.Mute=Off"
            if lower.hasPrefix("main.power=") {
                let valStr = String(lower.dropFirst("main.power=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if valStr == "on" || valStr == "1" {
                    return (nil, nil, true)
                } else if valStr == "off" || valStr == "standby" || valStr == "0" {
                    return (nil, nil, false)
                }
            }
            if lower.hasPrefix("main.volume=") {
                let valStr = String(lower.dropFirst("main.volume=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let v = Int(valStr) {
                    return (max(0, min(nativeMaxVolume, v)), nil, nil)
                }
            }
            if lower.hasPrefix("main.mute=") {
                let valStr = String(lower.dropFirst("main.mute=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if valStr == "on" || valStr == "1" {
                    return (nil, true, nil)
                } else if valStr == "off" || valStr == "0" {
                    return (nil, false, nil)
                }
            }
            return (nil, nil, nil)

        case .lyngdorf:
            // Examples: "!PWR(ON)", "!PWR(OFF)", "!ON", "!OFF", "!VOL(-350)", "!MUTEON", "!MUTEOFF"
            let upper = token.uppercased()
            if upper == "!PWR(ON)" || upper == "!PWRON" || upper == "!ON" || upper == "!POWER(ON)" || upper == "!POWERON(1)" {
                return (nil, nil, true)
            }
            if upper == "!PWR(OFF)" || upper == "!PWR(STANDBY)" || upper == "!PWROFF" || upper == "!OFF" || upper == "!POWER(OFF)" || upper == "!POWERON(0)" {
                return (nil, nil, false)
            }
            if upper == "!MUTEON" || upper == "!MUTE(ON)" {
                return (nil, true, nil)
            }
            if upper == "!MUTEOFF" || upper == "!MUTE(OFF)" {
                return (nil, false, nil)
            }
            if upper.hasPrefix("!VOL("), upper.hasSuffix(")") {
                let inner = String(upper.dropFirst(5).dropLast(1))
                if let dbTenths = Int(inner) {
                    let mapped = 100 + (dbTenths / 8)
                    return (max(0, min(nativeMaxVolume, mapped)), nil, nil)
                }
            }
            return (nil, nil, nil)

        case .yamaha:
            // Examples: "@MAIN:PWR=On", "@MAIN:PWR=Standby", "@MAIN:VOL=-35.0", "@MAIN:MUTE=On", "@MAIN:MUTE=Off"
            if lower.hasPrefix("@main:pwr=") {
                let valStr = String(lower.dropFirst("@main:pwr=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if valStr == "on" {
                    return (nil, nil, true)
                } else if valStr == "standby" || valStr == "off" {
                    return (nil, nil, false)
                }
            }
            if lower.hasPrefix("@main:mute=") {
                let valStr = String(lower.dropFirst("@main:mute=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if valStr == "on" {
                    return (nil, true, nil)
                } else if valStr == "off" {
                    return (nil, false, nil)
                }
            }
            if lower.hasPrefix("@main:vol=") {
                let valStr = String(lower.dropFirst("@main:vol=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let db = Double(valStr), db.isFinite {
                    let mapped = Int((100.0 + (db / 0.8)).rounded())
                    return (max(0, min(nativeMaxVolume, mapped)), nil, nil)
                }
            }
            return (nil, nil, nil)

        case .onkyoPioneer:
            // Examples: "!1PWR01", "!1PWR00", "!1MVL2D", "!1AMT01", "!1AMT00" (with or without ISCP prefix)
            let upper = token.uppercased()
            let bangRange = upper.range(of: "!1")
            let body = bangRange.map { String(upper[$0.lowerBound...]) } ?? upper
            if body.hasPrefix("!1PWR") {
                let code = String(body.dropFirst(5).prefix(2))
                if code == "01" {
                    return (nil, nil, true)
                } else if code == "00" || code == "ALL" {
                    return (nil, nil, false)
                }
            }
            if body.hasPrefix("!1AMT") {
                let code = String(body.dropFirst(5).prefix(2))
                if code == "01" {
                    return (nil, true, nil)
                } else if code == "00" {
                    return (nil, false, nil)
                }
            }
            if body.hasPrefix("!1MVL") {
                let hexStr = String(body.dropFirst(5).prefix(2))
                if hexStr != "NA", let v = Int(hexStr, radix: 16) {
                    return (max(0, min(nativeMaxVolume, v)), nil, nil)
                }
            }
            return (nil, nil, nil)

        case .anthem:
            // Examples: "Z1POW1", "Z1POW0", "Z1VOL-36.0", "Z1MUT1", "Z1MUT0"
            let upper = token.uppercased()
            if upper == "Z1POW1" {
                return (nil, nil, true)
            }
            if upper == "Z1POW0" {
                return (nil, nil, false)
            }
            if upper == "Z1MUT1" {
                return (nil, true, nil)
            }
            if upper == "Z1MUT0" {
                return (nil, false, nil)
            }
            if upper.hasPrefix("Z1VOL") {
                let numStr = String(upper.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let db = Double(numStr), db.isFinite {
                    let mapped = Int((100.0 + (db / 0.9)).rounded())
                    return (max(0, min(nativeMaxVolume, mapped)), nil, nil)
                }
            }
            return (nil, nil, nil)

        case .mcintosh:
            // Examples: "(PWR 1", "PWR 1", "(PWR 0", "(VOL 45", "(MUT 1", "(MUT 0"
            let cleaned = token
                .trimmingCharacters(in: CharacterSet(charactersIn: "() \t\r\n"))
                .uppercased()
            if cleaned == "PWR 1" || cleaned == "PWR ON" {
                return (nil, nil, true)
            }
            if cleaned == "PWR 0" || cleaned == "PWR OFF" {
                return (nil, nil, false)
            }
            if cleaned == "MUT 1" || cleaned == "MUT ON" {
                return (nil, true, nil)
            }
            if cleaned == "MUT 0" || cleaned == "MUT OFF" {
                return (nil, false, nil)
            }
            if cleaned.hasPrefix("VOL ") {
                let rawVal = String(cleaned.dropFirst(4))
                if let v = Self.parseStrictUnsignedInt(rawVal), v >= 0, v <= nativeMaxVolume {
                    return (v, nil, nil)
                }
            }
            return (nil, nil, nil)

        case .cambridge:
            // Examples: "#02,01,1", "#02,01,0", "#02,03,1", "#02,03,0", "#02,04,45"
            let cleaned = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleaned.hasPrefix("#") else { return (nil, nil, nil) }
            let cols = cleaned.dropFirst().split(separator: ",").map {
                String($0).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard cols.count >= 3, (cols[0] == "01" || cols[0] == "02") else {
                return (nil, nil, nil)
            }
            let cmdNum = cols[1]
            let valStr = cols[2].lowercased()
            if cmdNum == "01" {
                if valStr == "1" || valStr == "on" {
                    return (nil, nil, true)
                } else if valStr == "0" || valStr == "off" {
                    return (nil, nil, false)
                }
            } else if cmdNum == "03" {
                if valStr == "1" || valStr == "on" {
                    return (nil, true, nil)
                } else if valStr == "0" || valStr == "off" {
                    return (nil, false, nil)
                }
            } else if cmdNum == "04" {
                if let v = Self.parseStrictUnsignedInt(valStr), v >= 0, v <= nativeMaxVolume {
                    return (v, nil, nil)
                }
            }
            return (nil, nil, nil)
        }
    }
}
