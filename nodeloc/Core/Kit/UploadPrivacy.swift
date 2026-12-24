//
//  UploadPrivacy.swift
//  nodeloc
//
//  Takes the place a picture or video was taken out of it before it is
//  uploaded. The server keeps and serves the original file, so whatever is in
//  it is public. `DiscourseClient.upload` and `uploadVideo` run every file
//  through here; no caller has to remember to.
//
//  A file that holds no location goes up byte for byte as it was. One that
//  does loses its metadata, not its pixels: JPEG, PNG, GIF and WebP are
//  rebuilt from the parts that aren't metadata, so nothing is re-encoded and
//  no animation frame is lost, and MP4/MOV have the location atoms blanked in
//  place. HEIC and TIFF, which the server doesn't take, become JPEG.
//

import Foundation
#if canImport(ImageIO)
import ImageIO
#endif

nonisolated enum UploadPrivacyError: LocalizedError {
    case locationNotRemoved

    var errorDescription: String? {
        AppString("没能去掉文件里的拍摄位置，所以没有上传。可以截图后再传，或换一个文件。")
    }
}

/// A file ready to upload. The name and type change with the format.
nonisolated struct CleanUpload: Sendable {
    var data: Data
    var fileName: String
    var mimeType: String
}

nonisolated enum UploadPrivacy {
    // MARK: Pictures

    /// The file without where it was taken. Throws when it holds a location
    /// that can't be taken out.
    @concurrent
    static func clean(_ data: Data, fileName: String, mimeType: String) async throws -> CleanUpload {
        let same = CleanUpload(data: data, fileName: fileName, mimeType: mimeType)
        if isMovie(data) {
            // Rare: videos go up from disk (`cleanVideo`), not from memory.
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("nodeloc-upload-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: url) }
            try data.write(to: url)
            guard let cleaned = try blankedVideo(at: url) else { return same }
            defer { try? FileManager.default.removeItem(at: cleaned) }
            return CleanUpload(data: try Data(contentsOf: cleaned), fileName: fileName, mimeType: mimeType)
        }
        if needsJPEG(data) {
            guard let jpeg = jpeg(from: data) else { throw UploadPrivacyError.locationNotRemoved }
            let name = (fileName as NSString).deletingPathExtension + ".jpg"
            return CleanUpload(data: try cleanImage(jpeg), fileName: name, mimeType: "image/jpeg")
        }
        return CleanUpload(data: try cleanImage(data), fileName: fileName, mimeType: mimeType)
    }

    static func cleanImage(_ data: Data) throws -> Data {
        let bytes = [UInt8](data)
        let verdict: Verdict
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) {
            verdict = jpegVerdict(bytes)
        } else if bytes.starts(with: pngSignature) {
            verdict = pngVerdict(bytes)
        } else if bytes.starts(with: Array("GIF8".utf8)) {
            verdict = gifVerdict(bytes)
        } else if bytes.count >= 12, bytes.starts(with: Array("RIFF".utf8)), bytes[8..<12].elementsEqual("WEBP".utf8) {
            verdict = webpVerdict(bytes)
        } else {
            return data // Not a picture: PDF, ZIP, text.
        }
        switch verdict {
        case .noLocation: return data
        case .cleaned(let out): return Data(out)
        case .unreadable:
            // Damaged. Nothing in it looks like metadata: let the server judge.
            guard mayHoldMetadata(data) else { return data }
            throw UploadPrivacyError.locationNotRemoved
        }
    }

    private enum Verdict {
        case noLocation
        case cleaned([UInt8])
        case unreadable
    }

    // MARK: JPEG

    private static func jpegVerdict(_ b: [UInt8]) -> Verdict {
        struct Segment { let marker: UInt8; let range: Range<Int>; let payload: Range<Int> }
        var segments: [Segment] = []
        var located = false
        var orientation = 1
        var i = 2
        var end: Int?
        while i + 1 < b.count {
            guard b[i] == 0xFF else { return .unreadable }
            let start = i
            while i + 1 < b.count, b[i + 1] == 0xFF { i += 1 }
            guard i + 1 < b.count else { return .unreadable }
            let marker = b[i + 1]
            i += 2
            if marker == 0xD9 { end = i; break }
            if marker == 0x01 || (0xD0...0xD7).contains(marker) { continue }
            guard let length = u16(b, i), length >= 2, i + length <= b.count else { return .unreadable }
            let payload = (i + 2)..<(i + length)
            i += length
            if marker == 0xDA { i = endOfScan(b, from: i) }
            segments.append(Segment(marker: marker, range: start..<i, payload: payload))

            switch marker {
            case 0xE1 where has(b, payload, "Exif\0"):
                let exif = readExif(Array(b[min(payload.lowerBound + 6, payload.upperBound)..<payload.upperBound]))
                located = located || exif.located
                orientation = exif.orientation
            case 0xE1, 0xED, 0xFE:
                located = located || holdsLocation(b[payload])
                if marker == 0xED { located = located || iptcHoldsLocation(b, payload) }
            default:
                break
            }
        }
        // Cut short, but still a picture: phones and viewers show those too.
        let stop = end ?? b.count
        // A gain map, a motion photo's clip, a camera's own trailer.
        if stop < b.count, mayHoldMetadata(Data(b[stop...])) { located = true }
        guard located else { return .noLocation }

        var out: [UInt8] = [0xFF, 0xD8]
        out.reserveCapacity(b.count)
        let exif = orientationExif(orientation).map { tiff -> [UInt8] in
            let body = Array("Exif\0\0".utf8) + tiff
            return [0xFF, 0xE1] + be16(body.count + 2) + body
        }
        // JFIF has to stay first.
        let jfif = segments.first?.marker == 0xE0
        if !jfif, let exif { out += exif }
        for (index, segment) in segments.enumerated() {
            let keep = switch segment.marker {
            case 0xE0, 0xEE: true
            case 0xE2: has(b, segment.payload, "ICC_PROFILE")
            case 0xE1...0xEF, 0xFE: false
            default: true
            }
            if keep { out += b[segment.range] }
            if index == 0, jfif, let exif { out += exif }
        }
        if end != nil { out += [0xFF, 0xD9] }
        return .cleaned(out)
    }

    /// Where the compressed data that follows an SOS header stops.
    private static func endOfScan(_ b: [UInt8], from start: Int) -> Int {
        b.withUnsafeBufferPointer { p in
            var i = start
            while i + 1 < p.count {
                if p[i] == 0xFF {
                    let next = p[i + 1]
                    if next != 0x00, next != 0xFF, !(0xD0...0xD7).contains(next) { return i }
                    i += next == 0xFF ? 1 : 2
                } else {
                    i += 1
                }
            }
            return p.count
        }
    }

    /// The IPTC record in a Photoshop block: city, sublocation, province,
    /// country and content location.
    private static func iptcHoldsLocation(_ b: [UInt8], _ range: Range<Int>) -> Bool {
        let places: Set<UInt8> = [26, 27, 90, 92, 95, 100, 101]
        var i = range.lowerBound
        while i + 2 < range.upperBound {
            if b[i] == 0x1C, b[i + 1] == 0x02, places.contains(b[i + 2]) { return true }
            i += 1
        }
        return false
    }

    // MARK: PNG

    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    private static func pngVerdict(_ b: [UInt8]) -> Verdict {
        var chunks: [(type: String, range: Range<Int>)] = []
        var located = false
        var orientation = 1
        var i = 8
        while i < b.count {
            guard let length = u32(b, i), length <= b.count, i + 12 + length <= b.count else { return .unreadable }
            let type = String(decoding: b[(i + 4)..<(i + 8)], as: UTF8.self)
            let payload = (i + 8)..<(i + 8 + length)
            chunks.append((type, i..<(i + 12 + length)))
            i += 12 + length
            switch type {
            case "eXIf":
                let exif = readExif(Array(b[payload]))
                located = located || exif.located
                orientation = exif.orientation
            case "tEXt", "zTXt", "iTXt":
                let keyword = String(decoding: b[payload].prefix { $0 != 0 }, as: UTF8.self)
                let lower = keyword.lowercased()
                if lower.hasPrefix("raw profile type"), !lower.hasSuffix("icc") { located = true }
                if lower.contains("gps") || lower.contains("location") { located = true }
                if type == "tEXt" || !isCompressedText(b, payload, keyword: keyword, type: type) {
                    located = located || holdsLocation(b[payload])
                } else if lower.contains("xmp") {
                    located = true // Compressed: can't be told, so it goes.
                }
            default:
                break
            }
            if type == "IEND" { break }
        }
        guard chunks.last?.type == "IEND" else { return .unreadable }
        if i < b.count, mayHoldMetadata(Data(b[i...])) { located = true }
        guard located else { return .noLocation }

        var out = pngSignature
        out.reserveCapacity(b.count)
        var exif = orientationExif(orientation).map { pngChunk("eXIf", $0) }
        for chunk in chunks where !["eXIf", "tEXt", "zTXt", "iTXt"].contains(chunk.type) {
            if chunk.type == "IDAT", let bytes = exif { out += bytes; exif = nil }
            out += b[chunk.range]
        }
        return .cleaned(out)
    }

    private static func isCompressedText(_ b: [UInt8], _ payload: Range<Int>, keyword: String, type: String) -> Bool {
        if type == "zTXt" { return true }
        let flag = payload.lowerBound + keyword.utf8.count + 1
        return flag < payload.upperBound && b[flag] == 1
    }

    static func pngChunk(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        let body = Array(type.utf8) + payload
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in body {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return be32(payload.count) + body + be32(Int(crc ^ 0xFFFF_FFFF))
    }

    // MARK: GIF

    private static func gifVerdict(_ b: [UInt8]) -> Verdict {
        guard b.count >= 13 else { return .unreadable }
        var i = 13
        if b[10] & 0x80 != 0 { i += 3 << (Int(b[10] & 0x07) + 1) }
        var drop: [Range<Int>] = []
        var located = false
        func skipSubBlocks() -> Bool {
            while i < b.count {
                let size = Int(b[i])
                i += 1 + size
                if size == 0 { return true }
            }
            return false
        }
        scan: while i < b.count {
            let start = i
            switch b[i] {
            case 0x3B:
                i += 1
                break scan
            case 0x2C:
                guard i + 10 <= b.count else { return .unreadable }
                let packed = b[i + 9]
                i += 10
                if packed & 0x80 != 0 { i += 3 << (Int(packed & 0x07) + 1) }
                i += 1
                guard skipSubBlocks() else { return .unreadable }
            case 0x21:
                guard i + 2 < b.count else { return .unreadable }
                let label = b[i + 1]
                i += 2
                guard skipSubBlocks() else { return .unreadable }
                let isXMP = label == 0xFF && has(b, (start + 3)..<i, "XMP Data")
                if isXMP || label == 0xFE {
                    drop.append(start..<i)
                    located = located || holdsLocation(b[start..<i])
                }
            default:
                return .unreadable
            }
        }
        let stop = min(i, b.count)
        if stop < b.count, mayHoldMetadata(Data(b[stop...])) { located = true }
        guard located else { return .noLocation }
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        var from = 0
        for range in drop {
            out += b[from..<range.lowerBound]
            from = range.upperBound
        }
        out += b[from..<stop]
        return .cleaned(out)
    }

    // MARK: WebP

    private static func webpVerdict(_ b: [UInt8]) -> Verdict {
        var chunks: [(type: String, range: Range<Int>)] = []
        var located = false
        var orientation = 1
        guard let riff = le32(b, 4) else { return .unreadable }
        let stop = min(b.count, 8 + riff + (riff & 1))
        var i = 12
        while i < stop {
            guard let size = le32(b, i + 4), i + 8 + size <= b.count else { return .unreadable }
            let type = String(decoding: b[i..<(i + 4)], as: UTF8.self)
            let payload = (i + 8)..<(i + 8 + size)
            let next = min(b.count, payload.upperBound + (size & 1))
            chunks.append((type, i..<next))
            i = next
            if type == "EXIF" {
                let skip = has(b, payload, "Exif\0") ? 6 : 0
                let exif = readExif(Array(b[min(payload.lowerBound + skip, payload.upperBound)..<payload.upperBound]))
                located = located || exif.located
                orientation = exif.orientation
            } else if type == "XMP " {
                located = located || holdsLocation(b[payload])
            }
        }
        if stop < b.count, mayHoldMetadata(Data(b[stop...])) { located = true }
        guard located else { return .noLocation }

        let exif = orientationExif(orientation)
        var body = Array("WEBP".utf8)
        body.reserveCapacity(b.count)
        for chunk in chunks where chunk.type != "EXIF" && chunk.type != "XMP " {
            var bytes = Array(b[chunk.range])
            // The header says which metadata chunks follow.
            if chunk.type == "VP8X", bytes.count > 8 {
                bytes[8] &= ~0x0C
                if exif != nil { bytes[8] |= 0x08 }
            }
            if bytes.count & 1 == 1 { bytes.append(0) }
            body += bytes
        }
        if let exif { body += Array("EXIF".utf8) + le32Bytes(exif.count) + exif }
        return .cleaned(Array("RIFF".utf8) + le32Bytes(body.count) + body)
    }

    // MARK: Exif, XMP

    /// Whether an Exif block says where, and which way up the picture goes.
    static func readExif(_ t: [UInt8]) -> (located: Bool, orientation: Int) {
        guard t.count >= 8 else { return (!t.isEmpty, 1) }
        let little: Bool
        switch (t[0], t[1]) {
        case (0x49, 0x49): little = true
        case (0x4D, 0x4D): little = false
        default: return (true, 1)
        }
        func short(_ i: Int) -> Int? {
            guard i >= 0, i + 2 <= t.count else { return nil }
            return little ? Int(t[i]) | Int(t[i + 1]) << 8 : Int(t[i]) << 8 | Int(t[i + 1])
        }
        func long(_ i: Int) -> Int? {
            guard let a = short(i), let b = short(i + 2) else { return nil }
            return little ? a | b << 16 : a << 16 | b
        }
        /// Tag to where its value sits; nil when the directory runs off the end.
        func directory(_ offset: Int) -> (tags: [Int: Int], next: Int)? {
            guard let count = short(offset), offset + 2 + count * 12 <= t.count else { return nil }
            var tags: [Int: Int] = [:]
            for n in 0..<count {
                let entry = offset + 2 + n * 12
                if let tag = short(entry) { tags[tag] = entry + 8 }
            }
            return (tags, long(offset + 2 + count * 12) ?? 0)
        }
        guard let first = long(4), let main = directory(first) else { return (true, 1) }
        var orientation = 1
        if let at = main.tags[0x0112], let value = short(at), (1...8).contains(value) { orientation = value }

        var directories = [main.tags]
        if main.next != 0, let thumbnail = directory(main.next) { directories.append(thumbnail.tags) }
        for tags in directories {
            // XMP and IPTC tucked into the TIFF directory itself.
            if tags[0x02BC] != nil || tags[0x83BB] != nil || tags[0x8649] != nil { return (true, orientation) }
            guard let at = tags[0x8825] else { continue }
            guard let offset = long(at), let gps = directory(offset) else { return (true, orientation) }
            // Cameras without a fix still write a version and an empty block.
            if gps.tags.keys.contains(where: { [2, 4, 20, 22, 27, 28].contains($0) }) { return (true, orientation) }
        }
        return (false, orientation)
    }

    /// An Exif block that says only which way up; nil for the usual way.
    private static func orientationExif(_ orientation: Int) -> [UInt8]? {
        guard orientation != 1 else { return nil }
        return [0x49, 0x49, 0x2A, 0x00, 0x08, 0, 0, 0, 0x01, 0x00,
                0x12, 0x01, 0x03, 0x00, 0x01, 0, 0, 0, UInt8(orientation), 0, 0, 0,
                0, 0, 0, 0]
    }

    private static let placeWords: [Data] = [
        "GPSL", "GPSDest", "atitude", ":City", ":State", "Country", ":Location", "LocationC", "LocationS", "Sublocation",
        "sublocation", "location.",
    ].map { Data($0.utf8) }

    /// Names of places in XMP or a comment, in whichever width it is written.
    private static func holdsLocation(_ bytes: ArraySlice<UInt8>) -> Bool {
        let wide = bytes.prefix(400).filter { $0 == 0 }.count > 100
        let data = wide ? Data(bytes.filter { $0 != 0 }) : Data(bytes)
        return placeWords.contains { data.range(of: $0) != nil }
    }

    /// Anything that looks like a metadata block or a second file inside.
    private static func mayHoldMetadata(_ data: Data) -> Bool {
        ["Exif\0", "http://ns.adobe.com/x", "<x:xmpmeta", "Photoshop 3.0", "ftyp", "GPS"].contains {
            data.range(of: Data($0.utf8)) != nil
        }
    }

    // MARK: Formats the server doesn't take

    private static func isoBrand(_ data: Data) -> String? {
        let head = [UInt8](data.prefix(12))
        guard head.count == 12, head[4..<8].elementsEqual("ftyp".utf8) else { return nil }
        return String(decoding: head[8..<12], as: UTF8.self)
    }

    private static let pictureBrands: Set<String> = ["heic", "heix", "heim", "heis", "hevc", "hevx", "mif1", "msf1", "avif", "avis"]

    private static func needsJPEG(_ data: Data) -> Bool {
        if let brand = isoBrand(data) { return pictureBrands.contains(brand) }
        let head = [UInt8](data.prefix(4))
        return head == [0x49, 0x49, 0x2A, 0x00] || head == [0x4D, 0x4D, 0x00, 0x2A]
    }

    private static func isMovie(_ data: Data) -> Bool {
        if let brand = isoBrand(data) { return !pictureBrands.contains(brand) }
        return data.starts(with: [0x1A, 0x45, 0xDF, 0xA3])
    }

    /// The first picture as a JPEG, the same size, way up and colours.
    private static func jpeg(from data: Data) -> Data? {
        #if canImport(ImageIO)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: kCFNull as Any,
            kCGImageDestinationLossyCompressionQuality: 0.9,
        ]
        CGImageDestinationAddImageFromSource(destination, source, CGImageSourceGetPrimaryImageIndex(source), options as CFDictionary)
        guard CGImageDestinationFinalize(destination), out.length > 0 else { return nil }
        return out as Data
        #else
        return nil
        #endif
    }

    // MARK: Numbers

    private static func has(_ b: [UInt8], _ range: Range<Int>, _ prefix: String) -> Bool {
        b[range].starts(with: prefix.utf8)
    }

    private static func u16(_ b: [UInt8], _ i: Int) -> Int? {
        i + 2 <= b.count ? Int(b[i]) << 8 | Int(b[i + 1]) : nil
    }

    private static func u32(_ b: [UInt8], _ i: Int) -> Int? {
        i + 4 <= b.count ? Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3]) : nil
    }

    private static func le32(_ b: [UInt8], _ i: Int) -> Int? {
        i + 4 <= b.count ? Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24 : nil
    }

    private static func be16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
    private static func be32(_ v: Int) -> [UInt8] { be16(v >> 16) + be16(v & 0xFFFF) }
    private static func le32Bytes(_ v: Int) -> [UInt8] { be32(v).reversed() }
}

