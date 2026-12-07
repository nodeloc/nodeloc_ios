//
//  ComposeVideoSource.swift
//  nodeloc
//
//  Getting a video into a composer, shared by the topic composer and the
//  reply bar: from Photos or from Files, always as a private temp file (videos
//  run to hundreds of MB, so never as bytes in memory), checked against what
//  the server takes, then uploaded to `POST /api/v1/videos` with progress.
//  The post embeds the result as `[video id=<sha1>]` on a line of its own,
//  exactly what the web editor inserts.
//

import CoreGraphics
import CoreTransferable
import Foundation
import UniformTypeIdentifiers

/// A video the photo picker hands over as a file. The copy is ours: the
/// picker's own file goes away when the import closure returns.
nonisolated struct PickedVideoFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let copy = ComposeVideoSource.temporaryURL(extension: ext)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedVideoFile(url: copy)
        }
    }
}

nonisolated enum ComposeVideoSource {
    /// The formats the server takes (`internal/video/service.go`, `extensions`).
    static let allowedExtensions: Set<String> = ["mp4", "mov", "avi", "webm", "mkv", "m4v", "wmv", "flv"]

    /// The most the server can ever be set to take (its admin setting stops at
    /// 2048 MB). The site's actual limit, 500 MB by default, isn't in the app
    /// API: a file over it is refused by the server with its own message.
    static let maximumBytes: Int64 = 2048 << 20

    /// What the Files picker offers: anything movie-like, plus the containers
    /// iOS has no type for out of the box (MKV, FLV, WMV, WebM).
    static var importableTypes: [UTType] {
        var types: [UTType] = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .avi]
        for ext in ["mkv", "webm", "wmv", "flv", "m4v"] {
            if let type = UTType(filenameExtension: ext), !types.contains(type) { types.append(type) }
        }
        return types
    }

    enum Failure: LocalizedError {
        case unreadable
        case unsupportedFormat
        case tooLarge(Int64)

        var errorDescription: String? {
            switch self {
            case .unreadable:
                AppString("无法读取所选视频。")
            case .unsupportedFormat:
                AppString("只支持 MP4、MOV、AVI、WebM、MKV、M4V、WMV 和 FLV 视频")
            case .tooLarge(let bytes):
                AppString("视频不能超过 \(Int(maximumBytes >> 20)) MB，这个有 \(Int((bytes + (1 << 20) - 1) >> 20)) MB")
            }
        }
    }

    static func temporaryURL(extension ext: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("nodeloc-video-\(UUID().uuidString)")
            .appendingPathExtension(ext.lowercased())
    }

    /// Copies a file the Files picker returned (security-scoped, outside the
    /// sandbox) to a temp file of our own.
    static func copyImported(_ url: URL) throws -> URL {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let ext = url.pathExtension.isEmpty ? "mov" : url.pathExtension
        let copy = temporaryURL(extension: ext)
        try FileManager.default.copyItem(at: url, to: copy)
        return copy
    }

    /// Turns a temp copy of a picked video into a composer attachment. Throws
    /// (after removing the copy) when the server would refuse the file anyway.
    static func attachment(forTemporaryFile url: URL) async throws -> ComposeVideoAttachment {
        let ext = url.pathExtension.lowercased()
        guard allowedExtensions.contains(ext) else {
            VideoExporter.discard(url)
            throw Failure.unsupportedFormat
        }
        let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        guard size > 0 else {
            VideoExporter.discard(url)
            throw Failure.unreadable
        }
        guard size <= maximumBytes else {
            VideoExporter.discard(url)
            throw Failure.tooLarge(size)
        }
        // AVFoundation can't open MKV, FLV, WMV or WebM. Those still upload
        // (the server transcodes them), just without a local poster or trimming.
        let meta = await VideoExporter.metadata(for: url)
        var attachment = ComposeVideoAttachment(
            sourceURL: url,
            pixelSize: meta?.pixelSize ?? .zero,
            duration: meta?.duration ?? 0,
            fileName: "nodeloc-video-\(UUID().uuidString).\(ext)",
            mimeType: mimeType(forExtension: ext)
        )
        if meta != nil {
            attachment.posterData = await VideoExporter.posterPNG(for: url)
        }
        return attachment
    }

    static func mimeType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "mov": "video/quicktime"
        case "mp4", "m4v": "video/mp4"
        default: UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        }
    }

    /// What goes into the post for an uploaded video, as the web editor writes it.
    static func marker(sha1: String) -> String { "[video id=\(sha1)]" }

    /// The SHA-1 inside a `[video id=…]` marker.
    static func sha1(fromMarker marker: String) -> String? {
        guard marker.hasPrefix("[video id="), marker.hasSuffix("]") else { return nil }
        let id = marker.dropFirst("[video id=".count).dropLast()
        return id.count == 40 && id.allSatisfy(\.isHexDigit) ? String(id) : nil
    }
}
