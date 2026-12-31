//
//  RecordSessionViewController.swift
//  Stray Scanner, modified as "AVF Depth" (from 3d_exporter)
//
//  Created by Kenneth Blomqvist on 11/28/20.
//  Copyright © 2020 Stray Robots. All rights reserved.
//
//  AVF Depth: every press of the record button takes a burst of photos (Settings: 1, 3, 5 or 9)
//  with AVFoundation's LiDAR camera (builtInLiDARDepthCamera) and saves one capture:
//    Documents/captures/<id>.jpg        720x720 photo cut from the first photo of the burst
//    Documents/captures/<id>_depth.zip  depth bundle, format "dshp-depth-bundle" v1
//                                       (capture_api "AVFoundation"), which also holds a copy of
//                                       <id>.jpg: raw Float32 photo depth in metres (768x576,
//                                       unfiltered by default) of every photo of the burst, and
//                                       intrinsics scaled to the photo. No confidence, no poses.
//  By default the files are visible in the Files app under On My iPhone > AVF Depth > captures.
//  Settings (gear on the home screen) can point captures to another folder once (On My iPhone or
//  iCloud Drive; iOS greys out OneDrive and other third-party providers for folder picking);
//  every capture after that is saved only there (see CaptureStorage).
//

import Foundation
import UIKit
import Metal
import AVFoundation
import CoreMedia
import CoreVideo
import ImageIO
import CoreGraphics
import simd

let FpsDividers: [Int] = [1, 2, 4, 12, 60]
let AvailableFpsSettings: [Int] = FpsDividers.map { Int(60 / $0) }
let FpsUserDefaultsKey: String = "FPS"

class MetalView : UIView {
    override class var layerClass: AnyClass {
        get {
            return CAMetalLayer.self
        }
    }
    override var layer: CAMetalLayer {
        return super.layer as! CAMetalLayer
    }
}

// BEGIN depth-bundle-core
// Uses only Foundation, simd, CoreVideo, ImageIO and CoreGraphics: the build workflow compiles and
// tests this block on its own on macOS before building the app.

struct DepthBundleError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct DepthBundleFrame {
    var depth: Data            // Float32 metres, rows * cols, row-major, row padding removed
    var confidence: Data?      // UInt8 0/1/2, rows * cols, or nil
    var rows: Int
    var cols: Int
    var timestamp: Double
    var intrinsics: [[Double]]     // rows of the 3x3 matrix, pixels of the captured image
    var cameraToWorld: [[Double]]  // rows of the camera-to-world pose (ARKit axes); noPose when unknown
    var trackingState: String?     // nil when the capture API does not track the camera

    /// Pose of a frame from a capture API without camera tracking; written to meta.json as null.
    static let noPose: [[Double]] = Array(repeating: Array(repeating: Double.nan, count: 4), count: 4)
}

/// Which API produced the frames; written to meta.json.
struct CaptureSource {
    var captureAPI = "ARKit"
    var depthSource = "sceneDepth"
    var photoSource = "capturedImage"
}
/// Photo = captured image rotated 90 degrees clockwise to portrait, centre-cropped to a square,
/// resized to outSize. photoFromSource maps a source pixel centre to a photo pixel centre
/// (pixel (0, 0) is the centre of the top-left pixel), as in the spec, section 5.3.
struct PhotoGeometry {
    let sourceRows: Int
    let sourceCols: Int
    let outSize: Int
    let s: Double
    let a: Double
    let b: Double

    init(sourceRows: Int, sourceCols: Int, outSize: Int) {
        self.sourceRows = sourceRows
        self.sourceCols = sourceCols
        self.outSize = outSize
        let h = Double(sourceRows), w = Double(sourceCols)
        let crop = (w - h) / 2
        s = Double(outSize) / h
        a = s * (h - 1) + (s - 1) / 2
        b = -s * crop + (s - 1) / 2
    }

    // x_photo = a - s * y_src, y_photo = s * x_src + b
    var photoFromSource: [[Double]] { [[0, -s, a], [s, 0, b], [0, 0, 1]] }

    @inline(__always) func sourcePoint(_ u: Double, _ v: Double) -> (x: Double, y: Double) {
        ((v - b) / s, (a - u) / s)
    }
}

/// Minimal zip writer, entries stored without compression (any zip reader accepts it).
struct StoredZip {
    private var body = Data()
    private var central = Data()
    private var entries: UInt16 = 0
    private let dosTime: UInt16
    private let dosDate: UInt16

    init(date: Date = Date()) {
        let c = Calendar(identifier: .gregorian).dateComponents(in: TimeZone.current, from: date)
        // Split into typed steps: the one-line form times out the type checker on slower Macs.
        let year: Int = min(max((c.year ?? 1980) - 1980, 0), 127)
        let month: Int = c.month ?? 1, day: Int = c.day ?? 1
        let hour: Int = c.hour ?? 0, minute: Int = c.minute ?? 0, second: Int = c.second ?? 0
        let datePart: Int = (year << 9) | (month << 5) | day
        let timePart: Int = (hour << 11) | (minute << 5) | (second / 2)
        dosDate = UInt16(datePart)
        dosTime = UInt16(timePart)
    }

    private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1) }
        return c
    }

    static func crc32(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFFFFFF
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            for byte in buf { c = crcTable[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8) }
        }
        return c ^ 0xFFFFFFFF
    }

    private static func le16(_ d: inout Data, _ v: UInt16) {
        d.append(UInt8(v & 0xFF)); d.append(UInt8(v >> 8))
    }

    private static func le32(_ d: inout Data, _ v: UInt32) {
        for shift in [0, 8, 16, 24] as [UInt32] { d.append(UInt8((v >> shift) & 0xFF)) }
    }

    mutating func add(_ name: String, _ data: Data) {
        let nameBytes = Data(name.utf8)
        let crc = StoredZip.crc32(data)
        let size = UInt32(data.count)
        let offset = UInt32(body.count)

        var local = Data()
        StoredZip.le32(&local, 0x04034b50)
        StoredZip.le16(&local, 20)          // version needed
        StoredZip.le16(&local, 0)           // flags
        StoredZip.le16(&local, 0)           // method: stored
        StoredZip.le16(&local, dosTime)
        StoredZip.le16(&local, dosDate)
        StoredZip.le32(&local, crc)
        StoredZip.le32(&local, size)
        StoredZip.le32(&local, size)
        StoredZip.le16(&local, UInt16(nameBytes.count))
        StoredZip.le16(&local, 0)           // extra length
        local.append(nameBytes)
        body.append(local)
        body.append(data)

        var entry = Data()
        StoredZip.le32(&entry, 0x02014b50)
        StoredZip.le16(&entry, 20)          // version made by
        StoredZip.le16(&entry, 20)          // version needed
        StoredZip.le16(&entry, 0)
        StoredZip.le16(&entry, 0)
        StoredZip.le16(&entry, dosTime)
        StoredZip.le16(&entry, dosDate)
        StoredZip.le32(&entry, crc)
        StoredZip.le32(&entry, size)
        StoredZip.le32(&entry, size)
        StoredZip.le16(&entry, UInt16(nameBytes.count))
        StoredZip.le16(&entry, 0)           // extra length
        StoredZip.le16(&entry, 0)           // comment length
        StoredZip.le16(&entry, 0)           // disk number
        StoredZip.le16(&entry, 0)           // internal attributes
        StoredZip.le32(&entry, 0)           // external attributes
        StoredZip.le32(&entry, offset)
        entry.append(nameBytes)
        central.append(entry)
        entries += 1
    }

    func finished() -> Data {
        var out = body
        out.append(central)
        StoredZip.le32(&out, 0x06054b50)
        StoredZip.le16(&out, 0)
        StoredZip.le16(&out, 0)
        StoredZip.le16(&out, entries)
        StoredZip.le16(&out, entries)
        StoredZip.le32(&out, UInt32(central.count))
        StoredZip.le32(&out, UInt32(body.count))
        StoredZip.le16(&out, 0)
        return out
    }
}

