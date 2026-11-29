#!/usr/bin/env swift
//
//  configure_dmg_dsstore.swift
//  AppleMusicRemoteMac
//
//  Deterministic, headless-CI-safe `.DS_Store` (Bud1 B-tree) generator for macOS DMG installers.
//  Writes exact Finder window geometry, dark OLED background color, Retina `.background/background.tiff`
//  Carbon Alias v2 (`alis`) + Foundation Bookmark (`pBBk`), and icon `Iloc` coordinates directly
//  onto a mounted HFS+ UDRW volume — requiring ZERO Finder AppleEvents or TCC GUI permissions.
//

import Darwin
import Foundation

struct BigEndianWriter {
    var data = Data()

    mutating func writeUInt8(_ v: UInt8) {
        data.append(v)
    }
    mutating func writeInt16(_ v: Int16) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }
    mutating func writeUInt16(_ v: UInt16) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }
    mutating func writeUInt32(_ v: UInt32) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }
    mutating func writeASCII4(_ s: String) {
        let bytes = Array(s.utf8)
        precondition(bytes.count == 4, "Expected 4-byte code, got \(s)")
        data.append(contentsOf: bytes)
    }
    mutating func writeBytes(_ b: Data) {
        data.append(b)
    }
    mutating func writeZeros(_ count: Int) {
        if count > 0 {
            data.append(Data(repeating: 0, count: count))
        }
    }
    mutating func writeUTF16BE(_ s: String) {
        for cu in s.utf16 {
            writeUInt16(cu)
        }
    }
}

func macEpoch1904Seconds(_ ts: timespec) -> UInt32 {
    let epochOffset: Int64 = 2_082_844_800
    let secs = Int64(ts.tv_sec) + epochOffset
    return UInt32(clamping: max(0, secs))
}

func buildCarbonAliasV2(volumeMountPath: String, volumeName: String, relDir: String, fileName: String) throws -> Data {
    let dirPath = (volumeMountPath as NSString).appendingPathComponent(relDir)
    let filePath = (dirPath as NSString).appendingPathComponent(fileName)

    var volStat = stat()
    var dirStat = stat()
    var fileStat = stat()
    guard stat(volumeMountPath, &volStat) == 0,
          stat(dirPath, &dirStat) == 0,
          stat(filePath, &fileStat) == 0 else {
        throw NSError(domain: "AMRDMG", code: 10, userInfo: [NSLocalizedDescriptionKey: "stat failed on mounted DMG paths"])
    }

    let volCr = macEpoch1904Seconds(volStat.st_birthtimespec)
    let fileCr = macEpoch1904Seconds(fileStat.st_birthtimespec)
    let parentCNID = UInt32(truncatingIfNeeded: dirStat.st_ino)
    let fileCNID = UInt32(truncatingIfNeeded: fileStat.st_ino)

    var body = BigEndianWriter()
    // Fixed 150-byte Carbon Alias v2 header (bytes 0..149)
    body.writeUInt32(0)                 // [0..4] userType = 0
    body.writeUInt16(0)                 // [4..6] aliasSize placeholder (patched at end)
    body.writeUInt16(2)                 // [6..8] version = 2
    body.writeUInt16(0)                 // [8..10] aliasKind = 0 (file)

    let volBytes = Array(volumeName.utf8.prefix(27))
    body.writeUInt8(UInt8(volBytes.count))
    body.writeBytes(Data(volBytes))
    body.writeZeros(27 - volBytes.count) // [10..38] Pascal Str27 volume name

    body.writeUInt32(volCr)             // [38..42] volume creation date (1904 epoch)
    body.writeASCII4("H+\0\0")          // wait: 2 bytes fsSignature + 2 bytes driveType -> handle explicitly!
    // Replace last 4 bytes cleanly:
    body.data.removeLast(4)
    body.data.append(contentsOf: Array("H+".utf8)) // [42..44] HFS+ signature
    body.writeUInt16(5)                 // [44..46] driveType = 5 (ejectable disk image)
    body.writeUInt32(parentCNID)        // [46..50] parent directory CNID

    let fnBytes = Array(fileName.utf8.prefix(63))
    body.writeUInt8(UInt8(fnBytes.count))
    body.writeBytes(Data(fnBytes))
    body.writeZeros(63 - fnBytes.count)  // [50..114] Pascal Str63 file name

    body.writeUInt32(fileCNID)          // [114..118] file CNID
    body.writeUInt32(fileCr)            // [118..122] file creation date
    body.writeUInt32(0)                 // [122..126] fileType
    body.writeUInt32(0)                 // [126..130] fileCreator
    body.writeInt16(1)                  // [130..132] nlvlFrom
    body.writeInt16(1)                  // [132..134] nlvlTo
    body.writeUInt32(0x0000_0D02)       // [134..138] volAttributes
    body.writeUInt16(0)                 // [138..140] volFSID
    body.writeZeros(10)                 // [140..150] reserved
    precondition(body.data.count == 150, "Alias header must be 150 bytes")

    func appendTag(_ tag: Int16, _ payload: Data) {
        body.writeInt16(tag)
        body.writeUInt16(UInt16(payload.count))
        body.writeBytes(payload)
        if payload.count % 2 != 0 {
            body.writeUInt8(0)
        }
    }

    // Tag 0: parent directory name
    appendTag(0, Data(relDir.utf8))
    // Tag 1: parent CNID
    var pCnidW = BigEndianWriter()
    pCnidW.writeUInt32(parentCNID)
    appendTag(1, pCnidW.data)
    // Tag 14: Unicode filename (UInt16 length + UTF-16BE)
    var uFn = BigEndianWriter()
    uFn.writeUInt16(UInt16(fileName.utf16.count))
    uFn.writeUTF16BE(fileName)
    appendTag(14, uFn.data)
    // Tag 15: Unicode volume name (UInt16 length + UTF-16BE)
    var uVol = BigEndianWriter()
    uVol.writeUInt16(UInt16(volumeName.utf16.count))
    uVol.writeUTF16BE(volumeName)
    appendTag(15, uVol.data)
    // Tag 18: POSIX path relative to volume root
    appendTag(18, Data("/\(relDir)/\(fileName)".utf8))
    // Tag 19: Volume mount point path
    appendTag(19, Data(volumeMountPath.utf8))
    // End tag -1
    body.writeInt16(-1)
    body.writeUInt16(0)

    let totalLen = UInt16(body.data.count).bigEndian
    withUnsafeBytes(of: totalLen) { ptr in
        body.data.replaceSubrange(4..<6, with: ptr)
    }
    return body.data
}

