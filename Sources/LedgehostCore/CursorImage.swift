import Foundation
import StreamProtocol

/// The daemon-side model of one `csr` line from `xquery pointer` —
/// the X cursor image that becomes a kind-14 CursorShapeBlob. The
/// line carries the premultiplied ARGB pixels as base64; PNG encoding
/// (PNGWriter) and the wire blob (StreamProtocol.CursorShapeBlob) are
/// built from it by the tracker.
public struct CursorImage {
    /// XFixes cursor serial — reported for observability; dedup uses
    /// the signature below so identical re-sets never resend.
    public let serial: UInt64
    public let xhot: Int
    public let yhot: Int
    public let width: Int
    public let height: Int
    /// Premultiplied pixels, packed little-endian 0xAARRGGBB (B,G,R,A
    /// byte order) — width*height*4 bytes exactly.
    public let argb: Data

    /// Parse one "csr <serial> <xhot> <yhot> <w> <h> <base64>" line.
    /// Anything malformed or oversized returns nil — the tracker logs
    /// and drops it rather than letting a bad record through.
    public init?(line: String) {
        guard line.count <= IPCLimits.cursorLineMax else { return nil }
        let f = line.split(separator: " ")
        guard f.count == 7, f[0] == "csr",
              let serial = UInt64(f[1]),
              let xh = Int(f[2]), let yh = Int(f[3]),
              let w = Int(f[4]), let h = Int(f[5]),
              w >= 1, h >= 1, w <= IPCLimits.cursorMaxSide, h <= IPCLimits.cursorMaxSide,
              let argb = Data(base64Encoded: String(f[6])),
              argb.count == w * h * 4
        else { return nil }
        self.serial = serial
        self.xhot = xh; self.yhot = yh
        self.width = w; self.height = h
        self.argb = argb
    }

    /// What "same cursor" means for dedup: geometry plus the pixel
    /// content (FNV-1a, matching xquery's helper-side dedup key).
    public var signature: Signature {
        var hash: UInt64 = 1469598103934665603
        for byte in argb {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return Signature(width: width, height: height,
                         xhot: xhot, yhot: yhot, pixelsHash: hash)
    }

    public struct Signature: Equatable {
        let width: Int, height: Int, xhot: Int, yhot: Int
        let pixelsHash: UInt64
    }

    /// The kind-14 payload: X pixel size as the point size and the
    /// XFixes hotspot unmodified — cursors are 1x assets, so no
    /// scaling is applied (CursorShapeBlob contract is points; a
    /// 1:1 pixel-to-point mapping is the honest one).
    public func shapeBlob() -> Data {
        let png = PNGWriter.cursorImage(width: width, height: height, argb: argb)
        return CursorShapeBlob.encode(
            hotspot: CGPoint(x: xhot, y: yhot),
            size: CGSize(width: width, height: height),
            png: png)
    }
}

/// Send-on-change gate: the first image always passes, and afterwards
/// only signatures that differ from the last accepted one.
public struct CursorDeduper {
    private var last: CursorImage.Signature?
    public init() {}
    public mutating func shouldSend(_ signature: CursorImage.Signature) -> Bool {
        guard signature != last else { return false }
        last = signature
        return true
    }
}
