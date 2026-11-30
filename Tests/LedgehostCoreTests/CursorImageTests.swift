import XCTest
import Foundation
@testable import LedgehostCore
import StreamProtocol

// Cursor-shape path tests (kind 14): the PNG writer's structural
// validity, ARGB unpremultiply, csr-line parsing, signature dedup,
// and the vendored CursorShapeBlob round-trip.

final class PNGWriterTests: XCTestCase {

    /// Fully decode what rgba() emits: signature, chunk table with
    /// verified CRCs, the stored-deflate zlib stream, and the raw
    /// scanlines back to the input pixels.
    private func decodePNGRaw(_ png: Data) -> (w: Int, h: Int, raw: Data)? {
        let sig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard png.count > 8, png[0..<8].elementsEqual(sig) else { return nil }
        var i = 8
        var w = 0, h = 0
        var idat = Data()
        while i + 8 <= png.count {
            let len = Int(png.readBE(UInt32.self, at: i))
            let type = png.subdata(in: (i + 4)..<(i + 8))
            let body = png.subdata(in: (i + 8)..<(i + 8 + len))
            let crc = png.readBE(UInt32.self, at: i + 8 + len)
            var crcIn = type
            crcIn.append(body)
            guard PNGWriter.crc32(crcIn) == crc else { return nil }
            switch String(decoding: type, as: UTF8.self) {
            case "IHDR":
                w = Int(body.readBE(UInt32.self, at: body.startIndex))
                h = Int(body.readBE(UInt32.self, at: body.startIndex + 4))
            case "IDAT": idat.append(body)
            case "IEND": break
            default: break
            }
            i += 12 + len
        }
        // zlib stored blocks: 0x78 0x01, then (flag, LEN, NLEN, bytes).
        guard idat.count > 6, idat[idat.startIndex] == 0x78,
              idat[idat.startIndex + 1] == 0x01 else { return nil }
        var raw = Data()
        var j = idat.startIndex + 2
        var last = false
        while !last, j + 5 <= idat.endIndex {
            last = idat[j] == 1
            let len = Int(idat[j + 1]) | Int(idat[j + 2]) << 8
            let nlen = Int(idat[j + 3]) | Int(idat[j + 4]) << 8
            guard len ^ nlen == 0xFFFF, j + 5 + len <= idat.endIndex else { return nil }
            raw.append(idat[(j + 5)..<(j + 5 + len)])
            j += 5 + len
        }
        // Adler-32 of raw sits in the last 4 bytes of the zlib stream.
        guard j + 4 == idat.endIndex else { return nil }
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in raw { a = (a + UInt32(byte)) % 65521; b = (b + a) % 65521 }
        guard idat.readBE(UInt32.self, at: j) == (b << 16) | a else { return nil }
        return (w, h, raw)
    }

    func testPNGStructureRoundTrips() {
        // 3x2 RGBA: recognizable pixels.
        var rgba = Data()
        for i in 0..<6 { rgba.append(contentsOf: [UInt8(i * 40), 10, 200, UInt8(255 - i)]) }
        let png = PNGWriter.rgba(width: 3, height: 2, pixels: rgba)
        guard let decoded = decodePNGRaw(png) else {
            return XCTFail("PNG did not structurally decode")
        }
        XCTAssertEqual(decoded.w, 3)
        XCTAssertEqual(decoded.h, 2)
        // Raw = filter byte 0 per row + that row's RGBA.
        var expect = Data()
        for row in 0..<2 {
            expect.append(0)
            expect.append(rgba[(row * 12)..<(row * 12 + 12)])
        }
        XCTAssertEqual(decoded.raw, expect)
    }

    func testCursorImageUnpremultiplies() {
        // premultiplied ARGB word 0x80FF0000 (half-alpha red) →
        // straight RGBA 255,0,0,128; transparent pixel → all zeros.
        let argb = Data([0x00, 0x00, 0xFF, 0x80,   // B,G,R,A LE
                         0x00, 0x00, 0x00, 0x00])
        let png = PNGWriter.cursorImage(width: 2, height: 1, argb: argb)
        guard let decoded = decodePNGRaw(png) else {
            return XCTFail("PNG did not structurally decode")
        }
        XCTAssertEqual(Array(decoded.raw), [0, 255, 0, 0, 128, 0, 0, 0, 0])
    }
}

final class CursorImageTests: XCTestCase {
    private func csrLine(serial: UInt64 = 7, xh: Int = 1, yh: Int = 2,
                         w: Int = 2, h: Int = 1, argb: Data) -> String {
        "csr \(serial) \(xh) \(yh) \(w) \(h) \(argb.base64EncodedString())"
    }

    func testParsesWellFormedLine() {
        let argb = Data([0, 0, 255, 255, 0, 0, 0, 255])
        let img = CursorImage(line: csrLine(argb: argb))
        XCTAssertNotNil(img)
        XCTAssertEqual(img?.serial, 7)
        XCTAssertEqual(img?.xhot, 1)
        XCTAssertEqual(img?.yhot, 2)
        XCTAssertEqual(img?.width, 2)
        XCTAssertEqual(img?.height, 1)
        XCTAssertEqual(img?.argb, argb)
    }

    func testRejectsMalformedLines() {
        XCTAssertNil(CursorImage(line: "csr 1 0 0 2 1 notBase64!!"))
        XCTAssertNil(CursorImage(line: "csr 1 0 0 2 1 \(Data([0,0,0]).base64EncodedString())"))
        XCTAssertNil(CursorImage(line: csrLine(w: 513, argb: Data(repeating: 0, count: 4))))
        XCTAssertNil(CursorImage(line: "ptr 1 2"))
        XCTAssertNil(CursorImage(line: "csr 1 0 0 0 1 AAAA"))
        XCTAssertNil(CursorImage(line: String(repeating: "x", count: IPCLimits.cursorLineMax + 10)))
    }

    func testSignatureDedupsByContent() {
        var gate = CursorDeduper()
        let a = CursorImage(line: csrLine(argb: Data([0, 0, 255, 255, 1, 1, 1, 1])))!
        let same = CursorImage(line: csrLine(serial: 99, argb: Data([0, 0, 255, 255, 1, 1, 1, 1])))!
        let other = CursorImage(line: csrLine(argb: Data([9, 9, 9, 9, 1, 1, 1, 1])))!
        XCTAssertTrue(gate.shouldSend(a.signature))
        // Same pixels + geometry, different serial: suppressed.
        XCTAssertFalse(gate.shouldSend(same.signature))
        // One changed byte: sent.
        XCTAssertTrue(gate.shouldSend(other.signature))
        // Back to the first image: sent again (change detected).
        XCTAssertTrue(gate.shouldSend(a.signature))
    }

    func testShapeBlobRoundTripsThroughVendoredCodec() {
        let argb = Data([0, 0, 255, 255, 0, 0, 0, 255])
        let img = CursorImage(line: csrLine(xh: 3, yh: 5, argb: argb))!
        let blob = img.shapeBlob()
        guard let (hotspot, size, png) = CursorShapeBlob.decode(blob) else {
            return XCTFail("vendored decode failed")
        }
        XCTAssertEqual(hotspot, CGPoint(x: 3, y: 5))
        XCTAssertEqual(size, CGSize(width: 2, height: 1))
        XCTAssertGreaterThan(png.count, 16)
        let sig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        XCTAssertTrue(png[0..<8].elementsEqual(sig))
    }
}