struct DSStoreRecord {
    let filename: String
    let code: String
    let type: String
    let rawValue: Data

    static func blob(filename: String, code: String, data: Data) -> DSStoreRecord {
        var w = BigEndianWriter()
        w.writeUInt32(UInt32(data.count))
        w.writeBytes(data)
        return DSStoreRecord(filename: filename, code: code, type: "blob", rawValue: w.data)
    }

    static func bplist(filename: String, code: String, object: Any) throws -> DSStoreRecord {
        let plistData = try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
        return blob(filename: filename, code: code, data: plistData)
    }

    static func long(filename: String, code: String, value: UInt32) -> DSStoreRecord {
        var w = BigEndianWriter()
        w.writeUInt32(value)
        return DSStoreRecord(filename: filename, code: code, type: "long", rawValue: w.data)
    }

    static func iloc(filename: String, x: UInt32, y: UInt32) -> DSStoreRecord {
        var w = BigEndianWriter()
        w.writeUInt32(x)
        w.writeUInt32(y)
        w.writeUInt32(0xFFFF_FFFF)
        w.writeUInt32(0xFFFF_0000)
        return blob(filename: filename, code: "Iloc", data: w.data)
    }
}

func writeSingleLeafDSStore(records: [DSStoreRecord], to outputPath: String) throws {
    // Finder sorts B-tree keys case-insensitively by UTF-16 filename, then by 4-char code
    let sorted = records.sorted { a, b in
        let fa = a.filename.lowercased()
        let fb = b.filename.lowercased()
        if fa != fb {
            return fa.lexicographicallyPrecedes(fb)
        }
        return a.code < b.code
    }

    // Build block 2 (leaf node, 8192 bytes at allocator offset 0x2000 -> file offset 0x2004)
    var leaf = BigEndianWriter()
    leaf.writeUInt32(0) // P = 0 (leaf node)
    leaf.writeUInt32(UInt32(sorted.count))
    for rec in sorted {
        leaf.writeUInt32(UInt32(rec.filename.utf16.count))
        leaf.writeUTF16BE(rec.filename)
        leaf.writeASCII4(rec.code)
        leaf.writeASCII4(rec.type)
        leaf.writeBytes(rec.rawValue)
    }
    precondition(leaf.data.count <= 8192, "DS_Store leaf exceeded 8192 bytes (\(leaf.data.count))")
    leaf.writeZeros(8192 - leaf.data.count)

    // Build block 1 (DSDB superblock, 32 bytes at allocator offset 0x0040 -> file offset 0x0044)
    var superblock = BigEndianWriter()
    superblock.writeUInt32(2)                 // root node block ID = 2
    superblock.writeUInt32(0)                 // levels = 0 (root is leaf)
    superblock.writeUInt32(UInt32(sorted.count))
    superblock.writeUInt32(1)                 // nodes = 1
    superblock.writeUInt32(0x0000_2000)       // B-tree page size = 8192
    superblock.writeZeros(32 - superblock.data.count)

    // Build block 0 (Bud1 allocator TOC, 2048 bytes at allocator offset 0x0800 -> file offset 0x0804)
    // Exact buddy partition of [0, 2^31):
    //   Used: [0x0000..0x0020] (header, 2^5), [0x0040..0x0060] (block 1, 2^5),
    //         [0x0800..0x1000] (block 0, 2^11), [0x2000..0x4000] (block 2, 2^13)
    var toc = BigEndianWriter()
    toc.writeUInt32(3) // 3 allocated blocks
    toc.writeUInt32(0)
    toc.writeUInt32(0x0000_080B) // block[0]: offset 0x0800, width 11 (2048)
    toc.writeUInt32(0x0000_0045) // block[1]: offset 0x0040, width 5  (32)
    toc.writeUInt32(0x0000_200D) // block[2]: offset 0x2000, width 13 (8192)
    for _ in 3..<256 {
        toc.writeUInt32(0)
    }
    // Directory entry: "DSDB" -> block 1
    toc.writeUInt32(1)
    toc.writeUInt8(4)
    toc.writeASCII4("DSDB")
    toc.writeUInt32(1)

    // 32 buddy free lists (widths 0..31)
    var freeLists: [Int: [UInt32]] = [
        5:  [0x0020, 0x0060],
        7:  [0x0080],
        8:  [0x0100],
        9:  [0x0200],
        10: [0x0400],
        12: [0x1000]
    ]
    for w in 14...30 {
        freeLists[w] = [UInt32(1) << UInt32(w)]
    }
    for w in 0..<32 {
        let entries = freeLists[w] ?? []
        toc.writeUInt32(UInt32(entries.count))
        for off in entries {
            toc.writeUInt32(off)
        }
    }
    precondition(toc.data.count <= 2048, "TOC exceeded 2048 bytes")
    toc.writeZeros(2048 - toc.data.count)

    // Assemble complete 16,388-byte `.DS_Store` file (4-byte alignment prefix + 0x4000 arena)
    var file = Data(repeating: 0, count: 4 + 0x4000)
    var hdr = BigEndianWriter()
    hdr.writeUInt32(1)
    hdr.writeASCII4("Bud1")
    hdr.writeUInt32(0x0000_0800) // TOC offset
    hdr.writeUInt32(0x0000_0800) // TOC size (2048)
    hdr.writeUInt32(0x0000_0800) // TOC offset copy
    file.replaceSubrange(0..<hdr.data.count, with: hdr.data)
    file.replaceSubrange((4 + 0x0040)..<(4 + 0x0060), with: superblock.data)
    file.replaceSubrange((4 + 0x0800)..<(4 + 0x1000), with: toc.data)
    file.replaceSubrange((4 + 0x2000)..<(4 + 0x4000), with: leaf.data)

    try file.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
}