enum DepthBundleWriter {
    /// Wraps packed row-major bytes in a NumPy .npy v1.0 container.
    /// descr: "<f4" for Float32 depth, "|u1" for UInt8 confidence.
    static func npy(_ body: Data, descr: String, rows: Int, cols: Int) -> Data {
        var header = "{'descr': '\(descr)', 'fortran_order': False, 'shape': (\(rows), \(cols)), }"
        let unpadded = 10 + header.utf8.count + 1
        header += String(repeating: " ", count: (64 - unpadded % 64) % 64) + "\n"
        var out = Data([0x93, 0x4E, 0x55, 0x4D, 0x50, 0x59, 0x01, 0x00])
        let len = UInt16(header.utf8.count)
        out.append(contentsOf: [UInt8(len & 0xFF), UInt8(len >> 8)])
        out.append(Data(header.utf8))
        out.append(body)
        return out
    }

    // simd matrices are column-major: m[column][row].
    static func matrixRows(_ m: simd_float3x3) -> [[Double]] {
        (0..<3).map { r in (0..<3).map { c in Double(m[c][r]) } }
    }

    static func matrixRows(_ m: simd_float4x4) -> [[Double]] {
        (0..<4).map { r in (0..<4).map { c in Double(m[c][r]) } }
    }

    private static func allFinite(_ m: [[Double]]) -> Bool {
        m.allSatisfy { $0.allSatisfy { $0.isFinite } }
    }

    // JSONSerialization raises an Objective-C exception on NaN, so non-finite values become null.
    private static func number(_ v: Double) -> Any { v.isFinite ? v : NSNull() }

    private static func matrixOrNull(_ m: [[Double]]) -> Any { allFinite(m) ? m : NSNull() }

    /// Intrinsics given for an image of `reference` pixels, rescaled to an image of `size` pixels
    /// with the pipeline's pixel-centre convention. Refuses images of a different aspect ratio.
    static func scaleIntrinsics(_ k: [[Double]], reference: (cols: Int, rows: Int),
                                to size: (cols: Int, rows: Int)) throws -> [[Double]] {
        guard k.count == 3, k.allSatisfy({ $0.count == 3 }), reference.cols > 0, reference.rows > 0 else {
            throw DepthBundleError("intrinsics are not a 3x3 matrix for a known image size")
        }
        let sx: Double = Double(size.cols) / Double(reference.cols)
        let sy: Double = Double(size.rows) / Double(reference.rows)
        guard abs(sx / sy - 1) <= 0.01 else {
            throw DepthBundleError("intrinsics are for \(reference.cols)x\(reference.rows), the photo is \(size.cols)x\(size.rows)")
        }
        let fx: Double = k[0][0] * sx
        let skew: Double = k[0][1] * sx
        let fy: Double = k[1][1] * sy
        let cx: Double = (k[0][2] + 0.5) * sx - 0.5
        let cy: Double = (k[1][2] + 0.5) * sy - 0.5
        return [[fx, skew, cx], [0, fy, cy], [0, 0, 1]]
    }

