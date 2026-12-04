//
//  GameZip.swift
//  nodeloc
//
//  A minimal reader for `.nlgame` packages, which are plain zip files
//  (docs/game-container-design.md §3.1). iOS has no public zip API and the
//  project has no zip dependency, so this reads the central directory itself
//  and inflates with Apple's Compression framework (`COMPRESSION_ZLIB` is raw
//  DEFLATE, which is what zip method 8 stores).
//
//  Deliberately narrow: stored (0) and deflate (8) entries only; no ZIP64, no
//  encryption, no multi-disk. Anything else is rejected rather than guessed at
//  — a package that needs more than this is not one the platform produced.
//  Every entry's CRC-32 is checked, and the per-file SHA-256 check that follows
//  (`GamePackageManager`) is what actually establishes trust.
//

import Compression
import Foundation

nonisolated enum GameZipError: Error {
    case notAZip
    case unsupported(String)
    case corrupt(String)
    case unsafePath(String)
    case tooLarge
}

nonisolated enum GameZip {
    /// Unpacked size above which a package is refused, whatever its manifest
    /// says — a zip bomb guard. The doc caps packages at 20MB compressed.
    static let maximumUnpackedBytes = 200 * 1024 * 1024
    static let maximumEntries = 20_000

    struct Entry {
        let path: String
        let method: UInt16
        let crc32: UInt32
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
        var isDirectory: Bool { path.hasSuffix("/") }
    }

    /// Extracts every entry of the zip at `archive` into `destination`, which
    /// must exist and be empty. Paths are checked before anything is written:
    /// absolute paths, `..` and backslashes are refused.
    static func extract(_ archive: URL, to destination: URL) throws {
        let data = try Data(contentsOf: archive, options: .mappedIfSafe)
        let entries = try centralDirectory(of: data)
        var total = 0
        for entry in entries {
            total += entry.uncompressedSize
            guard total <= maximumUnpackedBytes else { throw GameZipError.tooLarge }
        }
        let fileManager = FileManager.default
        for entry in entries {
            let components = try safeComponents(entry.path)
            guard !components.isEmpty else { continue }
            let target = components.reduce(destination) { $0.appending(path: $1, directoryHint: .notDirectory) }
            if entry.isDirectory {
                try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let contents = try read(entry, in: data)
            try contents.write(to: target, options: .withoutOverwriting)
        }
    }

    /// The one file a caller needs before deciding to install, such as
    /// `manifest.json` from a package dropped into the debug folder.
    static func read(_ path: String, from archive: URL) throws -> Data? {
        let data = try Data(contentsOf: archive, options: .mappedIfSafe)
        guard let entry = try centralDirectory(of: data).first(where: { $0.path == path }) else { return nil }
        return try read(entry, in: data)
    }

    // MARK: Parsing

    static func safeComponents(_ path: String) throws -> [String] {
        guard !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else {
            throw GameZipError.unsafePath(path)
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.contains(where: { $0 == ".." || $0 == "." }) else { throw GameZipError.unsafePath(path) }
        return parts
    }

    private static func centralDirectory(of data: Data) throws -> [Entry] {
        // End of central directory: 22 bytes plus a comment of up to 64KB.
        guard data.count >= 22 else { throw GameZipError.notAZip }
        let lowest = max(0, data.count - 22 - 0xFFFF)
        var eocd: Int?
        var index = data.count - 22
        while index >= lowest {
            if data.u32(index) == 0x06054B50 { eocd = index; break }
            index -= 1
        }
        guard let eocd else { throw GameZipError.notAZip }
        let count = Int(data.u16(eocd + 10))
        let size = Int(data.u32(eocd + 12))
        let offset = Int(data.u32(eocd + 16))
        guard count != 0xFFFF, offset != 0xFFFF_FFFF else { throw GameZipError.unsupported("zip64") }
        guard count <= maximumEntries else { throw GameZipError.tooLarge }
        guard offset + size <= data.count else { throw GameZipError.corrupt("central directory") }

        var entries: [Entry] = []
        var cursor = offset
        for _ in 0..<count {
            guard cursor + 46 <= data.count, data.u32(cursor) == 0x02014B50 else {
                throw GameZipError.corrupt("central entry")
            }
            let flags = data.u16(cursor + 8)
            let method = data.u16(cursor + 10)
            let crc = data.u32(cursor + 16)
            let compressed = Int(data.u32(cursor + 20))
            let uncompressed = Int(data.u32(cursor + 24))
            let nameLength = Int(data.u16(cursor + 28))
            let extraLength = Int(data.u16(cursor + 30))
            let commentLength = Int(data.u16(cursor + 32))
            let localOffset = Int(data.u32(cursor + 42))
            guard flags & 0x1 == 0 else { throw GameZipError.unsupported("encrypted entry") }
            guard method == 0 || method == 8 else { throw GameZipError.unsupported("method \(method)") }
            guard compressed != 0xFFFF_FFFF, uncompressed != 0xFFFF_FFFF else {
                throw GameZipError.unsupported("zip64")
            }
            let nameStart = cursor + 46
            guard nameStart + nameLength <= data.count else { throw GameZipError.corrupt("name") }
            let name = String(decoding: data[nameStart..<(nameStart + nameLength)], as: UTF8.self)
            entries.append(Entry(
                path: name, method: method, crc32: crc,
                compressedSize: compressed, uncompressedSize: uncompressed,
                localHeaderOffset: localOffset
            ))
            cursor = nameStart + nameLength + extraLength + commentLength
        }
        return entries
    }

    private static func read(_ entry: Entry, in data: Data) throws -> Data {
        let local = entry.localHeaderOffset
        guard local + 30 <= data.count, data.u32(local) == 0x04034B50 else {
            throw GameZipError.corrupt("local header for \(entry.path)")
        }
        let start = local + 30 + Int(data.u16(local + 26)) + Int(data.u16(local + 28))
        guard start + entry.compressedSize <= data.count else { throw GameZipError.corrupt(entry.path) }
        let raw = data[start..<(start + entry.compressedSize)]
        let output: Data
        switch entry.method {
        case 0:
            output = Data(raw)
        default:
            output = try inflate(Data(raw), expectedSize: entry.uncompressedSize)
        }
        guard output.count == entry.uncompressedSize, CRC32.checksum(output) == entry.crc32 else {
            throw GameZipError.corrupt("checksum of \(entry.path)")
        }
        return output
    }

    private static func inflate(_ input: Data, expectedSize: Int) throws -> Data {
        if expectedSize == 0 { return Data() }
        var output = Data(count: expectedSize)
        let written = output.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) -> Int in
            input.withUnsafeBytes { (source: UnsafeRawBufferPointer) -> Int in
                guard let destinationBase = destination.bindMemory(to: UInt8.self).baseAddress,
                      let sourceBase = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    destinationBase, expectedSize, sourceBase, input.count, nil, COMPRESSION_ZLIB
                )
            }
        }
        guard written == expectedSize else { throw GameZipError.corrupt("inflate") }
        return output
    }
}

/// CRC-32 (IEEE), as zip uses.
nonisolated enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { index -> UInt32 in
        var value = UInt32(index)
        for _ in 0..<8 { value = (value & 1) != 0 ? (0xEDB8_8320 ^ (value >> 1)) : (value >> 1) }
        return value
    }

    static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for byte in bytes {
                crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}

private extension Data {
    /// Little-endian reads at an absolute offset into the data's own indices.
    nonisolated func u16(_ offset: Int) -> UInt16 {
        let base = startIndex + offset
        return UInt16(self[base]) | UInt16(self[base + 1]) << 8
    }

    nonisolated func u32(_ offset: Int) -> UInt32 {
        let base = startIndex + offset
        return UInt32(self[base]) | UInt32(self[base + 1]) << 8 | UInt32(self[base + 2]) << 16 | UInt32(self[base + 3]) << 24
    }
}
