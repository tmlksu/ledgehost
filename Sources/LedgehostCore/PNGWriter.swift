import Foundation

/// Minimal PNG writer for the cursor-shape path (kind 14). A cursor
/// image is a few tens of KB at most, so the IDAT zlib stream uses
/// *stored* (uncompressed) deflate blocks — still a fully valid PNG
/// every decoder accepts — instead of pulling in a compression
/// dependency for a libpng route. Output bytes are deterministic,
/// which also makes dedup fingerprints stable.
public enum PNGWriter {
    /// Wrap straight (non-premultiplied) 8-bit RGBA pixels in a PNG.
    /// `rgba` must be exactly width*height*4 bytes.
    public static func rgba(width: Int, height: Int, pixels rgba: Data) -> Data {
        var raw = Data(capacity: (width * 4 + 1) * height)
        for row in 0..<height {
            raw.append(0)    // filter type None
            let begin = rgba.startIndex + row * width * 4
            raw.append(rgba[begin..<(begin + width * 4)])
        }
        var png = Data(capacity: raw.count + 128)
        png.append(contentsOf: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        var ihdr = Data(capacity: 13)
        ihdr.appendBE(UInt32(width))
        ihdr.appendBE(UInt32(height))
        ihdr.append(contentsOf: [8, 6, 0, 0, 0])   // 8-bit RGBA, no interlace
        png.append(chunk: "IHDR", ihdr)
        png.append(chunk: "IDAT", zlibStored(raw))
        png.append(chunk: "IEND", Data())
        return png
    }

    /// XFixes cursor pixels (premultiplied 0xAARRGGBB words) → straight
    /// RGBA PNG. Transparent pixels become 0,0,0,0; translucent colors
    /// are un-premultiplied and clamped.
    public static func cursorImage(width: Int, height: Int, argb: Data) -> Data {
        var rgba = Data(capacity: argb.count)
        for i in stride(from: argb.startIndex, to: argb.endIndex, by: 4) {
            let b = argb[i + 0]                      // little-endian word layout
            let g = argb[i + 1]
            let r = argb[i + 2]
            let a = argb[i + 3]
            if a == 0 {
                rgba.append(contentsOf: [0, 0, 0, 0])
            } else {
                func unpremul(_ c: UInt8) -> UInt8 {
                    UInt8(min(255, (Int(c) * 255 + Int(a) / 2) / Int(a)))
                }
                rgba.append(contentsOf: [unpremul(r), unpremul(g), unpremul(b), a])
            }
        }
        return PNGWriter.rgba(width: width, height: height, pixels: rgba)
    }

    /// zlib stream of stored deflate blocks: header 0x78 0x01, then
    /// ≤65535-byte chunks each preceded by final-flag + LEN/NLEN, and
    /// the Adler-32 of the payload.
    static func zlibStored(_ data: Data) -> Data {
        var out = Data(capacity: data.count + 16 + data.count / 65535 * 5)
        out.append(contentsOf: [0x78, 0x01])
        var i = data.startIndex
        while i < data.endIndex {
            let n = min(65535, data.endIndex - i)
            out.append(i + n == data.endIndex ? 1 : 0)
            let len = UInt16(n)
            out.append(UInt8(len & 0xFF)); out.append(UInt8(len >> 8))
            out.append(UInt8(~len & 0xFF)); out.append(UInt8(~len >> 8))
            out.append(data[i..<(i + n)])
            i += n
        }
        out.appendBE(adler32(data))
        return out
    }

    private static func adler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in data {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        return (b << 16) | a
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }

    private static let table: [UInt32] = (0..<256).map { n in
        var c = UInt32(n)
        for _ in 0..<8 { c = (c & 1 != 0) ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }
}

private extension Data {
    /// `<4-byte BE length><type><data><crc32(type+data)>`.
    mutating func append(chunk type: String, _ payload: Data) {
        appendBE(UInt32(payload.count))
        let typeBytes = Data(type.utf8)
        append(typeBytes)
        append(payload)
        var crcInput = typeBytes
        crcInput.append(payload)
        appendBE(PNGWriter.crc32(crcInput))
    }
}