    /// Median depth, share of high-confidence pixels (nil without confidence) and share of valid
    /// (finite, positive) depth pixels in the centre 50% of a frame.
    static func centreStats(_ f: DepthBundleFrame) -> (distanceM: Double?, highConfidence: Double?, validShare: Double?) {
        var depths: [Float] = []
        var high = 0, total = 0, sampled = 0
        f.depth.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let d = raw.bindMemory(to: Float.self)
            for y in stride(from: f.rows / 4, to: 3 * f.rows / 4, by: 2) {
                for x in stride(from: f.cols / 4, to: 3 * f.cols / 4, by: 2) {
                    sampled += 1
                    let v = d[y * f.cols + x]
                    if v.isFinite && v > 0 { depths.append(v) }
                }
            }
        }
        if let conf = f.confidence {
            conf.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                for y in stride(from: f.rows / 4, to: 3 * f.rows / 4, by: 2) {
                    for x in stride(from: f.cols / 4, to: 3 * f.cols / 4, by: 2) {
                        total += 1
                        if raw[y * f.cols + x] == 2 { high += 1 }
                    }
                }
            }
        }
        depths.sort()
        let median: Double? = depths.isEmpty ? nil : Double(depths[depths.count / 2])
        let share: Double? = total == 0 ? nil : Double(high) / Double(total)
        let valid: Double? = sampled == 0 ? nil : Double(depths.count) / Double(sampled)
        return (median, share, valid)
    }

    /// Largest camera movement and rotation of any frame relative to the photo frame.
    static func burstMotion(_ frames: [DepthBundleFrame], reference: Int) -> (translationMM: Double, rotationDeg: Double)? {
        let ref = frames[reference].cameraToWorld
        guard allFinite(ref) else { return nil }
        var maxT = 0.0, maxR = 0.0
        for f in frames {
            let m = f.cameraToWorld
            guard allFinite(m) else { return nil }
            let dx = m[0][3] - ref[0][3], dy = m[1][3] - ref[1][3], dz = m[2][3] - ref[2][3]
            maxT = max(maxT, (dx * dx + dy * dy + dz * dz).squareRoot() * 1000)
            var trace = 0.0
            for i in 0..<3 { for j in 0..<3 { trace += ref[i][j] * m[i][j] } }
            let cosAngle = min(max((trace - 1) / 2, -1), 1)
            maxR = max(maxR, acos(cosAngle) * 180 / Double.pi)
        }
        return (maxT, maxR)
    }

    static func makeMeta(frames: [DepthBundleFrame], photoIndex: Int, geometry g: PhotoGeometry,
                         device: [String: Any], extra: [String: Any], created: Date,
                         source: CaptureSource = CaptureSource()) -> [String: Any] {
        var framesMeta: [[String: Any]] = []
        for (i, f) in frames.enumerated() {
            let name = String(format: "%03d", i)
            let tracking: Any
            if let state = f.trackingState { tracking = state } else { tracking = NSNull() }
            framesMeta.append([
                "index": i,
                "depth": "depth/\(name).npy",
                "confidence": f.confidence == nil ? NSNull() as Any : "confidence/\(name).npy" as Any,
                "timestamp": number(f.timestamp),
                "intrinsics": f.intrinsics,
                "camera_to_world": matrixOrNull(f.cameraToWorld),
                "tracking_state": tracking,
            ])
        }
        let pf = frames[photoIndex]
        let photo: [String: Any] = [
            "size": [g.outSize, g.outSize],
            "source": source.photoSource,
            "source_image_size": [g.sourceRows, g.sourceCols],
            "frame_index": photoIndex,
            "timestamp": number(pf.timestamp),
            "intrinsics": pf.intrinsics,
            "camera_to_world": matrixOrNull(pf.cameraToWorld),
            "photo_from_source": g.photoFromSource,
            "exif_orientation": 1,
        ]
        var guidance: [String: Any] = [:]
        let stats = centreStats(pf)
        if let d = stats.distanceM { guidance["distance_m"] = d }
        if let c = stats.highConfidence { guidance["high_confidence_share"] = c }
        if let v = stats.validShare { guidance["valid_depth_share"] = v }
        if let motion = burstMotion(frames, reference: photoIndex) {
            guidance["burst_max_translation_mm"] = motion.translationMM
            guidance["burst_max_rotation_deg"] = motion.rotationDeg
        }
        if frames.allSatisfy({ $0.trackingState != nil }) {
            guidance["all_tracking_normal"] = frames.allSatisfy { $0.trackingState == "normal" }
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var meta: [String: Any] = [
            "format": "dshp-depth-bundle",
            "version": 1,
            "created_utc": iso.string(from: created),
            "device": device,
            "capture_api": source.captureAPI,
            "depth_source": source.depthSource,
            "depth_units": "m",
            "depth_quantization_m": 0,
            "depth_size": [pf.rows, pf.cols],
            "capture_image_size": [g.sourceRows, g.sourceCols],
            "photo": photo,
            "frames": framesMeta,
            "guidance": guidance,
        ]
        for (k, v) in extra where meta[k] == nil { meta[k] = v }
        return meta
    }

    /// The depth bundle zip: meta.json, depth/NNN.npy, confidence/NNN.npy, and the photo when given
    /// (stored at the root under its own name, so one file carries the whole capture).
    static func makeBundle(frames: [DepthBundleFrame], photoIndex: Int, geometry g: PhotoGeometry,
                           device: [String: Any], extra: [String: Any] = [:], created: Date = Date(),
                           source: CaptureSource = CaptureSource(),
                           photo: (name: String, jpeg: Data)? = nil) throws -> Data {
        guard !frames.isEmpty, frames.indices.contains(photoIndex) else {
            throw DepthBundleError("no frames to write")
        }
        let rows = frames[0].rows, cols = frames[0].cols
        for f in frames {
            guard f.rows == rows, f.cols == cols, f.depth.count == rows * cols * 4 else {
                throw DepthBundleError("depth frames differ in size")
            }
            if let c = f.confidence, c.count != rows * cols {
                throw DepthBundleError("confidence map size does not match depth")
            }
        }
        var extra = extra
        if let photo {
            extra["photo_file"] = photo.name
            extra["photo_in_bundle"] = true
        }
        let meta = makeMeta(frames: frames, photoIndex: photoIndex, geometry: g,
                            device: device, extra: extra, created: created, source: source)
        guard JSONSerialization.isValidJSONObject(meta) else { throw DepthBundleError("meta.json is not valid JSON") }
        let json = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])

        var zip = StoredZip(date: created)
        zip.add("meta.json", json)
        if let photo { zip.add(photo.name, photo.jpeg) }
        for (i, f) in frames.enumerated() {
            let name = String(format: "%03d", i)
            zip.add("depth/\(name).npy", npy(f.depth, descr: "<f4", rows: rows, cols: cols))
            if let c = f.confidence {
                zip.add("confidence/\(name).npy", npy(c, descr: "|u1", rows: rows, cols: cols))
            }
        }
        return zip.finished()
    }

    /// RGBA8 photo (outSize x outSize) from the bi-planar YCbCr captured image, sampled with the
    /// inverse of photoFromSource so the pixels match the matrix written to meta.json.
    /// When the source is more than twice the photo's resolution (s < 0.5), each photo pixel
    /// averages sub x sub bilinear samples spread over its area, so fine detail does not alias.
    /// At s >= 0.5 there is one sample at the pixel centre.
    static func renderPhoto(luma: Data, chroma: Data, chromaCols: Int, geometry g: PhotoGeometry,
                            videoRange: Bool) -> Data {
        let n = g.outSize, w = g.sourceCols, h = g.sourceRows
        let sub: Int = max(1, Int((0.5 / g.s).rounded(.up)))
        let offsets: [Double] = (0..<sub).map { (Double($0) + 0.5) / Double(sub) - 0.5 }
        let weight: Float = 1 / Float(sub * sub)
        let chromaStride = chromaCols * 2
        let chromaRows = max(chroma.count / max(chromaStride, 1), 1)
        var out = Data(count: n * n * 4)
        luma.withUnsafeBytes { (lp: UnsafeRawBufferPointer) in
            chroma.withUnsafeBytes { (cp: UnsafeRawBufferPointer) in
                out.withUnsafeMutableBytes { (op: UnsafeMutableRawBufferPointer) in
                    // BT.601 full range, as in Apple's ARKit sample shader.
                    func rgb(_ x: Int, _ y: Int) -> SIMD3<Float> {
                        let xi = min(max(x, 0), w - 1), yi = min(max(y, 0), h - 1)
                        var yy = Float(lp[yi * w + xi])
                        let ci = min(yi / 2, chromaRows - 1) * chromaStride + min(xi / 2, chromaCols - 1) * 2
                        var cb = Float(cp[ci]) - 128
                        var cr = Float(cp[ci + 1]) - 128
                        if videoRange {
                            yy = (yy - 16) * (255.0 / 219.0)
                            cb *= 255.0 / 224.0
                            cr *= 255.0 / 224.0
                        }
                        return SIMD3<Float>(yy + 1.402 * cr,
                                            yy - 0.344136 * cb - 0.714136 * cr,
                                            yy + 1.772 * cb)
                    }
                    func bilinear(_ px: Double, _ py: Double) -> SIMD3<Float> {
                        let x0 = Int(px.rounded(.down)), y0 = Int(py.rounded(.down))
                        let fx = Float(px - Double(x0)), fy = Float(py - Double(y0))
                        let top = rgb(x0, y0) * (1 - fx) + rgb(x0 + 1, y0) * fx
                        let bottom = rgb(x0, y0 + 1) * (1 - fx) + rgb(x0 + 1, y0 + 1) * fx
                        return top * (1 - fy) + bottom * fy
                    }
                    for v in 0..<n {
                        for u in 0..<n {
                            var c: SIMD3<Float>
                            if sub == 1 {
                                let p = g.sourcePoint(Double(u), Double(v))
                                c = bilinear(p.x, p.y)
                            } else {
                                c = SIMD3<Float>(0, 0, 0)
                                for dv in offsets {
                                    for du in offsets {
                                        let p = g.sourcePoint(Double(u) + du, Double(v) + dv)
                                        c += bilinear(p.x, p.y)
                                    }
                                }
                                c *= weight
                            }
                            let o = (v * n + u) * 4
                            op[o] = UInt8(min(max(c.x.rounded(), 0), 255))
                            op[o + 1] = UInt8(min(max(c.y.rounded(), 0), 255))
                            op[o + 2] = UInt8(min(max(c.z.rounded(), 0), 255))
                            op[o + 3] = 255
                        }
                    }
                }
            }
        }
        return out
    }

    /// JPEG with upright pixels and EXIF orientation 1.
    static func jpeg(rgba: Data, size n: Int, quality: Double = 0.95) -> Data? {
        guard let provider = CGDataProvider(data: rgba as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: n * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        let props: [String: Any] = [
            kCGImageDestinationLossyCompressionQuality as String: quality,
            kCGImagePropertyOrientation as String: 1,
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}

/// The camera image's two YCbCr planes, copied out of its pixel buffer (row padding removed).
struct CapturedImagePlanes {
    let luma: Data          // cols x rows, 1 byte per pixel
    let chroma: Data        // chromaCols x chromaRows, 2 bytes (Cb, Cr) per pixel
    let chromaCols: Int
    let rows: Int
    let cols: Int
    let videoRange: Bool
}

/// Tightly packed bytes of a CVPixelBuffer plane (or of a single-plane buffer), row padding removed.
func packPixelBuffer(_ pb: CVPixelBuffer, plane: Int?, bytesPerPixel: Int) -> (data: Data, rows: Int, cols: Int)? {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let cols: Int, rows: Int, rowBytes: Int
    let baseAddress: UnsafeMutableRawPointer?
    if let p = plane {
        cols = CVPixelBufferGetWidthOfPlane(pb, p)
        rows = CVPixelBufferGetHeightOfPlane(pb, p)
        rowBytes = CVPixelBufferGetBytesPerRowOfPlane(pb, p)
        baseAddress = CVPixelBufferGetBaseAddressOfPlane(pb, p)
    } else {
        cols = CVPixelBufferGetWidth(pb)
        rows = CVPixelBufferGetHeight(pb)
        rowBytes = CVPixelBufferGetBytesPerRow(pb)
        baseAddress = CVPixelBufferGetBaseAddress(pb)
    }
    guard let base = baseAddress?.assumingMemoryBound(to: UInt8.self),
          rows > 0, cols > 0, rowBytes >= cols * bytesPerPixel else { return nil }
    var data = Data(capacity: rows * cols * bytesPerPixel)
    for y in 0..<rows { data.append(base + y * rowBytes, count: cols * bytesPerPixel) }
    return (data, rows, cols)
}

/// One capture is a burst of `count` photos taken one after another, each with its own depth.
/// The first photo's image becomes the bundle photo (photo index 0); every photo's depth is a frame.
/// The caller takes the next photo on `.next`.
struct PhotoBurst<Photo> {
    enum Event {
        case ignored                          // no burst under way
        case next(taken: Int, of: Int)
        case finished(frames: [DepthBundleFrame], photoIndex: Int, photo: Photo)
        case photoUnavailable
        case failed(String)
    }

    private(set) var count = 0
    private(set) var frames: [DepthBundleFrame] = []
    private(set) var isCapturing = false
    private var photo: Photo?

    var taken: Int { frames.count }

    /// False while a burst is already under way.
    mutating func start(count: Int) -> Bool {
        guard !isCapturing, count > 0 else { return false }
        self.count = count
        frames = []
        photo = nil
        isCapturing = true
        return true
    }

    mutating func reset() {
        isCapturing = false
        frames = []
        photo = nil
    }

    /// One delivered photo: its depth (nil when it came without depth). `photo` is only called for
    /// the first photo of the burst.
    mutating func add(_ frame: DepthBundleFrame?, photo makePhoto: () -> Photo?) -> Event {
        guard isCapturing else { return .ignored }
        let number = frames.count + 1
        guard let frame else {
            reset()
            return .failed("photo \(number) of \(count) came without depth")
        }
        if let first = frames.first, first.rows != frame.rows || first.cols != frame.cols {
            reset()
            return .failed("depth size changed during the burst (\(first.cols)x\(first.rows), then \(frame.cols)x\(frame.rows))")
        }
        if frames.isEmpty {
            guard let image = makePhoto() else {
                reset()
                return .photoUnavailable
            }
            photo = image
        }
        frames.append(frame)
        guard frames.count >= count, let image = photo else {
            return .next(taken: frames.count, of: count)
        }
        let done = frames
        reset()
        return .finished(frames: done, photoIndex: 0, photo: image)
    }
}
/// A made-up capture for the build workflow's tests (CI Macs and the Simulator have no LiDAR);
/// the app never uses it. Frames look like AVFoundation photo depth: 768x576, no confidence,
/// no pose, no tracking state. A flat surface faces the camera at `distance`, with a flat-bottomed
/// circular recess (the "wound") `recessDepth` deeper, centred (offsetX, offsetY) metres from the
/// optical axis (image x right, y down). The recess is dark in the camera image.
struct SyntheticCapture {
    var imageCols = 1920, imageRows = 1440, depthCols = 768, depthRows = 576
    var fx = 1400.0, cx = 959.5, cy = 719.5
    var distance = 0.25, recessDepth = 0.003, radius = 0.012
    var offsetX = 0.03, offsetY = -0.015
    var noise: Float = 0.0005

    var intrinsics: [[Double]] { [[fx, 0, cx], [0, fx, cy], [0, 0, 1]] }

    func inWound(_ x: Double, _ y: Double) -> Bool {
        let X = (x - cx) / fx * distance - offsetX
        let Y = (y - cy) / fx * distance - offsetY
        return X * X + Y * Y <= radius * radius
    }

    func depthFrame(_ index: Int) -> DepthBundleFrame {
        var state = UInt64(0x9E3779B97F4A7C15) &* UInt64(index + 1)
        func uniform() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(state >> 40) / Float(1 << 24)
        }
        let sx = Double(imageCols) / Double(depthCols), sy = Double(imageRows) / Double(depthRows)
        var depth = [Float](repeating: 0, count: depthRows * depthCols)
        for v in 0..<depthRows {
            for u in 0..<depthCols {
                // Depth pixel centre in captured-image pixels (pixel-centre convention).
                let x = (Double(u) + 0.5) * sx - 0.5, y = (Double(v) + 0.5) * sy - 0.5
                let z = distance + (inWound(x, y) ? recessDepth : 0)
                let gauss = (uniform() + uniform() + uniform() + uniform() - 2) * 1.7320508
                depth[v * depthCols + u] = Float(z) + gauss * noise
            }
        }
        return DepthBundleFrame(depth: depth.withUnsafeBufferPointer { Data(buffer: $0) },
                                confidence: nil,
                                rows: depthRows, cols: depthCols,
                                timestamp: 1000 + Double(index) * 0.25,
                                intrinsics: intrinsics, cameraToWorld: DepthBundleFrame.noPose,
                                trackingState: nil)
    }

    func imagePlanes() -> CapturedImagePlanes {
        var luma = Data(count: imageCols * imageRows)
        luma.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
            for y in 0..<imageRows {
                for x in 0..<imageCols {
                    p[y * imageCols + x] = inWound(Double(x), Double(y)) ? 50 : 200
                }
            }
        }
        let chromaCols = imageCols / 2
        return CapturedImagePlanes(luma: luma, chroma: Data(repeating: 128, count: chromaCols * 2 * (imageRows / 2)),
                                   chromaCols: chromaCols, rows: imageRows, cols: imageCols, videoRange: false)
    }
}
// END depth-bundle-core

