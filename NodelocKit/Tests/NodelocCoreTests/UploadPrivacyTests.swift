//
//  UploadPrivacyTests.swift
//
//  Pictures and videos made here, with and without a location in them.
//

#if canImport(ImageIO) && canImport(AVFoundation)
import AVFoundation
import CoreGraphics
import ImageIO
import XCTest
@testable import NodelocCore

/// Answers every request like the upload endpoint and keeps what was sent.
private final class UploadRecorder: URLProtocol {
    nonisolated(unsafe) static var body: Data?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var sent = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { sent.append(contentsOf: buffer[..<count]) }
            stream.close()
        }
        Self.body = sent
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"upload":{"id":1,"url":"/uploads/a.jpg"}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class UploadPrivacyTests: XCTestCase {
    private let gps: [CFString: Any] = [
        kCGImagePropertyGPSLatitude: 31.2304, kCGImagePropertyGPSLatitudeRef: "N",
        kCGImagePropertyGPSLongitude: 121.4737, kCGImagePropertyGPSLongitudeRef: "E",
    ]

    // MARK: Making files

    private func picture(_ shade: CGFloat = 0.2, width: Int = 48, height: Int = 32) -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.displayP3)!
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(colorSpace: space, components: [shade, 0.6, 0.9, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(colorSpace: space, components: [1, 0.1, 0.1, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: 10, height: 6))
        return context.makeImage()!
    }

    private func file(_ type: String, _ properties: [CFString: Any], frames: [[CFString: Any]] = [[:]], whole: [CFString: Any] = [:]) -> Data {
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, type as CFString, frames.count, nil)!
        CGImageDestinationSetProperties(destination, whole as CFDictionary)
        for (index, frame) in frames.enumerated() {
            CGImageDestinationAddImage(destination, picture(CGFloat(index) * 0.3), properties.merging(frame) { $1 } as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return out as Data
    }

    // MARK: Reading them back

    private func properties(_ data: Data) -> [CFString: Any] {
        CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithData(data as CFData, nil)!, 0, nil) as! [CFString: Any]
    }

    private func frames(_ data: Data) -> Int { CGImageSourceGetCount(CGImageSourceCreateWithData(data as CFData, nil)!) }

    private func pixels(_ data: Data, frame: Int = 0) -> Data {
        CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(data as CFData, nil)!, frame, nil)!.dataProvider!.data! as Data
    }

    private func assertNoPlace(_ data: Data, line: UInt = #line) {
        let found = properties(data)
        XCTAssertNil(found[kCGImagePropertyGPSDictionary], line: line)
        let iptc = found[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        XCTAssertNil(iptc?[kCGImagePropertyIPTCCity], line: line)
        for word in ["GPSLatitude", "Shanghai"] { XCTAssertNil(data.range(of: Data(word.utf8)), word, line: line) }
    }

    private func clean(_ data: Data, _ name: String = "a.jpg", _ mime: String = "image/jpeg") async throws -> CleanUpload {
        try await UploadPrivacy.clean(data, fileName: name, mimeType: mime)
    }

    // MARK: Pictures

    func testTurnedJPEGLosesThePlaceAndNothingElse() async throws {
        let original = file("public.jpeg", [
            kCGImagePropertyGPSDictionary: gps,
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCity: "Shanghai"],
        ])
        XCTAssertNotNil(properties(original)[kCGImagePropertyGPSDictionary])
        let cleaned = try await clean(original).data
        assertNoPlace(cleaned)
        let before = properties(original), after = properties(cleaned)
        XCTAssertEqual(after[kCGImagePropertyOrientation] as? Int, 6)
        XCTAssertEqual(after[kCGImagePropertyPixelWidth] as? Int, before[kCGImagePropertyPixelWidth] as? Int)
        XCTAssertNotNil(before[kCGImagePropertyProfileName])
        XCTAssertEqual(after[kCGImagePropertyProfileName] as? String, before[kCGImagePropertyProfileName] as? String)
        XCTAssertEqual(pixels(cleaned), pixels(original))
        // A second pass has nothing left to do.
        let again = try await clean(cleaned).data
        XCTAssertEqual(again, cleaned)
    }

    func testCityAloneCounts() async throws {
        let original = file("public.jpeg", [kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCity: "Shanghai"]])
        let cleaned = try await clean(original).data
        XCTAssertNotEqual(cleaned, original)
        assertNoPlace(cleaned)
    }

    func testPlaceInAFileTuckedBehindTheJPEG() async throws {
        let plain = file("public.jpeg", [:])
        let original = plain + file("public.jpeg", [kCGImagePropertyGPSDictionary: gps])
        let cleaned = try await clean(original).data
        XCTAssertLessThanOrEqual(cleaned.count, plain.count)
        XCTAssertNil(cleaned.range(of: Data("Exif".utf8)))
        XCTAssertEqual(pixels(cleaned), pixels(plain))
    }

    func testFilesWithoutAPlaceAreUntouched() async throws {
        let camera: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifLensModel: "Lens"],
        ]
        for type in ["public.jpeg", "public.png"] {
            let original = file(type, camera)
            let result = try await clean(original, "x", "image/x")
            XCTAssertEqual(result.data, original, type)
            XCTAssertEqual(result.fileName, "x")
        }
        let gif = file("com.compuserve.gif", [:], frames: [[:], [:]])
        let same = try await clean(gif).data
        XCTAssertEqual(same, gif)
        let pdf = Data("%PDF-1.7 GPSLatitude".utf8)
        let document = try await clean(pdf).data
        XCTAssertEqual(document, pdf)
    }

    func testPNGAndAnimatedPNG() async throws {
        let still = file("public.png", [kCGImagePropertyGPSDictionary: gps, kCGImagePropertyOrientation: 3])
        XCTAssertNotNil(properties(still)[kCGImagePropertyGPSDictionary])
        let cleaned = try await clean(still).data
        assertNoPlace(cleaned)
        XCTAssertEqual(properties(cleaned)[kCGImagePropertyOrientation] as? Int, 3)
        XCTAssertEqual(pixels(cleaned), pixels(still))

        let delay: [CFString: Any] = [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGDelayTime: 0.2]]
        let moving = file("public.png", [kCGImagePropertyGPSDictionary: gps], frames: [delay, delay, delay])
        XCTAssertEqual(frames(moving), 3)
        XCTAssertNotNil(properties(moving)[kCGImagePropertyGPSDictionary])
        let result = try await clean(moving).data
        assertNoPlace(result)
        XCTAssertEqual(frames(result), 3)
        XCTAssertEqual(pixels(result, frame: 2), pixels(moving, frame: 2))
    }

    func testAnimatedGIFKeepsItsFrames() async throws {
        let delay: [CFString: Any] = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.2]]
        let plain = file("com.compuserve.gif", [:], frames: [delay, delay, delay],
                         whole: [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]])
        // XMP goes in raw, ended by a run of bytes that reads as sub-blocks.
        let xmp = "<x:xmpmeta><rdf:Description exif:GPSLatitude=\"31,13.8N\"/></x:xmpmeta>"
        let block = [0x21, 0xFF, 0x0B] + Array("XMP DataXMP".utf8) + Array(xmp.utf8)
            + [0x01] + (0...255).reversed().map { UInt8($0) } + [0x00]
        let original = Data(plain.dropLast()) + Data(block) + Data([0x3B])
        let cleaned = try await clean(original).data
        XCTAssertEqual(cleaned, plain)
        XCTAssertEqual(frames(cleaned), 3)
    }

    func testWebP() async throws {
        let still = [UInt8](Data(base64Encoded: "UklGRhoAAABXRUJQVlA4TA0AAAAvAAAAEAcQERGIiP4HAA==")!)
        let same = try await clean(Data(still)).data
        XCTAssertEqual(same, Data(still))

        func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
            Array(type.utf8) + [UInt8(body.count & 0xFF), UInt8(body.count >> 8), 0, 0] + body + (body.count & 1 == 1 ? [0] : [])
        }
        let xmp = Array("<x:xmpmeta photoshop:City=\"Shanghai\"/>".utf8)
        let body = Array("WEBP".utf8) + chunk("VP8X", [0x04, 0, 0, 0, 0, 0, 0, 0, 0, 0]) + still[12...] + chunk("XMP ", xmp)
        let original = Data(Array("RIFF".utf8) + [UInt8(body.count & 0xFF), UInt8(body.count >> 8), 0, 0] + body)
        XCTAssertEqual(frames(original), 1)
        let cleaned = try await clean(original).data
        XCTAssertNil(cleaned.range(of: Data("Shanghai".utf8)))
        XCTAssertEqual(cleaned[20], 0)
        XCTAssertEqual(pixels(cleaned), pixels(original))
    }

    func testHEICBecomesAJPEG() async throws {
        let original = file("public.heic", [kCGImagePropertyGPSDictionary: gps, kCGImagePropertyOrientation: 6])
        let result = try await clean(original, "IMG_1.HEIC", "image/heic")
        XCTAssertEqual(result.fileName, "IMG_1.jpg")
        XCTAssertEqual(result.mimeType, "image/jpeg")
        XCTAssertTrue(result.data.starts(with: [0xFF, 0xD8]))
        assertNoPlace(result.data)
        let after = properties(result.data)
        XCTAssertEqual(after[kCGImagePropertyOrientation] as? Int, 6)
        XCTAssertEqual(after[kCGImagePropertyPixelWidth] as? Int, 48)
        XCTAssertEqual(after[kCGImagePropertyProfileName] as? String, properties(original)[kCGImagePropertyProfileName] as? String)
    }

    /// Avatars, chat and composers: what goes over the wire.
    @MainActor
    func testEveryPictureUploadIsCleaned() async throws {
        let photo = file("public.jpeg", [kCGImagePropertyGPSDictionary: gps])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UploadRecorder.self]
        let client = DiscourseClient(
            baseURL: URL(string: "http://upload.test")!, auth: DiscourseAuth(), session: URLSession(configuration: configuration)
        )
        let clean = try await clean(photo).data
        _ = try await client.uploadUserImage(data: photo, fileName: "a.jpg", mimeType: "image/jpeg", type: "avatar")
        XCTAssertNotNil(UploadRecorder.body?.range(of: clean))
        XCTAssertNil(UploadRecorder.body?.range(of: photo))
        _ = try await client.uploadChatMedia(data: photo, fileName: "a.jpg", mimeType: "image/jpeg")
        XCTAssertNil(UploadRecorder.body?.range(of: photo))
        _ = try await client.uploadComposerMedia(data: photo, fileName: "a.jpg", mimeType: "image/jpeg")
        XCTAssertNil(UploadRecorder.body?.range(of: photo))
    }

    func testDamagedFileWithMetadataIsRefused() async throws {
        let good = file("public.jpeg", [kCGImagePropertyGPSDictionary: gps])
        var bad = good
        bad.replaceSubrange(2..<3, with: [0x00])
        bad.insert(0xFF, at: 2) // FF 00: not a marker with a sane length
        do {
            _ = try await clean(bad)
            XCTFail("uploaded a file it could not read")
        } catch is UploadPrivacyError {}
    }

    // MARK: Videos

    private func video(place: Bool, log: Bool = false) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        if place {
            let item = AVMutableMetadataItem()
            item.identifier = .quickTimeMetadataLocationISO6709
            item.dataType = kCMMetadataDataType_QuickTimeMetadataLocation_ISO6709 as String
            item.value = "+31.2304+121.4737/" as NSString
            let user = AVMutableMetadataItem()
            user.identifier = .quickTimeUserDataLocationISO6709
            user.value = "+31.2304+121.4737/" as NSString
            writer.metadata = [item, user]
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        var logger: AVAssetWriterInputMetadataAdaptor?
        if log {
            var format: CMFormatDescription?
            CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
                allocator: nil, metadataType: kCMMetadataFormatType_Boxed,
                metadataSpecifications: [[
                    kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier: AVMetadataIdentifier.quickTimeMetadataLocationISO6709.rawValue,
                    kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType: kCMMetadataDataType_QuickTimeMetadataLocation_ISO6709,
                ]] as CFArray, formatDescriptionOut: &format)
            let track = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: format)
            logger = AVAssetWriterInputMetadataAdaptor(assetWriterInput: track)
            writer.add(track)
        }
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<10 {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(adaptor.append(buffer!, withPresentationTime: CMTime(value: Int64(frame), timescale: 10)))
        }
        input.markAsFinished()
        if let logger {
            let item = AVMutableMetadataItem()
            item.identifier = .quickTimeMetadataLocationISO6709
            item.dataType = kCMMetadataDataType_QuickTimeMetadataLocation_ISO6709 as String
            item.value = "+31.2304+121.4737/" as NSString
            XCTAssertTrue(logger.append(AVTimedMetadataGroup(
                items: [item], timeRange: CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1)))))
            logger.assetWriterInput.markAsFinished()
        }
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    private func assertPlays(_ url: URL, line: UInt = #line) async throws {
        let asset = AVURLAsset(url: url)
        let metadata = try await asset.load(.metadata)
        XCTAssertFalse(metadata.contains { ($0.identifier?.rawValue ?? "").lowercased().contains("location") }, line: line)
        let track = try await asset.loadTracks(withMediaType: .video)[0]
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        XCTAssertTrue(reader.startReading(), line: line)
        var count = 0
        while let sample = output.copyNextSampleBuffer() { count += CMSampleBufferGetNumSamples(sample) }
        XCTAssertEqual(count, 10, line: line)
        XCTAssertEqual(reader.status, .completed, line: line)
    }

    func testVideoLosesThePlaceInPlace() async throws {
        let url = try await video(place: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let before = try Data(contentsOf: url)
        XCTAssertNotNil(before.range(of: Data("+31.2304".utf8)))
        let result = try await UploadPrivacy.cleanVideo(at: url)
        let cleaned = try XCTUnwrap(result)
        defer { try? FileManager.default.removeItem(at: cleaned) }
        let after = try Data(contentsOf: cleaned)
        XCTAssertEqual(after.count, before.count)
        XCTAssertNil(after.range(of: Data("+31.2304".utf8)))
        XCTAssertEqual(try Data(contentsOf: url), before)
        try await assertPlays(cleaned)
    }

    func testVideoWithALogOfPlaces() async throws {
        let url = try await video(place: false, log: true)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNotNil(try Data(contentsOf: url).range(of: Data("+31.2304".utf8)))
        let result = try await UploadPrivacy.cleanVideo(at: url)
        let cleaned = try XCTUnwrap(result)
        defer { try? FileManager.default.removeItem(at: cleaned) }
        XCTAssertNil(try Data(contentsOf: cleaned).range(of: Data("+31.2304".utf8)))
        try await assertPlays(cleaned)
    }

    func testVideoWithoutAPlaceGoesUpAsItIs() async throws {
        let url = try await video(place: false)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try await UploadPrivacy.cleanVideo(at: url)
        XCTAssertNil(result)
    }

    func testMatroskaTag() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mkv")
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = Data([0x1A, 0x45, 0xDF, 0xA3]) + Data(repeating: 1, count: 5000)
            + Data("LOCATION".utf8) + Data([0x44, 0x87, 0x92]) + Data("+31.2304+121.4737/".utf8) + Data([9, 9])
        try bytes.write(to: url)
        let result = try await UploadPrivacy.cleanVideo(at: url)
        let cleaned = try XCTUnwrap(result)
        defer { try? FileManager.default.removeItem(at: cleaned) }
        let after = try Data(contentsOf: cleaned)
        XCTAssertEqual(after.count, bytes.count)
        XCTAssertNil(after.range(of: Data("31.23".utf8)))
        XCTAssertNotNil(after.range(of: Data("LOCATION".utf8)))
    }
}
#endif