let args = CommandLine.arguments
guard args.count >= 4 else {
    fputs("Usage: configure_dmg_dsstore.swift <mountPath> <volumeName> <appBundleName>\n", stderr)
    exit(1)
}

let mountPath = args[1]
let volumeName = args[2]
let appBundleName = args[3]
let bgFileURL = URL(fileURLWithPath: mountPath)
    .appendingPathComponent(".background")
    .appendingPathComponent("background.tiff")

let aliasData = try buildCarbonAliasV2(
    volumeMountPath: mountPath,
    volumeName: volumeName,
    relDir: ".background",
    fileName: "background.tiff"
)
let bookmarkData = try bgFileURL.bookmarkData(
    options: [],
    includingResourceValuesForKeys: nil,
    relativeTo: nil
)

// 660 x 428 content area + 28pt macOS window titlebar = 660 x 456 window bounds
let bwspDict: [String: Any] = [
    "ContainerShowSidebar": false,
    "ShowPathbar": false,
    "ShowSidebar": false,
    "ShowStatusBar": false,
    "ShowTabView": false,
    "ShowToolbar": false,
    "WindowBounds": "{{220, 180}, {660, 456}}"
]

let icvpDict: [String: Any] = [
    "arrangeBy": "none",
    "backgroundColorBlue": 0.051,
    "backgroundColorGreen": 0.035,
    "backgroundColorRed": 0.031,
    "backgroundImageAlias": aliasData,
    "backgroundType": 2,
    "gridOffsetX": 0.0,
    "gridOffsetY": 0.0,
    "gridSpacing": 100.0,
    "iconSize": 104.0,
    "labelOnBottom": true,
    "showIconPreview": true,
    "showItemInfo": false,
    "textSize": 12.0,
    "viewOptionsVersion": 1
]

let records: [DSStoreRecord] = [
    try .bplist(filename: ".", code: "bwsp", object: bwspDict),
    try .bplist(filename: ".", code: "icvp", object: icvpDict),
    .blob(filename: ".", code: "pBBk", data: bookmarkData),
    .long(filename: ".", code: "vSrn", value: 1),
    .iloc(filename: ".background", x: 2000, y: 2000),
    .iloc(filename: ".fseventsd", x: 2100, y: 2000),
    .iloc(filename: ".VolumeIcon.icns", x: 2200, y: 2000),
    .iloc(filename: appBundleName, x: 185, y: 204),
    .iloc(filename: "Applications", x: 475, y: 204)
]

let dsStorePath = (mountPath as NSString).appendingPathComponent(".DS_Store")
try writeSingleLeafDSStore(records: records, to: dsStorePath)
print("✅ Wrote headless-safe Finder .DS_Store to \(dsStorePath)")