// MARK: - Settings (shared with SettingsView)

enum LiDARSettings {
    static let unfilteredKey = "UnfilteredDepth"
    static let photosKey = "PhotosPerCapture"
    static let photoChoices = [1, 3, 5, 9]
    static let defaultPhotos = 5

    /// Unfiltered photo depth (holes where confidence is low) is the default; Apple recommends it
    /// for computer vision.
    static var unfilteredDepth: Bool {
        get { UserDefaults.standard.object(forKey: unfilteredKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: unfilteredKey) }
    }

    static var photosPerCapture: Int {
        get {
            let n = UserDefaults.standard.integer(forKey: photosKey)
            return photoChoices.contains(n) ? n : defaultPhotos
        }
        set { UserDefaults.standard.set(newValue, forKey: photosKey) }
    }
}

// MARK: - AVFoundation LiDAR camera

/// One photo of a burst, converted on AVFoundation's callback queue.
struct LiDARShot {
    var depth: DepthBundleFrame?
    var planes: CapturedImagePlanes?
    var info: [String: Any] = [:]
    var problem: String?
}

private func fourCC(_ code: OSType) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8((code >> UInt32($0)) & 0xFF) }
    if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }), let s = String(bytes: bytes, encoding: .ascii) { return s }
    return String(code)
}