// MARK: - Videos

nonisolated extension UploadPrivacy {
    /// A cleaned copy of a video that says where it was filmed, for the caller
    /// to delete; nil when it doesn't, and the file can go up as it is.
    @concurrent
    static func cleanVideo(at url: URL) async throws -> URL? {
        try blankedVideo(at: url)
    }

    /// MP4 and MOV keep the location in small atoms beside the pictures. Those
    /// turn into `free` atoms full of zeros: nothing moves, so the file stays
    /// the same length and plays the same.
    fileprivate static func blankedVideo(at url: URL) throws -> URL? {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let size = Int(try input.seekToEnd())
        func read(_ offset: Int, _ count: Int) throws -> [UInt8] {
            try input.seek(toOffset: UInt64(offset))
            return [UInt8](try input.read(upToCount: count) ?? Data())
        }

        var blanks: [Blank] = []
        let head = try read(0, 12)
        if head.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) {
            // Matroska and WebM: a tag, near one end of the file.
            let window = 2 << 20
            for start in Set([0, max(0, size - window)]) {
                blanks += matroskaLocations(try read(start, window)).map { Blank(offset: start + $0.lowerBound, count: $0.count, byte: 0x20) }
            }
        } else {
            let known: Set<String> = ["ftyp", "moov", "mdat", "wide", "free", "skip", "pnot"]
            guard head.count == 12, known.contains(String(decoding: head[4..<8], as: UTF8.self)) else { return nil }
            var offset = 0
            while offset + 8 <= size {
                let header = try read(offset, 16)
                guard let atom = Atom(header, at: 0, limit: size - offset) else { break }
                if atom.type == "moov" || ((atom.type == "uuid" || atom.type == "meta") && atom.size < 16 << 20) {
                    guard atom.size < 512 << 20 else { throw UploadPrivacyError.locationNotRemoved }
                    let bytes = try read(offset, atom.size)
                    guard bytes.count == atom.size else { break }
                    if atom.type == "moov" {
                        try blanks += moovBlanks(bytes, atom, base: offset, read: read)
                    } else if namesPlace(bytes[...]) {
                        blanks += Blank.atom(atom, base: offset)
                    }
                }
                offset += atom.size
            }
        }
        guard !blanks.isEmpty else { return nil }

        let copy = FileManager.default.temporaryDirectory
            .appendingPathComponent("nodeloc-upload-\(UUID().uuidString)")
            .appendingPathExtension(url.pathExtension)
        do {
            try FileManager.default.copyItem(at: url, to: copy)
            let output = try FileHandle(forUpdating: copy)
            defer { try? output.close() }
            for blank in blanks {
                try output.seek(toOffset: UInt64(blank.offset))
                if let name = blank.name { try output.write(contentsOf: Data(name.utf8)) }
                var left = blank.count
                while left > 0 {
                    let part = min(left, 1 << 20)
                    try output.write(contentsOf: Data(repeating: blank.byte, count: part))
                    left -= part
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: copy)
            throw error
        }
        return copy
    }

    private struct Blank {
        var offset: Int
        var count: Int
        var byte: UInt8 = 0
        var name: String?

        /// Renames an atom to `free` and empties it.
        static func atom(_ atom: Atom, base: Int) -> [Blank] {
            [Blank(offset: base + atom.start + 4, count: 0, name: "free"),
             Blank(offset: base + atom.body.lowerBound, count: atom.body.count)]
        }
    }

    private struct Atom {
        let type: String
        let start: Int
        let size: Int
        let body: Range<Int>

        init?(_ b: [UInt8], at i: Int, limit: Int) {
            guard i + 8 <= b.count, limit >= 8 else { return nil }
            var size = Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3])
            var header = 8
            if size == 1 {
                guard i + 16 <= b.count, b[i + 8] < 0x40 else { return nil }
                size = b[(i + 8)..<(i + 16)].reduce(0) { $0 << 8 | Int($1) }
                header = 16
            } else if size == 0 {
                size = limit
            }
            guard size >= header, size <= limit else { return nil }
            // Latin-1, so that © reads as itself.
            type = String(String.UnicodeScalarView(b[(i + 4)..<(i + 8)].map { Unicode.Scalar($0) }))
            start = i
            self.size = size
            body = (i + header)..<(i + size)
        }
    }

    private static func atoms(_ b: [UInt8], in range: Range<Int>) -> [Atom] {
        var out: [Atom] = []
        var i = range.lowerBound
        while let atom = Atom(b, at: i, limit: range.upperBound - i) {
            out.append(atom)
            i += atom.size
        }
        return out
    }

    private static func moovBlanks(_ b: [UInt8], _ moov: Atom, base: Int, read: (Int, Int) throws -> [UInt8]) throws -> [Blank] {
        var blanks: [Blank] = []
        let children = atoms(b, in: moov.body)
        for child in children {
            switch child.type {
            case "udta", "meta", "uuid":
                blanks += describing(b, child, base: base)
            case "trak":
                let parts = atoms(b, in: child.body)
                if try trackLogsPlace(b, parts, read: read) {
                    // A fragmented file keeps the log where this doesn't look.
                    guard !children.contains(where: { $0.type == "mvex" }), let samples = sampleRanges(b, parts) else {
                        throw UploadPrivacyError.locationNotRemoved
                    }
                    blanks += samples.map { Blank(offset: $0.lowerBound, count: $0.count) }
                    blanks += Blank.atom(child, base: base)
                } else {
                    for part in parts where ["udta", "meta", "uuid"].contains(part.type) {
                        blanks += describing(b, part, base: base)
                    }
                }
            default:
                break
            }
        }
        return blanks
    }

    /// The location parts of a user data or metadata atom.
    private static func describing(_ b: [UInt8], _ atom: Atom, base: Int) -> [Blank] {
        guard atom.type == "udta" else { return namesPlace(b[atom.body]) ? Blank.atom(atom, base: base) : [] }
        return atoms(b, in: atom.body)
            .filter { ["©xyz", "loci", "GPMF"].contains($0.type) || namesPlace(b[$0.body]) }
            .flatMap { Blank.atom($0, base: base) }
    }

    private static let videoPlaceWords: [Data] =
        [Data("location".utf8), Data([0xA9] + Array("xyz".utf8))] + placeWords

    private static func namesPlace(_ bytes: ArraySlice<UInt8>) -> Bool {
        let data = Data(bytes)
        return videoPlaceWords.contains { data.range(of: $0) != nil }
    }

    /// Action cameras and drones log a position every second in a track of
    /// its own, some of them as subtitles.
    private static func trackLogsPlace(_ b: [UInt8], _ parts: [Atom], read: (Int, Int) throws -> [UInt8]) throws -> Bool {
        guard let media = parts.first(where: { $0.type == "mdia" }) else { return false }
        let inside = atoms(b, in: media.body)
        guard let handler = inside.first(where: { $0.type == "hdlr" }), handler.body.count >= 12 else { return false }
        let kindAt = handler.body.lowerBound + 8
        let kind = String(decoding: b[kindAt..<(kindAt + 4)], as: UTF8.self)
        guard kind != "vide", kind != "soun", let table = sampleTable(b, parts),
              let descriptions = table.first(where: { $0.type == "stsd" }), descriptions.body.count >= 16 else { return false }
        let entryAt = descriptions.body.lowerBound + 12
        let entry = String(decoding: b[entryAt..<(entryAt + 4)], as: UTF8.self)
        if ["gpmd", "camm", "djmd", "dbgi", "rtmd"].contains(entry) { return true }
        if namesPlace(b[descriptions.body]) { return true }
        guard ["text", "sbtl", "subt", "clcp"].contains(kind), let first = sampleRanges(b, parts)?.first else { return false }
        let sample = Data(try read(first.lowerBound, min(first.count, 4096)))
        return ["GPS", "atitude"].contains { sample.range(of: Data($0.utf8)) != nil }
    }

    private static func sampleTable(_ b: [UInt8], _ parts: [Atom]) -> [Atom]? {
        var level = parts
        for name in ["mdia", "minf", "stbl"] {
            guard let next = level.first(where: { $0.type == name }) else { return nil }
            level = atoms(b, in: next.body)
        }
        return level
    }

    /// Where a track's samples are in the file, chunk by chunk.
    private static func sampleRanges(_ b: [UInt8], _ parts: [Atom]) -> [Range<Int>]? {
        guard let table = sampleTable(b, parts) else { return nil }
        func words(_ name: String) -> (Int) -> Int? {
            let body = table.first { $0.type == name }?.body ?? 0..<0
            return { index in
                let i = body.lowerBound + index * 4
                guard index >= 0, i + 4 <= body.upperBound else { return nil }
                return b[i..<(i + 4)].reduce(0) { $0 << 8 | Int($1) }
            }
        }
        let long = table.contains { $0.type == "co64" }
        let offsets = words(long ? "co64" : "stco"), sizes = words("stsz"), runs = words("stsc")
        guard let chunkCount = offsets(1), let uniform = sizes(1), let sampleCount = sizes(2), let runCount = runs(1) else { return nil }
        var out: [Range<Int>] = []
        var sample = 0, run = 0
        for chunk in 0..<chunkCount {
            while run + 1 < runCount, let next = runs(2 + (run + 1) * 3), next <= chunk + 1 { run += 1 }
            guard let perChunk = runs(2 + run * 3 + 1) else { return nil }
            var length = 0
            for _ in 0..<perChunk where sample < sampleCount {
                guard let size = uniform != 0 ? uniform : sizes(3 + sample) else { return nil }
                length += size
                sample += 1
            }
            let start: Int?
            if long, let high = offsets(2 + chunk * 2), let low = offsets(3 + chunk * 2), high < 1 << 30 {
                start = high << 32 | low
            } else {
                start = long ? nil : offsets(2 + chunk)
            }
            guard let start else { return nil }
            if length > 0 { out.append(start..<(start + length)) }
        }
        return out
    }

    /// `+31.2304+121.4737/` shortly after a tag called LOCATION.
    private static func matroskaLocations(_ b: [UInt8]) -> [Range<Int>] {
        let data = Data(b)
        let digits = Set("+-.0123456789/".utf8)
        var out: [Range<Int>] = []
        for word in ["LOCATION", "location"] {
            var from = 0
            while let hit = data.range(of: Data(word.utf8), in: from..<data.count) {
                from = hit.upperBound
                var i = hit.upperBound
                let limit = min(b.count, i + 96)
                while i < limit {
                    guard b[i] == 0x2B || b[i] == 0x2D else { i += 1; continue }
                    let start = i
                    while i < b.count, digits.contains(b[i]) { i += 1 }
                    if i - start >= 8 { out.append(start..<i) }
                }
            }
        }
        return out
    }
}