/// Owns the capture session and its outputs and reports on the main queue. Kept apart from the
/// view controller so the AVFoundation delegate callbacks are not main-actor isolated (as in
/// Apple's sample "Capturing depth using the LiDAR camera").
final class LiDARCamera: NSObject, AVCapturePhotoCaptureDelegate, AVCaptureDepthDataOutputDelegate {
    enum Setup {
        case ready(formatInfo: [String: Any])
        case unsupported
        case denied
        case failed(String)
    }

    let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private let depthOutput = AVCaptureDepthDataOutput()
    private let sessionQueue = DispatchQueue(label: "avfdepth.session")
    private let depthQueue = DispatchQueue(label: "avfdepth.depth", qos: .userInitiated)
    private var configured = false          // sessionQueue only
    private var formatInfo: [String: Any] = [:]
    private var lastStreamTime: CFTimeInterval = 0   // depthQueue only

    var onShot: ((LiDARShot) -> Void)?
    var onStreamDepth: ((DepthBundleFrame, CGImage?) -> Void)?

    static func device() -> AVCaptureDevice? {
        if #available(iOS 15.4, *) {
            return AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back)
        }
        return nil
    }

    /// Looks the camera up before asking for camera permission, so a device without it (and the
    /// Simulator) never shows the permission prompt. `done` runs on the main queue.
    func start(_ done: @escaping (Setup) -> Void) {
        guard let device = LiDARCamera.device() else {
            done(.unsupported)
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndRun(device, done)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                if granted {
                    self.configureAndRun(device, done)
                } else {
                    DispatchQueue.main.async { done(.denied) }
                }
            }
        default:
            done(.denied)
        }
    }

    func stop() {
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    private func configureAndRun(_ device: AVCaptureDevice, _ done: @escaping (Setup) -> Void) {
        sessionQueue.async {
            var result = Setup.ready(formatInfo: [:])
            if !self.configured {
                do {
                    try self.configure(device)
                    self.configured = true
                } catch {
                    result = .failed(error.localizedDescription)
                }
            }
            if case .ready = result {
                result = .ready(formatInfo: self.formatInfo)
                if !self.session.isRunning { self.session.startRunning() }
            }
            DispatchQueue.main.async { done(result) }
        }
    }

    private static func size(_ desc: CMFormatDescription) -> CMVideoDimensions {
        CMVideoFormatDescriptionGetDimensions(desc)
    }

    private func configure(_ device: AVCaptureDevice) throws {
        // Full-range 420, not binned, with depth; 1920 wide if offered (the size of ARKit's capturedImage).
        let withDepth = device.formats.filter {
            CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange &&
                !$0.isVideoBinned && !$0.supportedDepthDataFormats.isEmpty
        }
        guard let format = withDepth.last(where: { LiDARCamera.size($0.formatDescription).width == 1920 }) ?? withDepth.last else {
            throw DepthBundleError("the LiDAR camera offers no video format with depth")
        }
        let depthFormats = format.supportedDepthDataFormats.filter {
            let type = CMFormatDescriptionGetMediaSubType($0.formatDescription)
            return type == kCVPixelFormatType_DepthFloat16 || type == kCVPixelFormatType_DepthFloat32
        }
        guard let depthFormat = depthFormats.max(by: {
            LiDARCamera.size($0.formatDescription).width < LiDARCamera.size($1.formatDescription).width
        }) else {
            throw DepthBundleError("the LiDAR camera offers no Float16/Float32 depth format")
        }

        session.beginConfiguration()
        session.sessionPreset = .inputPriority
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw DepthBundleError("cannot add the LiDAR camera to the session")
        }
        session.addInput(input)
        guard session.canAddOutput(photoOutput), session.canAddOutput(depthOutput) else {
            session.commitConfiguration()
            throw DepthBundleError("cannot add the photo and depth outputs")
        }
        session.addOutput(photoOutput)
        session.addOutput(depthOutput)
        depthOutput.isFilteringEnabled = true
        depthOutput.alwaysDiscardsLateDepthData = true
        depthOutput.setDelegate(self, callbackQueue: depthQueue)
        do {
            try device.lockForConfiguration()
        } catch {
            session.commitConfiguration()
            throw error
        }
        // The depth format after the video format: setting activeFormat resets activeDepthDataFormat.
        device.activeFormat = format
        device.activeDepthDataFormat = depthFormat
        device.unlockForConfiguration()
        photoOutput.maxPhotoQualityPrioritization = .quality
        if photoOutput.isDepthDataDeliverySupported { photoOutput.isDepthDataDeliveryEnabled = true }
        session.commitConfiguration()
        if !photoOutput.isDepthDataDeliveryEnabled {
            guard photoOutput.isDepthDataDeliverySupported else {
                throw DepthBundleError("photo depth is not supported with this camera format")
            }
            photoOutput.isDepthDataDeliveryEnabled = true
        }

        let v = LiDARCamera.size(format.formatDescription)
        let d = LiDARCamera.size(depthFormat.formatDescription)
        var info: [String: Any] = [
            "video_format": "\(v.width)x\(v.height) \(fourCC(CMFormatDescriptionGetMediaSubType(format.formatDescription)))",
            "stream_depth_format": "\(d.width)x\(d.height) \(fourCC(CMFormatDescriptionGetMediaSubType(depthFormat.formatDescription)))",
            "photo_quality_prioritization": "quality",
        ]
        if #available(iOS 16.0, *) {
            let m = photoOutput.maxPhotoDimensions
            info["photo_max_dimensions"] = [Int(m.height), Int(m.width)]
        }
        formatInfo = info
    }

    /// Takes one photo with depth; the result arrives through onShot. Does nothing before the
    /// session is configured (in the Simulator, for example).
    func takePhoto(filtered: Bool) {
        sessionQueue.async {
            guard self.configured else { return }
            let types = self.photoOutput.availablePhotoPixelFormatTypes
            let full = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            let video = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            let format: OSType
            if types.contains(full) {
                format = full
            } else if types.contains(video) {
                format = video
            } else {
                let shot = LiDARShot(problem: "the camera offers no YCbCr 420 photo format")
                DispatchQueue.main.async { self.onShot?(shot) }
                return
            }
            let settings = AVCapturePhotoSettings(format: [kCVPixelBufferPixelFormatTypeKey as String: format])
            if self.photoOutput.isDepthDataDeliveryEnabled {
                settings.isDepthDataDeliveryEnabled = true
                settings.isDepthDataFiltered = filtered
            }
            settings.photoQualityPrioritization = .quality
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let shot = LiDARCamera.convert(photo, error: error)
        DispatchQueue.main.async { self.onShot?(shot) }
    }

    static func copyPlanes(_ pb: CVPixelBuffer) -> CapturedImagePlanes? {
        let format = CVPixelBufferGetPixelFormatType(pb)
        let videoRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        guard videoRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              CVPixelBufferGetPlaneCount(pb) == 2,
              let y = packPixelBuffer(pb, plane: 0, bytesPerPixel: 1),
              let c = packPixelBuffer(pb, plane: 1, bytesPerPixel: 2),
              y.cols >= y.rows else { return nil }
        return CapturedImagePlanes(luma: y.data, chroma: c.data, chromaCols: c.cols,
                                   rows: y.rows, cols: y.cols, videoRange: videoRange)
    }

    static func convert(_ photo: AVCapturePhoto, error: Error?) -> LiDARShot {
        var shot = LiDARShot()
        if let error {
            shot.problem = "photo failed: \(error.localizedDescription)"
            return shot
        }
        guard let pb = photo.pixelBuffer else {
            shot.problem = "the photo has no pixel buffer"
            return shot
        }
        guard let planes = copyPlanes(pb) else {
            shot.problem = "unsupported photo: \(fourCC(CVPixelBufferGetPixelFormatType(pb))) " +
                "\(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb))"
            return shot
        }
        shot.planes = planes
        shot.info["photo_pixel_size"] = [planes.rows, planes.cols]
        guard let raw = photo.depthData else { return shot }   // PhotoBurst fails the capture
        let depthData = raw.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        guard let packed = packPixelBuffer(depthData.depthDataMap, plane: nil, bytesPerPixel: 4) else {
            shot.problem = "could not read the photo depth map"
            return shot
        }
        guard (packed.cols >= packed.rows) == (planes.cols >= planes.rows) else {
            shot.problem = "depth \(packed.cols)x\(packed.rows) and photo \(planes.cols)x\(planes.rows) differ in orientation"
            return shot
        }
        guard let calibration = raw.cameraCalibrationData else {
            shot.problem = "the photo depth has no camera calibration"
            return shot
        }
        let ref = calibration.intrinsicMatrixReferenceDimensions
        do {
            let k = try DepthBundleWriter.scaleIntrinsics(DepthBundleWriter.matrixRows(calibration.intrinsicMatrix),
                                                          reference: (cols: Int(ref.width), rows: Int(ref.height)),
                                                          to: (cols: planes.cols, rows: planes.rows))
            shot.depth = DepthBundleFrame(depth: packed.data, confidence: nil, rows: packed.rows, cols: packed.cols,
                                          timestamp: photo.timestamp.seconds, intrinsics: k,
                                          cameraToWorld: DepthBundleFrame.noPose, trackingState: nil)
        } catch {
            shot.problem = error.localizedDescription
            return shot
        }
        let centre = calibration.lensDistortionCenter
        shot.info["depth_data_accuracy"] = raw.depthDataAccuracy == .absolute ? "absolute" : "relative"
        shot.info["depth_data_quality"] = raw.depthDataQuality == .high ? "high" : "low"
        shot.info["depth_filtered"] = raw.isDepthDataFiltered
        shot.info["depth_original_type"] = fourCC(raw.depthDataType)
        shot.info["intrinsic_reference_size"] = [Int(ref.height), Int(ref.width)]
        shot.info["intrinsic_matrix_reference"] = DepthBundleWriter.matrixRows(calibration.intrinsicMatrix)
        shot.info["lens_distortion_center"] = [Double(centre.x), Double(centre.y)]
        shot.info["pixel_size_mm"] = Double(calibration.pixelSize)
        return shot
    }

    /// Streamed (filtered) depth for the preview and the distance guidance, about 10 times a second.
    func depthDataOutput(_ output: AVCaptureDepthDataOutput, didOutput depthData: AVDepthData,
                         timestamp: CMTime, connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        guard now - lastStreamTime >= 0.1 else { return }
        lastStreamTime = now
        let converted = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        guard let packed = packPixelBuffer(converted.depthDataMap, plane: nil, bytesPerPixel: 4) else { return }
        let frame = DepthBundleFrame(depth: packed.data, confidence: nil, rows: packed.rows, cols: packed.cols,
                                     timestamp: timestamp.seconds, intrinsics: [[1, 0, 0], [0, 1, 0], [0, 0, 1]],
                                     cameraToWorld: DepthBundleFrame.noPose, trackingState: nil)
        let image = LiDARCamera.greyImage(frame)
        DispatchQueue.main.async { self.onStreamDepth?(frame, image) }
    }

    /// Near is bright: 10 cm white, 60 cm and beyond black; no depth is black.
    static func greyImage(_ f: DepthBundleFrame) -> CGImage? {
        var pixels = [UInt8](repeating: 0, count: f.rows * f.cols)
        f.depth.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let d = raw.bindMemory(to: Float.self)
            for i in 0..<(f.rows * f.cols) {
                let v = d[i]
                if v.isFinite && v > 0 {
                    let level: Float = (0.6 - v) / 0.5 * 255
                    pixels[i] = UInt8(min(max(level, 0), 255))
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: f.cols, height: f.rows, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: f.cols,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

// MARK: - Capture screen

private struct FinishedCapture {
    let frames: [DepthBundleFrame]
    let photoIndex: Int
    let photo: CapturedImagePlanes
    let created: Date
    let extra: [String: Any]
    let source: CaptureSource
}

class RecordSessionViewController : UIViewController {
    private let photoSize = 720

    private var unsupported: Bool = false
    private var cameraProblem: String?
    private var cameraReady = false
    private var formatInfo: [String: Any] = [:]
    private let camera = LiDARCamera()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private let depthImageView = UIImageView()
    private var chosenFpsSetting: Int = 0

    private var burst = PhotoBurst<CapturedImagePlanes>()
    private var burstNumber = 0
    private var burstInfo: [String: Any] = [:]   // from the first photo of the burst
    private var burstStarted = Date()
    private var burstFiltered = false
    private var busy = false            // from the shutter press until both files are written
    private var buttonOn = false        // RecordButton's own pressed/idle state
    private var lastGuidance = Date.distantPast
    private var statusUntil = Date.distantPast
    private var savedCount = 0
    private let writeQueue = DispatchQueue(label: "avfdepth.write", qos: .userInitiated)

    @IBOutlet private var rgbView: MetalView!
    @IBOutlet private var depthView: MetalView!
    @IBOutlet private var recordButton: RecordButton!
    @IBOutlet private var timeLabel: UILabel!
    @IBOutlet weak var fpsButton: UIButton!
    var dismissFunction: Optional<() -> Void> = Optional.none

    func setDismissFunction(_ fn: Optional<() -> Void>) {
        self.dismissFunction = fn
    }

    override func viewWillAppear(_ animated: Bool) {
        self.chosenFpsSetting = UserDefaults.standard.integer(forKey: FpsUserDefaultsKey)
        if chosenFpsSetting < 0 || chosenFpsSetting >= AvailableFpsSettings.count { chosenFpsSetting = 0 }
        updateFpsSetting()
    }

    override func viewDidLoad() {
        depthView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(viewTapped)))
        rgbView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(viewTapped)))

        let preview = AVCaptureVideoPreviewLayer(session: camera.session)
        preview.videoGravity = .resizeAspectFill
        rgbView.layer.addSublayer(preview)
        rgbView.clipsToBounds = true
        previewLayer = preview
        depthImageView.contentMode = .scaleAspectFill
        depthImageView.clipsToBounds = true
        depthImageView.frame = depthView.bounds
        depthImageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        depthView.addSubview(depthImageView)
        rgbView.isHidden = false            // camera view first; tap to switch to depth
        depthView.isHidden = true

        setViewProperties()
        camera.onShot = { [weak self] shot in self?.handle(shot) }
        camera.onStreamDepth = { [weak self] frame, image in self?.streamDepth(frame, image) }

        recordButton.setCallback { (pressed: Bool) in
            self.shutterButtonChanged(pressed)
        }
        fpsButton.layer.masksToBounds = true
        fpsButton.layer.cornerRadius = 12.0
        fpsButton.isHidden = true   // captures are photo bursts; the FPS setting does not apply

        timeLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 16, weight: .medium)
        timeLabel.numberOfLines = 2
        timeLabel.adjustsFontSizeToFitWidth = true
        timeLabel.minimumScaleFactor = 0.5
        timeLabel.text = "Point at the target"
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = rgbView.bounds
    }

    override func viewDidDisappear(_ animated: Bool) {
        cameraReady = false
        camera.stop()
    }

    override func viewWillDisappear(_ animated: Bool) {
        burst.reset()
    }

    override func viewDidAppear(_ animated: Bool) {
        startCamera()
    }

    private func startCamera() {
        camera.start { [weak self] setup in
            guard let self else { return }
            switch setup {
            case .ready(let info):
                self.formatInfo = info
                self.cameraReady = true
                self.cameraProblem = nil
                self.setPreviewPortrait()
            case .unsupported:
                print("The LiDAR camera is not available.")
                self.unsupported = true
            case .denied:
                self.cameraProblem = "Camera access is off:\nSettings > AVF Depth > Camera"
                self.showStatus(self.cameraProblem!, seconds: 3600)
            case .failed(let message):
                self.cameraProblem = "Camera setup failed:\n\(message)"
                self.showStatus(self.cameraProblem!, seconds: 3600)
            }
        }
    }

    private func setPreviewPortrait() {
        guard let connection = previewLayer?.connection else { return }
        if #available(iOS 17.0, *) {
            if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
        } else if connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
    }

    // MARK: - Capture

    private func shutterButtonChanged(_ pressed: Bool) {
        buttonOn = pressed
        guard pressed else { return }
        if unsupported {
            showUnsupportedAlert()
            return
        }
        guard cameraReady else {
            showStatus(cameraProblem ?? "The camera is starting...", seconds: cameraProblem == nil ? 2 : 3600)
            DispatchQueue.main.async { [weak self] in self?.releaseButton() }
            return
        }
        requestCapture()
    }

    private func releaseButton() {
        if buttonOn {
            recordButton.buttonPressed()   // back to idle; its callback reports false
        }
    }

    /// Starts a burst of photos (Settings: photos per capture); false while a capture is under way.
    /// Internal rather than private so the Simulator test can drive a capture with synthetic photos
    /// through process(photoDepth:photo:).
    @discardableResult
    func requestCapture() -> Bool {
        let count = LiDARSettings.photosPerCapture
        guard !busy, burst.start(count: count) else { return false }
        busy = true
        burstNumber += 1
        burstInfo = [:]
        burstStarted = Date()
        burstFiltered = !LiDARSettings.unfilteredDepth
        showStatus("Hold still... 0/\(count)", seconds: 30)
        if cameraReady { camera.takePhoto(filtered: burstFiltered) }
        let number = burstNumber
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, self.busy, self.burstNumber == number, self.burst.isCapturing else { return }
            self.burst.reset()
            self.captureWritten(.failure(DepthBundleError("the camera did not deliver the photos")))
        }
        return true
    }

    private func handle(_ shot: LiDARShot) {
        process(photoDepth: shot.depth, photo: { shot.planes }, info: shot.info, problem: shot.problem)
    }

    /// One photo of the burst from the camera (or a synthetic one in the Simulator test).
    /// `photo` is only called for the first photo of a burst.
    func process(photoDepth: DepthBundleFrame?, photo: () -> CapturedImagePlanes?,
                 info: [String: Any] = [:], problem: String? = nil) {
        guard burst.isCapturing else { return }
        if let problem {
            burst.reset()
            captureWritten(.failure(DepthBundleError(problem)))
            return
        }
        if burst.taken == 0 { burstInfo = info }
        switch burst.add(photoDepth, photo: photo) {
        case .next(let taken, let of):
            showStatus("Hold still... \(taken)/\(of)", seconds: 30)
            if cameraReady { camera.takePhoto(filtered: burstFiltered) }
        case .finished(let frames, let photoIndex, let image):
            finishCapture(frames: frames, photoIndex: photoIndex, photo: image)
        case .photoUnavailable:
            captureWritten(.failure(DepthBundleError("unsupported camera image format")))
        case .failed(let message):
            captureWritten(.failure(DepthBundleError(message)))
        case .ignored:
            break
        }
    }

    private func finishCapture(frames: [DepthBundleFrame], photoIndex: Int, photo: CapturedImagePlanes) {
        let created = Date()
        let filtered = burstInfo["depth_filtered"] as? Bool ?? burstFiltered
        var extra = formatInfo
        for (key, value) in burstInfo { extra[key] = value }
        extra["burst_photos"] = frames.count
        extra["burst_seconds"] = created.timeIntervalSince(burstStarted)
        extra["depth_filtered"] = filtered
        extra["depth_filter_requested"] = burstFiltered
        extra["photo_pixel_size"] = [photo.rows, photo.cols]
        let source = CaptureSource(captureAPI: "AVFoundation",
                                   depthSource: "builtInLiDARDepthCamera.photo." + (filtered ? "filtered" : "unfiltered"),
                                   photoSource: "AVCapturePhoto.pixelBuffer")
        let capture = FinishedCapture(frames: frames, photoIndex: photoIndex, photo: photo, created: created,
                                      extra: extra, source: source)
        let geometry = PhotoGeometry(sourceRows: photo.rows, sourceCols: photo.cols, outSize: photoSize)
        let device = deviceInfo()
        showStatus("Saving...", seconds: 10)
        writeQueue.async {
            let result: Result<SavedCapture, Error>
            do {
                result = .success(try RecordSessionViewController.writeCapture(capture, geometry: geometry, device: device))
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { [weak self] in
                self?.captureWritten(result)
            }
        }
    }

    private static func writeCapture(_ capture: FinishedCapture, geometry g: PhotoGeometry,
                                     device: [String: Any]) throws -> SavedCapture {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss_SSS"
        let id = "cap_" + formatter.string(from: capture.created)

        let rgba = DepthBundleWriter.renderPhoto(luma: capture.photo.luma, chroma: capture.photo.chroma,
                                                 chromaCols: capture.photo.chromaCols, geometry: g,
                                                 videoRange: capture.photo.videoRange)
        guard let jpeg = DepthBundleWriter.jpeg(rgba: rgba, size: g.outSize) else {
            throw DepthBundleError("could not encode the photo")
        }
        let zip = try DepthBundleWriter.makeBundle(frames: capture.frames, photoIndex: capture.photoIndex,
                                                   geometry: g, device: device, extra: capture.extra,
                                                   created: capture.created, source: capture.source,
                                                   photo: (name: "\(id).jpg", jpeg: jpeg))
        // Depth bundle first, so a reader that sees the photo can expect its bundle to be complete.
        let place = try CaptureStorage.save([(name: "\(id)_depth.zip", data: zip), (name: "\(id).jpg", data: jpeg)])
        return SavedCapture(name: "\(id) (\(capture.frames.count) photos)", place: place)
    }

    private func captureWritten(_ result: Result<SavedCapture, Error>) {
        busy = false
        switch result {
        case .success(let saved):
            savedCount += 1
            switch saved.place {
            case .app:
                showStatus("Saved #\(savedCount)\n\(saved.name)", seconds: 3)
            case .folder(let folder):
                showStatus("Saved #\(savedCount) to \(folder)\n\(saved.name)", seconds: 3)
            case .appInstead(let folder, let reason):
                print("Could not save to \(folder): \(reason)")
                showStatus("Saved #\(savedCount) on iPhone, not in \(folder)\n\(saved.name)", seconds: 8)
            }
        case .failure(let error):
            showStatus("Save failed:\n\(error.localizedDescription)", seconds: 8)
        }
        releaseButton()
    }

    private func deviceInfo() -> [String: Any] {
        var u = utsname()
        uname(&u)
        let machine = withUnsafeBytes(of: u.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return [
            "model_identifier": machine,
            "ios_version": UIDevice.current.systemVersion,
            "app_version": "\(short) (\(build))",
            "app_name": "AVF Depth",
        ]
    }

    // MARK: - On-screen status and preview

    private func showStatus(_ text: String, seconds: Double) {
        statusUntil = Date().addingTimeInterval(seconds)
        timeLabel.text = text
    }

    private func streamDepth(_ frame: DepthBundleFrame, _ image: CGImage?) {
        if !depthView.isHidden, let image {
            depthImageView.image = UIImage(cgImage: image, scale: 1, orientation: .right)
        }
        let now = Date()
        if !busy && now >= statusUntil && now.timeIntervalSince(lastGuidance) >= 0.5 {
            lastGuidance = now
            updateGuidance(frame)
        }
    }

    private func updateGuidance(_ frame: DepthBundleFrame) {
        let stats = DepthBundleWriter.centreStats(frame)
        guard let distance = stats.distanceM else {
            timeLabel.text = "No depth"
            return
        }
        var line = String(format: "%.1f cm", distance * 100)
        if let valid = stats.validShare { line += String(format: "  valid %.0f%%", valid * 100) }
        let hint: String
        if distance < 0.18 { hint = "move back" }
        else if distance > 0.35 { hint = "move closer" }
        else { hint = "ready" }
        timeLabel.text = line + "\n" + hint
    }

    @objc func viewTapped() {
        let showDepth = depthView.isHidden
        depthView.isHidden = !showDepth
        rgbView.isHidden = showDepth
    }

    @IBAction func fpsButtonTapped() {
        chosenFpsSetting = (chosenFpsSetting + 1) % AvailableFpsSettings.count
        updateFpsSetting()
        UserDefaults.standard.set(chosenFpsSetting, forKey: FpsUserDefaultsKey)
    }

    private func setViewProperties() {
        self.view.backgroundColor = UIColor(named: "BackgroundColor")
    }

    private func updateFpsSetting() {
        let fps = AvailableFpsSettings[chosenFpsSetting]
        let buttonLabel: String = "\(fps) fps"
        fpsButton.setTitle(buttonLabel, for: UIControl.State.normal)
    }

    private func showUnsupportedAlert() {
        let alert = UIAlertController(title: "Unsupported device", message: "This app needs the LiDAR camera (iPhone 12 Pro or later).", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default, handler: { _ in
            self.dismissFunction?()
        }))
        self.present(alert, animated: true)
    }
}
private struct SavedCapture {
    let name: String
    let place: CaptureStorage.Place
}

// MARK: - Where captures are saved

/// Captures go to the app's own Documents/captures folder, or, once a folder has been chosen in
/// Settings (On My iPhone or iCloud Drive; iOS does not let apps pick folders in OneDrive and other
/// third-party providers), only to that folder.
/// iOS grants access to an outside folder only through the document picker, so the choice is
/// kept as a bookmark of the picked URL. If the chosen folder cannot be written, the capture is
/// saved in the app folder instead so it is never lost.
enum CaptureStorage {
    enum Place: Equatable {
        case app
        case folder(String)
        case appInstead(folder: String, reason: String)
    }

    private static let bookmarkKey = "CaptureFolderBookmark"
    private static let nameKey = "CaptureFolderName"

    /// Display name of the chosen folder; nil when captures stay in the app folder.
    static var chosenFolderName: String? {
        guard UserDefaults.standard.data(forKey: bookmarkKey) != nil else { return nil }
        return UserDefaults.standard.string(forKey: nameKey) ?? "chosen folder"
    }

    static func appFolder() throws -> URL {
        let fm = FileManager.default
        let docs = try fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = docs.appendingPathComponent("captures", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Remembers a folder returned by the document picker for all later captures.
    static func choose(_ url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil,
                                            relativeTo: nil)
        let name = (try? url.resourceValues(forKeys: [.localizedNameKey]).localizedName) ?? url.lastPathComponent
        UserDefaults.standard.set(bookmark, forKey: bookmarkKey)
        UserDefaults.standard.set(name, forKey: nameKey)
    }

    static func useAppFolder() {
        UserDefaults.standard.removeObject(forKey: bookmarkKey)
        UserDefaults.standard.removeObject(forKey: nameKey)
    }

    private static func chosenFolder() throws -> URL? {
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else { return nil }
        var stale = false
        let url: URL
        do {
            url = try URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale)
        } catch {
            throw DepthBundleError("the folder is no longer available; choose it again in Settings")
        }
        if stale {
            let scoped = url.startAccessingSecurityScopedResource()
            if let fresh = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil,
                                                 relativeTo: nil) {
                UserDefaults.standard.set(fresh, forKey: bookmarkKey)
            }
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        return url
    }

    static func save(_ files: [(name: String, data: Data)]) throws -> Place {
        let folder: URL?
        do {
            folder = try chosenFolder()
        } catch {
            try writeToApp(files)
            return .appInstead(folder: chosenFolderName ?? "chosen folder", reason: error.localizedDescription)
        }
        guard let folder else {
            try writeToApp(files)
            return .app
        }
        let name = chosenFolderName ?? folder.lastPathComponent
        do {
            try write(files, into: folder)
            return .folder(name)
        } catch {
            try writeToApp(files)
            return .appInstead(folder: name, reason: error.localizedDescription)
        }
    }

    /// Writes and removes a small file in the chosen folder: nil when that works, else the problem.
    static func checkChosenFolder() -> String? {
        do {
            guard let folder = try chosenFolder() else { return nil }
            let name = "avf_depth_write_check.txt"
            try write([(name: name, data: Data("AVF Depth can save here\n".utf8))], into: folder)
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            var error: NSError?
            NSFileCoordinator().coordinate(writingItemAt: folder.appendingPathComponent(name),
                                           options: .forDeleting, error: &error) { url in
                try? FileManager.default.removeItem(at: url)
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private static func writeToApp(_ files: [(name: String, data: Data)]) throws {
        let dir = try appFolder()
        for file in files {
            try file.data.write(to: dir.appendingPathComponent(file.name), options: .atomic)
        }
    }

    /// Coordinated writes, so a file provider such as OneDrive sees whole files and uploads them.
    private static func write(_ files: [(name: String, data: Data)], into folder: URL) throws {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        var written: [URL] = []
        do {
            for file in files {
                let target = folder.appendingPathComponent(file.name)
                var coordinationError: NSError?
                var writeError: Error?
                NSFileCoordinator().coordinate(writingItemAt: target, options: .forReplacing,
                                               error: &coordinationError) { url in
                    do { try file.data.write(to: url) } catch { writeError = error }
                }
                if let error = coordinationError { throw error }
                if let error = writeError { throw error }
                written.append(target)
            }
        } catch {
            // The whole capture goes to the app folder instead; do not leave half of it here.
            for url in written { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }
}
