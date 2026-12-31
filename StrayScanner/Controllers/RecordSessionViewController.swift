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
//  After the burst comes the close-up step (Settings switch, on by default): the user marks the
//  wound on the camera view and moves closer; Vision's object tracker follows the wound in the
//  video frames (no camera poses in AVFoundation), and unfiltered streamed depth with real
//  intrinsics, the tracked circle per frame and an HEVC video go into the same zip ("closeup").
//  After a close-up with frames comes the ARKit reference pass (Settings switch, on by default):
//  the app stops the LiDAR camera, runs ARKit world tracking with sceneDepth while the user moves
//  back to about 25 cm and slowly in to about 12 cm, and stores ARKit depth, confidence, poses and
//  an HEVC video with a pose per frame in the same zip ("arkit_reference"). On the PC the AVF
//  close-up's video frames are registered against these frames, giving the AVF depth ARKit poses.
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
import Vision
import ARKit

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
                         source: CaptureSource = CaptureSource(),
                         closeup: CloseupRecording? = nil,
                         arkit: ArkitReferenceRecording? = nil) -> [String: Any] {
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
        if let closeup { meta["closeup"] = closeupMeta(closeup) }
        if let arkit { meta["arkit_reference"] = arkitMeta(arkit) }
        for (k, v) in extra where meta[k] == nil { meta[k] = v }
        return meta
    }

    /// The "arkit_reference" section: ARKit frames of the same scene, recorded right after the AVF
    /// close-up, with the same per-frame keys as 3d_exporter's burst frames (ARKit poses and axes).
    static func arkitMeta(_ a: ArkitReferenceRecording) -> [String: Any] {
        var framesMeta: [[String: Any]] = []
        for (i, f) in a.frames.enumerated() {
            let name = String(format: "%03d", i)
            let tracking: Any
            if let state = f.trackingState { tracking = state } else { tracking = NSNull() }
            framesMeta.append([
                "index": i,
                "depth": "arkit/depth/\(name).npy",
                "confidence": f.confidence == nil ? NSNull() as Any : "arkit/confidence/\(name).npy" as Any,
                "timestamp": number(f.timestamp),
                "intrinsics": f.intrinsics,
                "camera_to_world": matrixOrNull(f.cameraToWorld),
                "tracking_state": tracking,
            ])
        }
        var video: Any = NSNull()
        if let v = a.video {
            video = ["file": v.name, "size": [v.rows, v.cols], "codec": "hevc", "rotation_deg": 90,
                     "frame_timestamps": v.timestamps.map { number($0) },
                     "frame_camera_to_world": a.videoPoses.map { matrixOrNull($0) },
                     "frame_intrinsics": a.videoIntrinsics,
                     "frame_tracking_state": a.videoTracking.map { s -> Any in
                         if let s { return s }
                         return NSNull()
                     }] as [String: Any]
        }
        var out: [String: Any] = [
            "frames": framesMeta,
            "depth_size": a.frames.first.map { [$0.rows, $0.cols] as Any } ?? NSNull(),
            "image_size": [a.imageRows, a.imageCols],
            "world": "ARKit world tracking session of the reference pass (ARKit axes: x right, y up, z toward " +
                "the viewer, metres); intrinsics are in image_size pixels",
            "stop_reason": a.stopReason,
            "min_distance_m": a.minDistance.map { number($0) } ?? NSNull(),
            "max_distance_m": a.maxDistance.map { number($0) } ?? NSNull(),
            "settings": a.settings,
            "seconds_after_closeup": a.secondsAfterCloseup.map { number($0) } ?? NSNull(),
            "video": video,
        ]
        for (k, v) in a.info where out[k] == nil { out[k] = v }
        return out
    }

    /// The "closeup" section: the same keys as 3d_exporter's, with no poses (camera_to_world null)
    /// and the wound's tracked circle per frame instead.
    static func closeupMeta(_ c: CloseupRecording) -> [String: Any] {
        var framesMeta: [[String: Any]] = []
        for (i, f) in c.frames.enumerated() {
            let name = String(format: "%03d", i)
            let tracking: Any
            if let state = f.trackingState { tracking = state } else { tracking = NSNull() }
            var circle: Any = NSNull()
            if i < c.circles.count, let xyr = c.circles[i] { circle = xyr.map { number($0) } }
            framesMeta.append([
                "index": i,
                "depth": "closeup/depth/\(name).npy",
                "confidence": f.confidence == nil ? NSNull() as Any : "closeup/confidence/\(name).npy" as Any,
                "timestamp": number(f.timestamp),
                "intrinsics": f.intrinsics,
                "camera_to_world": matrixOrNull(f.cameraToWorld),
                "tracking_state": tracking,
                "circle_image": circle,
            ])
        }
        let t = c.target
        func vector(_ v: SIMD3<Double>) -> [Any] { [number(v.x), number(v.y), number(v.z)] }
        var video: Any = NSNull()
        if let v = c.video {
            video = ["file": v.name, "size": [v.rows, v.cols], "codec": "hevc", "rotation_deg": 90,
                     "frame_timestamps": v.timestamps.map { number($0) }] as [String: Any]
        }
        var out: [String: Any] = [
            "frames": framesMeta,
            "depth_size": c.frames.first.map { [$0.rows, $0.cols] as Any } ?? NSNull(),
            "image_size": [c.imageRows, c.imageCols],
            "world": "no camera poses: target vectors are in the camera frame of the depth frame the wound was " +
                "marked on (x right, y down, z forward, metres); circle_image and intrinsics are in image_size pixels",
            "tracking": c.tracking,
            "target": [
                "centre_world": vector(t.centre),
                "normal_world": vector(t.normal),
                "radius_m": number(t.radius),
                "marked_timestamp": number(t.markedTimestamp),
                "centre_image": [number(t.centreImage.x), number(t.centreImage.y)],
                "radius_image_px": number(t.radiusImage),
            ] as [String: Any],
            "stop_reason": c.stopReason,
            "coverage": number(c.coverage),
            "min_distance_m": c.minDistance.map { number($0) } ?? NSNull(),
            "settings": c.settings,
            "video": video,
        ]
        for (k, v) in c.info where out[k] == nil { out[k] = v }
        return out
    }

    /// The depth bundle zip: meta.json, depth/NNN.npy, confidence/NNN.npy, and the photo when given
    /// (stored at the root under its own name, so one file carries the whole capture).
    static func makeBundle(frames: [DepthBundleFrame], photoIndex: Int, geometry g: PhotoGeometry,
                           device: [String: Any], extra: [String: Any] = [:], created: Date = Date(),
                           source: CaptureSource = CaptureSource(),
                           photo: (name: String, jpeg: Data)? = nil,
                           closeup: CloseupRecording? = nil,
                           arkit: ArkitReferenceRecording? = nil) throws -> Data {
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
        if let c = closeup {
            guard let first = c.frames.first else { throw DepthBundleError("the close-up has no frames") }
            for f in c.frames {
                guard f.rows == first.rows, f.cols == first.cols, f.depth.count == f.rows * f.cols * 4 else {
                    throw DepthBundleError("close-up depth frames differ in size")
                }
                if let conf = f.confidence, conf.count != f.rows * f.cols {
                    throw DepthBundleError("close-up confidence map size does not match depth")
                }
            }
            guard c.circles.count == c.frames.count else {
                throw DepthBundleError("close-up circles do not match its frames")
            }
        }
        if let a = arkit {
            guard let first = a.frames.first else { throw DepthBundleError("the ARKit reference pass has no frames") }
            for f in a.frames {
                guard f.rows == first.rows, f.cols == first.cols, f.depth.count == f.rows * f.cols * 4 else {
                    throw DepthBundleError("ARKit reference depth frames differ in size")
                }
                if let conf = f.confidence, conf.count != f.rows * f.cols {
                    throw DepthBundleError("ARKit reference confidence map size does not match depth")
                }
            }
            if let v = a.video {
                let n = v.timestamps.count
                guard a.videoPoses.count == n, a.videoIntrinsics.count == n, a.videoTracking.count == n else {
                    throw DepthBundleError("ARKit reference video poses do not match its frames")
                }
            }
        }
        var extra = extra
        if let photo {
            extra["photo_file"] = photo.name
            extra["photo_in_bundle"] = true
        }
        let meta = makeMeta(frames: frames, photoIndex: photoIndex, geometry: g,
                            device: device, extra: extra, created: created, source: source, closeup: closeup,
                            arkit: arkit)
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
        if let c = closeup {
            for (i, f) in c.frames.enumerated() {
                let name = String(format: "%03d", i)
                zip.add("closeup/depth/\(name).npy", npy(f.depth, descr: "<f4", rows: f.rows, cols: f.cols))
                if let conf = f.confidence {
                    zip.add("closeup/confidence/\(name).npy", npy(conf, descr: "|u1", rows: f.rows, cols: f.cols))
                }
            }
            if let v = c.video { zip.add(v.name, v.data) }
        }
        if let a = arkit {
            for (i, f) in a.frames.enumerated() {
                let name = String(format: "%03d", i)
                zip.add("arkit/depth/\(name).npy", npy(f.depth, descr: "<f4", rows: f.rows, cols: f.cols))
                if let conf = f.confidence {
                    zip.add("arkit/confidence/\(name).npy", npy(conf, descr: "|u1", rows: f.rows, cols: f.cols))
                }
            }
            if let v = a.video { zip.add(v.name, v.data) }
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

    /// A streamed close-up depth frame (320x240, as the LiDAR camera streams) after the camera has
    /// moved straight along its optical axis until the surface is `d` away; `index` counts frames at `fps`.
    func approachFrame(_ index: Int, at d: Double, fps: Double = 15) -> DepthBundleFrame {
        var moved = self
        moved.distance = d
        moved.depthCols = 320
        moved.depthRows = 240
        var f = moved.depthFrame(index + 100)
        f.timestamp = 2000 + Double(index) / fps
        return f
    }

    /// An ARKit reference-pass frame (sceneDepth 256x192, confidence 2 everywhere, tracking normal) with the
    /// camera `d` from the surface on the same optical axis. ARKit axes: the surface is the world plane
    /// z = 0, the camera sits at (0, 0, d) looking down -z; `index` counts ARKit frames at `fps`.
    func arkitFrame(_ index: Int, at d: Double, fps: Double = 60) -> DepthBundleFrame {
        var moved = self
        moved.distance = d
        moved.depthCols = 256
        moved.depthRows = 192
        var f = moved.depthFrame(index + 5000)
        f.confidence = Data(repeating: 2, count: f.rows * f.cols)
        f.timestamp = 3000 + Double(index) / fps
        f.cameraToWorld = [[1, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, d], [0, 0, 0, 1]]
        f.trackingState = "normal"
        return f
    }

    /// The wound centre in captured-image pixels when the surface is `d` away (what a 2D tracker reports).
    func woundCentre(at d: Double) -> (x: Double, y: Double) {
        (cx + fx * offsetX / d, cy + fx * offsetY / d)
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

// MARK: Close-up step (after the photos: mark the wound, then move the phone toward it)

/// Pinhole geometry of one depth frame on its own grid. Intrinsics given for the captured image are
/// scaled with the pixel-centre rule, as the pipeline's depth_intrinsics does. AVFoundation gives no
/// camera poses, so points stay in the frame's own camera coordinates: x right, y down, z forward
/// (metres along the optical axis). Image and grid pixels are x right, y down.
struct FrameGeometry {
    let fx: Double, fy: Double, cx: Double, cy: Double
    let scaleX: Double, scaleY: Double            // grid pixels per captured-image pixel

    init?(_ f: DepthBundleFrame, imageRows: Int, imageCols: Int) {
        let K = f.intrinsics
        guard imageRows > 0, imageCols > 0, f.rows > 0, f.cols > 0, K.count == 3, K.allSatisfy({ $0.count == 3 }),
              K.allSatisfy({ $0.allSatisfy { $0.isFinite } }), K[0][0] > 1, K[1][1] > 1 else { return nil }
        let sx = Double(f.cols) / Double(imageCols), sy = Double(f.rows) / Double(imageRows)
        scaleX = sx
        scaleY = sy
        fx = K[0][0] * sx
        fy = K[1][1] * sy
        cx = (K[0][2] + 0.5) * sx - 0.5
        cy = (K[1][2] + 0.5) * sy - 0.5
    }

    /// Focal length in captured-image pixels.
    var imageFocal: Double { fx / scaleX }

    func cameraPoint(u: Double, v: Double, depth z: Double) -> SIMD3<Double> {
        SIMD3<Double>((u - cx) / fx * z, (v - cy) / fy * z, z)
    }

    /// Grid pixel and depth of a camera point; nil behind the camera.
    func project(_ p: SIMD3<Double>) -> (u: Double, v: Double, z: Double)? {
        guard p.z > 1e-4 else { return nil }
        return (fx * p.x / p.z + cx, fy * p.y / p.z + cy, p.z)
    }

    func gridPoint(imageX x: Double, imageY y: Double) -> (u: Double, v: Double) {
        ((x + 0.5) * scaleX - 0.5, (y + 0.5) * scaleY - 0.5)
    }

    func imagePoint(gridU u: Double, gridV v: Double) -> (x: Double, y: Double) {
        ((u + 0.5) / scaleX - 0.5, (v + 0.5) / scaleY - 0.5)
    }
}

extension DepthBundleFrame {
    /// Median of the valid depths (finite, > 0, and at least minConfidence where there is a
    /// confidence map) in the (2 * radius + 1)^2 window around a grid point.
    func medianDepth(u: Double, v: Double, radius: Int, minConfidence: UInt8 = 0) -> Double? {
        let x0 = Int(u.rounded()), y0 = Int(v.rounded())
        var values: [Double] = []
        depth.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for y in (y0 - radius)...(y0 + radius) where y >= 0 && y < rows {
                for x in (x0 - radius)...(x0 + radius) where x >= 0 && x < cols {
                    let i = y * cols + x
                    if let c = confidence, c[c.startIndex + i] < minConfidence { continue }
                    let d = raw.loadUnaligned(fromByteOffset: i * 4, as: Float.self)
                    if d.isFinite && d > 0 { values.append(Double(d)) }
                }
            }
        }
        values.sort()
        return values.isEmpty ? nil : values[values.count / 2]
    }

    /// Valid depths (finite, > 0) within `r` grid pixels of a grid point, sorted.
    func sortedDepths(nearU u: Double, v: Double, radius r: Double) -> [Double] {
        let x0 = max(0, Int((u - r).rounded(.down))), x1 = min(cols - 1, Int((u + r).rounded(.up)))
        let y0 = max(0, Int((v - r).rounded(.down))), y1 = min(rows - 1, Int((v + r).rounded(.up)))
        guard x0 <= x1, y0 <= y1 else { return [] }
        var values: [Double] = []
        depth.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for y in y0...y1 {
                for x in x0...x1 {
                    let dx = Double(x) - u, dy = Double(y) - v
                    guard dx * dx + dy * dy <= r * r else { continue }
                    let d = raw.loadUnaligned(fromByteOffset: (y * cols + x) * 4, as: Float.self)
                    if d.isFinite && d > 0 { values.append(Double(d)) }
                }
            }
        }
        return values.sorted()
    }
}

/// The wound marked on the screen after the photos: a disc in the camera coordinates of the depth
/// frame it was marked on (no poses, so there is no world frame).
struct CloseupTarget {
    var centre: SIMD3<Double>
    var normal: SIMD3<Double>        // unit, toward the camera
    var radius: Double               // metres
    var markedTimestamp: Double
    var centreImage: (x: Double, y: Double)
    var radiusImage: Double          // captured-image pixels when marked

    static let minRadius = 0.005
    static let maxRadius = 0.06

    /// `centre` and `edge` are captured-image pixels (where the touch started and where it ended).
    /// The radius is measured on the plane through the centre facing the camera, so a drag that ends
    /// on the wound bed or on the rim gives the same answer.
    static func mark(frame f: DepthBundleFrame, imageRows: Int, imageCols: Int,
                     centre c: (x: Double, y: Double), edge e: (x: Double, y: Double)) -> CloseupTarget? {
        guard let g = FrameGeometry(f, imageRows: imageRows, imageCols: imageCols) else { return nil }
        let gc = g.gridPoint(imageX: c.x, imageY: c.y)
        guard let z = f.medianDepth(u: gc.u, v: gc.v, radius: 2, minConfidence: 1) else { return nil }
        let p = g.cameraPoint(u: gc.u, v: gc.v, depth: z)
        let n = simd_normalize(-p)
        let ge = g.gridPoint(imageX: e.x, imageY: e.y)
        var d = g.cameraPoint(u: ge.u, v: ge.v, depth: z) - p
        d -= simd_dot(d, n) * n
        let r = min(max(simd_length(d), minRadius), maxRadius)
        return CloseupTarget(centre: p, normal: n, radius: r, markedTimestamp: f.timestamp,
                             centreImage: c, radiusImage: r * g.imageFocal / z)
    }
}

/// Follows the marked wound while the phone moves toward it. Without camera poses, the wound's
/// position in each frame comes from a 2D tracker (Vision on the iPhone) as its centre in the
/// camera image; the measured depth there gives the distance and the circle's size. Coverage counts,
/// for points on a 2 mm grid over the disc (laid out around the tracked centre), the close frames
/// with valid depth there near the disc's own depth; the step is complete when nearly every point
/// has enough of them.
struct CloseupTracker {
    struct Settings {
        var closeDistance = 0.15         // metres from the camera to the wound centre
        var cellSize = 0.002
        var observationsNeeded = 10
        var maxSeconds = 8.0
        var depthLostFrames = 10
        var depthLostShare = 0.5
        var coverageDone = 0.98
        var depthWindow = 0.02           // metres from the disc's median depth that still count as the disc

        var asDictionary: [String: Any] {
            ["close_distance_m": closeDistance, "cell_size_m": cellSize, "observations_needed": observationsNeeded,
             "max_seconds": maxSeconds, "depth_lost_frames": depthLostFrames, "depth_lost_share": depthLostShare,
             "min_confidence": NSNull(), "coverage_done": coverageDone, "depth_window_m": depthWindow,
             "valid_depth": "finite and > 0"]
        }
    }

    enum Stop: String {
        case coverage
        case depthLost = "depth_lost"
        case timeLimit = "time_limit"
    }

    struct Update {
        var tracked = false              // the 2D tracker reported the wound in this frame
        var distance: Double? = nil
        var centreImage: (x: Double, y: Double)? = nil
        var radiusImage: Double? = nil
        var inView = false
        var goodDepthShare: Double? = nil
        var close = false
        var coverage = 0.0
        var stop: Stop? = nil
    }

    let target: CloseupTarget
    let imageRows: Int
    let imageCols: Int
    let settings: Settings
    private(set) var cells: [SIMD2<Double>] = []     // metres from the disc centre along image x and y
    private(set) var counts: [Int] = []
    private(set) var frames: [DepthBundleFrame] = []
    private(set) var circles: [[Double]?] = []      // per kept frame: [x, y, r] in captured-image pixels, nil when lost
    private(set) var minDistance = Double.infinity
    private(set) var coverage = 0.0
    private(set) var stop: Stop?
    private var startTimestamp: Double?
    private var lostRun = 0
    private var radiusImage: Double

    init(target: CloseupTarget, imageRows: Int, imageCols: Int, settings: Settings = Settings()) {
        self.target = target
        self.imageRows = imageRows
        self.imageCols = imageCols
        self.settings = settings
        radiusImage = target.radiusImage
        let steps = Int(target.radius / settings.cellSize)
        for i in -steps...steps {
            for j in -steps...steps {
                let x = Double(i) * settings.cellSize, y = Double(j) * settings.cellSize
                if x * x + y * y <= target.radius * target.radius { cells.append(SIMD2<Double>(x, y)) }
            }
        }
        counts = Array(repeating: 0, count: cells.count)
    }

    /// One kept close-up depth frame and the wound centre in the matching camera image (captured-image
    /// pixels), or nil when the 2D tracker has lost it. The frame is kept for the bundle either way.
    mutating func add(_ f: DepthBundleFrame, centre: (x: Double, y: Double)?) -> Update {
        var u = Update()
        guard stop == nil else {
            u.coverage = coverage
            u.stop = stop
            return u
        }
        frames.append(f)
        if startTimestamp == nil { startTimestamp = f.timestamp }
        var circle: [Double]? = nil
        if let c = centre, let g = FrameGeometry(f, imageRows: imageRows, imageCols: imageCols) {
            u.tracked = true
            let gc = g.gridPoint(imageX: c.x, imageY: c.y)
            // The disc's depth: median of the valid depths in the inner half of the circle.
            let inner = f.sortedDepths(nearU: gc.u, v: gc.v, radius: max(1.5, 0.5 * radiusImage * g.scaleX))
            if !inner.isEmpty {
                let z = inner[inner.count / 2]
                radiusImage = g.imageFocal * target.radius / z
                let distance = simd_length(g.cameraPoint(u: gc.u, v: gc.v, depth: z))
                minDistance = min(minDistance, distance)
                u.distance = distance
                u.close = distance <= settings.closeDistance
                let perMetre = g.imageFocal / z          // image pixels per metre on the disc
                var seen = 0
                var hits: [Int] = []
                let points = cells, window = settings.depthWindow
                f.depth.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                    for (k, p) in points.enumerated() {
                        let q = g.gridPoint(imageX: c.x + p.x * perMetre, imageY: c.y + p.y * perMetre)
                        let x = Int(q.u.rounded()), y = Int(q.v.rounded())
                        guard x >= 0, y >= 0, x < f.cols, y < f.rows else { continue }
                        seen += 1
                        let d = Double(raw.loadUnaligned(fromByteOffset: (y * f.cols + x) * 4, as: Float.self))
                        if d.isFinite, d > 0, abs(d - z) < window { hits.append(k) }
                    }
                }
                if u.close { for k in hits { counts[k] += 1 } }
                if seen > 0 { u.goodDepthShare = Double(hits.count) / Double(seen) }
            } else {
                u.goodDepthShare = 0
            }
            let r = radiusImage
            u.centreImage = c
            u.radiusImage = r
            u.inView = c.x - r >= 0 && c.y - r >= 0 && c.x + r <= Double(imageCols - 1) && c.y + r <= Double(imageRows - 1)
            circle = [c.x, c.y, r]
            let done = counts.reduce(0) { $0 + ($1 >= settings.observationsNeeded ? 1 : 0) }
            coverage = counts.isEmpty ? 0 : Double(done) / Double(counts.count)
            if coverage >= settings.coverageDone {
                stop = .coverage
            } else if u.inView, (u.distance ?? 0) < settings.closeDistance + 0.05,
                      let share = u.goodDepthShare, share < settings.depthLostShare {
                lostRun += 1
                if lostRun >= settings.depthLostFrames { stop = .depthLost }
            } else {
                lostRun = 0
            }
        }
        circles.append(circle)
        if stop == nil, let t0 = startTimestamp, f.timestamp.isFinite, f.timestamp - t0 >= settings.maxSeconds {
            stop = .timeLimit
        }
        u.coverage = coverage
        u.stop = stop
        return u
    }
}

struct CloseupVideo {
    var name: String
    var data: Data
    var timestamps: [Double]     // capture-clock times of the video frames, in order
    var rows: Int
    var cols: Int
}

/// What the close-up step adds to the depth bundle.
struct CloseupRecording {
    var frames: [DepthBundleFrame]
    var circles: [[Double]?]         // one per frame
    var target: CloseupTarget
    var imageRows: Int
    var imageCols: Int
    var stopReason: String
    var coverage: Double
    var minDistance: Double?
    var settings: [String: Any]
    var tracking: String             // "vision" on the iPhone, "none" without video, "supplied" in tests
    var info: [String: Any] = [:]    // more top-level keys for the closeup section
    var video: CloseupVideo? = nil
}

extension CloseupRecording {
    init(tracker t: CloseupTracker, stopReason: String, tracking: String) {
        self.init(frames: t.frames, circles: t.circles, target: t.target, imageRows: t.imageRows, imageCols: t.imageCols,
                  stopReason: stopReason, coverage: t.coverage, minDistance: t.minDistance.isFinite ? t.minDistance : nil,
                  settings: t.settings.asDictionary, tracking: tracking)
    }
}

// MARK: ARKit reference pass (after the AVF close-up: the same scene with ARKit poses)

/// Decides which ARKit frames of the reference pass to keep and when the pass ends. ARKit and the
/// AVFoundation LiDAR camera cannot run together, so the pass runs right after the AVF close-up: the
/// user moves back to about 25 cm (world tracking needs that motion to start, and the scene is seen
/// from the burst distance), then slowly in to about 12 cm (the distances the AVF close-up saw). On
/// the PC, the AVF video frames are registered against these frames to give the AVF close-up ARKit
/// poses. The distance is the median depth of the frame's centre; only frames with normal tracking
/// count toward the stop rule.
struct ArkitReferencePass {
    struct Settings {
        var depthStep = 6                // keep every 6th ARKit depth frame (10 a second at 60 Hz)
        var videoStep = 2                // every 2nd camera image goes into the video (30 a second)
        var backDistance = 0.22
        var nearDistance = 0.13
        var holdSeconds = 0.5
        var maxSeconds = 12.0

        var asDictionary: [String: Any] {
            ["depth_step": depthStep, "video_step": videoStep, "back_distance_m": backDistance,
             "near_distance_m": nearDistance, "hold_seconds": holdSeconds, "max_seconds": maxSeconds]
        }
    }

    enum Stop: String {
        case distanceReached = "distance_reached"
        case timeLimit = "time_limit"
    }

    struct Update {
        var distance: Double? = nil
        var tracking: String? = nil
        var reachedBack = false
        var near = false
        var kept = false
        var stop: Stop? = nil
    }

    let settings: Settings
    private(set) var frames: [DepthBundleFrame] = []
    private(set) var seen = 0
    private(set) var minDistance = Double.infinity
    private(set) var maxDistance = 0.0
    private(set) var reachedBack = false
    private(set) var stop: Stop?
    private var startTimestamp: Double?
    private var nearSince: Double?

    init(settings: Settings = Settings()) {
        self.settings = settings
    }

    /// Every ARKit depth frame of the pass, in order.
    mutating func add(_ f: DepthBundleFrame) -> Update {
        var u = Update()
        u.tracking = f.trackingState
        guard stop == nil else {
            u.reachedBack = reachedBack
            u.stop = stop
            return u
        }
        seen += 1
        if startTimestamp == nil { startTimestamp = f.timestamp }
        if (seen - 1) % settings.depthStep == 0 {
            frames.append(f)
            u.kept = true
        }
        let tracked = f.trackingState == nil || f.trackingState == "normal"
        if let d = DepthBundleWriter.centreStats(f).distanceM {
            u.distance = d
            minDistance = min(minDistance, d)
            maxDistance = max(maxDistance, d)
            if tracked && d >= settings.backDistance { reachedBack = true }
            if tracked && reachedBack && d <= settings.nearDistance {
                if nearSince == nil { nearSince = f.timestamp }
                u.near = true
            } else {
                nearSince = nil
            }
        } else {
            nearSince = nil
        }
        if let t0 = nearSince, f.timestamp - t0 >= settings.holdSeconds {
            stop = .distanceReached
        } else if let t0 = startTimestamp, f.timestamp.isFinite, f.timestamp - t0 >= settings.maxSeconds {
            stop = .timeLimit
        }
        u.reachedBack = reachedBack
        u.stop = stop
        return u
    }
}

/// What the ARKit reference pass adds to the depth bundle ("arkit_reference").
struct ArkitReferenceRecording {
    var frames: [DepthBundleFrame]
    var imageRows: Int
    var imageCols: Int
    var stopReason: String
    var minDistance: Double?
    var maxDistance: Double?
    var settings: [String: Any]
    var secondsAfterCloseup: Double? = nil
    var video: CloseupVideo? = nil
    // One entry per video frame (video.timestamps), from the ARFrame the image came from.
    var videoPoses: [[[Double]]] = []
    var videoIntrinsics: [[[Double]]] = []
    var videoTracking: [String?] = []
    var info: [String: Any] = [:]
}

extension ArkitReferenceRecording {
    init(pass p: ArkitReferencePass, stopReason: String, imageRows: Int, imageCols: Int) {
        self.init(frames: p.frames, imageRows: imageRows, imageCols: imageCols, stopReason: stopReason,
                  minDistance: p.minDistance.isFinite ? p.minDistance : nil,
                  maxDistance: p.maxDistance > 0 ? p.maxDistance : nil,
                  settings: p.settings.asDictionary)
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

/// A line in the iPhone's system log (Console or idevicesyslog, process StrayScanner), for checking
/// the camera and the close-up step on a device.
func avfLog(_ message: String) {
    NSLog("AVFDepth: %@", message)
}

/// Close-up recording state, used on the camera's data queue only.
private final class ActiveCloseup {
    let tracker: WoundTracker
    let imageRows: Int
    let imageCols: Int
    let fallbackIntrinsics: [[Double]]
    let withVideo: Bool
    var writer: CloseupVideoWriter?
    var videoTried = false
    var depthCount = 0
    var keptCount = 0
    var visionCount = 0
    var trackedCount = 0
    var intrinsicsSources: [String: Int] = [:]
    var lastLog = CACurrentMediaTime()

    init(tracker: WoundTracker, imageRows: Int, imageCols: Int, fallbackIntrinsics: [[Double]], withVideo: Bool) {
        self.tracker = tracker
        self.imageRows = imageRows
        self.imageCols = imageCols
        self.fallbackIntrinsics = fallbackIntrinsics
        self.withVideo = withVideo
    }

    var info: [String: Any] {
        var i: [String: Any] = [
            "tracking": withVideo ? "vision" : "none",
            "depth_source": "builtInLiDARDepthCamera.stream.unfiltered",
            "stream_depth_frames_seen": depthCount,
            "kept_depth_frames": keptCount,
            "vision_frames": visionCount,
            "vision_tracked_frames": trackedCount,
            "vision_errors": tracker.errorCount,
            "video_frames": writer?.timestamps.count ?? 0,
            "intrinsics_sources": intrinsicsSources,
        ]
        if let best = intrinsicsSources.max(by: { $0.value < $1.value }) { i["intrinsics_source"] = best.key }
        if let e = tracker.lastError { i["vision_last_error"] = e }
        return i
    }
}

/// Owns the capture session and its outputs and reports on the main queue. Kept apart from the
/// view controller so the AVFoundation delegate callbacks are not main-actor isolated (as in
/// Apple's sample "Capturing depth using the LiDAR camera", which also pairs the video and depth
/// streams with AVCaptureDataOutputSynchronizer next to the photo output).
final class LiDARCamera: NSObject, AVCapturePhotoCaptureDelegate, AVCaptureDepthDataOutputDelegate,
                         AVCaptureDataOutputSynchronizerDelegate {
    enum Setup {
        case ready(formatInfo: [String: Any])
        case unsupported
        case denied
        case failed(String)
    }

    /// The close-up keeps every 2nd streamed depth frame (about 15 a second from the 30 Hz stream)
    /// and every video frame.
    static let closeupDepthStep = 2

    let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private let depthOutput = AVCaptureDepthDataOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private var synchronizer: AVCaptureDataOutputSynchronizer?
    private let sessionQueue = DispatchQueue(label: "avfdepth.session")
    private let dataQueue = DispatchQueue(label: "avfdepth.data", qos: .userInitiated)
    private var configured = false          // sessionQueue only
    private var formatInfo: [String: Any] = [:]
    // Set while configuring, before the session runs.
    private var videoRows = 1440
    private var videoCols = 1920
    private var withVideoOutput = false
    private var lastStreamTime: CFTimeInterval = 0   // dataQueue only
    private var closeup: ActiveCloseup?              // dataQueue only

    var onShot: ((LiDARShot) -> Void)?
    var onStreamDepth: ((DepthBundleFrame, CGImage?) -> Void)?
    /// Kept close-up depth frames, with the wound centre Vision found in the matching video frame
    /// (captured-image pixels; nil when it lost the wound or had no video frame).
    var onCloseupDepth: ((DepthBundleFrame, (x: Double, y: Double)?) -> Void)?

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

    /// Stops the session and runs `done` on the main queue once it has stopped (so ARKit can take
    /// the camera).
    func stop(_ done: @escaping () -> Void) {
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
            DispatchQueue.main.async { done() }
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
                    avfLog("camera setup failed: \(error.localizedDescription)")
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
        // Raw stream depth: the close-up records it, and the preview shows its holes.
        depthOutput.isFilteringEnabled = false
        depthOutput.alwaysDiscardsLateDepthData = true
        var withVideo = false
        if session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            if let connection = videoOutput.connection(with: .video), connection.isCameraIntrinsicMatrixDeliverySupported {
                connection.isCameraIntrinsicMatrixDeliveryEnabled = true
            }
            withVideo = true
        } else {
            depthOutput.setDelegate(self, callbackQueue: dataQueue)
        }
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
        if withVideo {
            let sync = AVCaptureDataOutputSynchronizer(dataOutputs: [videoOutput, depthOutput])
            sync.setDelegate(self, queue: dataQueue)
            synchronizer = sync
        }
        withVideoOutput = withVideo

        let v = LiDARCamera.size(format.formatDescription)
        let d = LiDARCamera.size(depthFormat.formatDescription)
        videoRows = Int(v.height)
        videoCols = Int(v.width)
        var info: [String: Any] = [
            "video_format": "\(v.width)x\(v.height) \(fourCC(CMFormatDescriptionGetMediaSubType(format.formatDescription)))",
            "video_size": [Int(v.height), Int(v.width)],
            "stream_depth_format": "\(d.width)x\(d.height) \(fourCC(CMFormatDescriptionGetMediaSubType(depthFormat.formatDescription)))",
            "stream_depth_filtered": false,
            "closeup_streams": withVideo ? "video and depth, synchronized" : "depth only (no video output)",
            "photo_quality_prioritization": "quality",
        ]
        if #available(iOS 16.0, *) {
            let m = photoOutput.maxPhotoDimensions
            info["photo_max_dimensions"] = [Int(m.height), Int(m.width)]
        }
        formatInfo = info
        avfLog("camera ready: video \(info["video_format"] ?? "?"), stream depth \(info["stream_depth_format"] ?? "?"), " +
               "\(info["closeup_streams"] ?? "?"), photo depth \(photoOutput.isDepthDataDeliveryEnabled)")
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

    // MARK: Streams (data queue)

    func dataOutputSynchronizer(_ synchronizer: AVCaptureDataOutputSynchronizer,
                                didOutput synchronizedDataCollection: AVCaptureSynchronizedDataCollection) {
        var depth: AVDepthData?
        var depthTime = CMTime.invalid
        if let d = synchronizedDataCollection.synchronizedData(for: depthOutput) as? AVCaptureSynchronizedDepthData,
           !d.depthDataWasDropped {
            depth = d.depthData
            depthTime = d.timestamp
        }
        var video: CMSampleBuffer?
        if let v = synchronizedDataCollection.synchronizedData(for: videoOutput) as? AVCaptureSynchronizedSampleBufferData,
           !v.sampleBufferWasDropped {
            video = v.sampleBuffer
        }
        handle(depth: depth, timestamp: depthTime, video: video)
    }

    /// Only used when the video output could not be added (no synchronizer then).
    func depthDataOutput(_ output: AVCaptureDepthDataOutput, didOutput depthData: AVDepthData,
                         timestamp: CMTime, connection: AVCaptureConnection) {
        handle(depth: depthData, timestamp: timestamp, video: nil)
    }

    private func handle(depth: AVDepthData?, timestamp: CMTime, video: CMSampleBuffer?) {
        if let c = closeup { recordCloseup(c, depth: depth, timestamp: timestamp, video: video) }
        // Preview and distance guidance, about 10 times a second.
        guard let depth else { return }
        let now = CACurrentMediaTime()
        guard now - lastStreamTime >= 0.1 else { return }
        lastStreamTime = now
        guard let made = makeStreamFrame(depth, timestamp: timestamp, video: video,
                                         imageRows: videoRows, imageCols: videoCols, fallback: nil) else { return }
        let image = LiDARCamera.greyImage(made.frame)
        DispatchQueue.main.async { self.onStreamDepth?(made.frame, image) }
    }

    private func recordCloseup(_ c: ActiveCloseup, depth: AVDepthData?, timestamp: CMTime, video: CMSampleBuffer?) {
        let pixels = video.flatMap { CMSampleBufferGetImageBuffer($0) }
        if let video, let pb = pixels {
            if c.writer == nil && !c.videoTried {
                c.videoTried = true
                c.writer = CloseupVideoWriter(width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))
                avfLog("close-up video \(c.writer == nil ? "could not start" : "started") (\(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)))")
            }
            c.writer?.append(pb, timestamp: CMSampleBufferGetPresentationTimeStamp(video).seconds)
        }
        guard let depth else { return }
        c.depthCount += 1
        guard (c.depthCount - 1) % LiDARCamera.closeupDepthStep == 0,
              let made = makeStreamFrame(depth, timestamp: timestamp, video: video, imageRows: c.imageRows,
                                         imageCols: c.imageCols, fallback: c.fallbackIntrinsics) else { return }
        c.intrinsicsSources[made.source, default: 0] += 1
        c.keptCount += 1
        var centre: (x: Double, y: Double)?
        if let pb = pixels {
            c.visionCount += 1
            centre = c.tracker.track(pb)
            if centre != nil { c.trackedCount += 1 }
        }
        let now = CACurrentMediaTime()
        if now - c.lastLog >= 1 {
            c.lastLog = now
            let at = centre.map { String(format: "(%.0f, %.0f)", $0.x, $0.y) } ?? "lost"
            avfLog("close-up: \(c.keptCount) depth frames (\(made.frame.cols)x\(made.frame.rows), intrinsics from \(made.source)), " +
                   "video \(c.writer?.timestamps.count ?? 0) frames, wound \(at), Vision confidence " +
                   String(format: "%.2f", c.tracker.lastConfidence) + ", errors \(c.tracker.errorCount)")
        }
        DispatchQueue.main.async { self.onCloseupDepth?(made.frame, centre) }
    }

    /// A streamed depth frame with intrinsics for an image of imageCols x imageRows pixels, and where
    /// they came from: the depth's own calibration, the video frame's intrinsic matrix, `fallback`,
    /// or none (identity, which FrameGeometry refuses).
    private func makeStreamFrame(_ depth: AVDepthData, timestamp: CMTime, video: CMSampleBuffer?,
                                 imageRows: Int, imageCols: Int,
                                 fallback: [[Double]]?) -> (frame: DepthBundleFrame, source: String)? {
        let converted = depth.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        guard let packed = packPixelBuffer(converted.depthDataMap, plane: nil, bytesPerPixel: 4),
              packed.cols >= packed.rows else { return nil }
        let size = (cols: imageCols, rows: imageRows)
        var k: [[Double]]?
        var source = "none"
        if let calibration = depth.cameraCalibrationData {
            let ref = calibration.intrinsicMatrixReferenceDimensions
            k = try? DepthBundleWriter.scaleIntrinsics(DepthBundleWriter.matrixRows(calibration.intrinsicMatrix),
                                                       reference: (cols: Int(ref.width), rows: Int(ref.height)), to: size)
            if k != nil { source = "stream_depth_calibration" }
        }
        if k == nil, let video, let pb = CMSampleBufferGetImageBuffer(video),
           let data = CMGetAttachment(video, key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
                                      attachmentModeOut: nil) as? Data,
           data.count >= MemoryLayout<simd_float3x3>.size {
            let m = data.withUnsafeBytes { $0.loadUnaligned(as: simd_float3x3.self) }
            k = try? DepthBundleWriter.scaleIntrinsics(DepthBundleWriter.matrixRows(m),
                                                       reference: (cols: CVPixelBufferGetWidth(pb), rows: CVPixelBufferGetHeight(pb)),
                                                       to: size)
            if k != nil { source = "video_intrinsic_matrix" }
        }
        if k == nil, let fallback {
            k = fallback
            source = "burst_photo"
        }
        let frame = DepthBundleFrame(depth: packed.data, confidence: nil, rows: packed.rows, cols: packed.cols,
                                     timestamp: timestamp.seconds, intrinsics: k ?? [[1, 0, 0], [0, 1, 0], [0, 0, 1]],
                                     cameraToWorld: DepthBundleFrame.noPose, trackingState: nil)
        return (frame, source)
    }

    // MARK: Close-up recording

    /// Starts recording the close-up: Vision follows the wound marked at `centre` (captured-image
    /// pixels, radius `radius`), kept depth frames arrive through onCloseupDepth, and the video
    /// frames go into an HEVC file. `fallbackIntrinsics` (the burst photo's, for the captured-image
    /// size) are used only when a streamed frame comes without calibration.
    func beginCloseup(centre: (x: Double, y: Double), radius: Double, imageRows: Int, imageCols: Int,
                      fallbackIntrinsics: [[Double]]) {
        dataQueue.async {
            self.closeup?.writer?.cancel()
            let tracker = WoundTracker(centre: centre, radius: radius, imageRows: imageRows, imageCols: imageCols)
            self.closeup = ActiveCloseup(tracker: tracker, imageRows: imageRows, imageCols: imageCols,
                                         fallbackIntrinsics: fallbackIntrinsics, withVideo: self.withVideoOutput)
            avfLog(String(format: "close-up started: wound at (%.0f, %.0f), radius %.0f px, image %dx%d",
                          centre.x, centre.y, radius, imageCols, imageRows))
        }
    }

    /// Stops recording; `done` gets the video (nil when not kept or not written) and facts for the
    /// closeup section of meta.json, on the main queue.
    func endCloseup(keepVideo: Bool, done: @escaping (CloseupVideo?, [String: Any]) -> Void) {
        dataQueue.async {
            guard let c = self.closeup else {
                DispatchQueue.main.async { done(nil, [:]) }
                return
            }
            self.closeup = nil
            let info = c.info
            avfLog("close-up ended: \(info)")
            guard keepVideo, let writer = c.writer else {
                c.writer?.cancel()
                DispatchQueue.main.async { done(nil, info) }
                return
            }
            writer.finish { data in
                let video = data.map {
                    CloseupVideo(name: "closeup/video.mp4", data: $0, timestamps: writer.timestamps,
                                 rows: writer.rows, cols: writer.cols)
                }
                avfLog("close-up video: \(data?.count ?? 0) bytes, \(writer.timestamps.count) frames")
                DispatchQueue.main.async { done(video, info) }
            }
        }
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

/// Follows the marked wound in the camera's video frames with Vision's object tracker, because
/// AVFoundation gives no camera poses. Only the tracked box's centre is used: the circle's size
/// comes from the measured depth (CloseupTracker).
final class WoundTracker {
    static let minConfidence: Float = 0.3

    private let handler = VNSequenceRequestHandler()
    private var observation: VNDetectedObjectObservation
    private let imageRows: Int
    private let imageCols: Int
    private(set) var lastConfidence: Float = 0
    private(set) var errorCount = 0
    private(set) var lastError: String?

    /// `centre` and `radius` in pixels of an image of imageCols x imageRows (the frames given to
    /// track(_:) may be any size with the same aspect ratio). The box is a little larger than the
    /// marked circle so the tracker also sees the rim.
    init(centre: (x: Double, y: Double), radius: Double, imageRows: Int, imageCols: Int) {
        self.imageRows = imageRows
        self.imageCols = imageCols
        let half = max(radius * 1.5, 32)
        let w = Double(imageCols), h = Double(imageRows)
        // Vision's normalised coordinates start at the bottom left.
        let rect = CGRect(x: (centre.x + 0.5 - half) / w, y: 1 - (centre.y + 0.5 + half) / h,
                          width: 2 * half / w, height: 2 * half / h)
        let box = rect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        observation = VNDetectedObjectObservation(boundingBox: box.isNull || box.isEmpty
                                                  ? CGRect(x: 0.45, y: 0.45, width: 0.1, height: 0.1) : box)
    }

    /// The wound centre in captured-image pixels, or nil when the tracker is unsure or fails.
    func track(_ pixels: CVPixelBuffer) -> (x: Double, y: Double)? {
        let request = VNTrackObjectRequest(detectedObjectObservation: observation)
        request.trackingLevel = .accurate
        do {
            try handler.perform([request], on: pixels, orientation: .up)
        } catch {
            errorCount += 1
            lastError = error.localizedDescription
            return nil
        }
        guard let result = request.results?.first as? VNDetectedObjectObservation else { return nil }
        observation = result
        lastConfidence = result.confidence
        guard result.confidence >= WoundTracker.minConfidence else { return nil }
        let b = result.boundingBox
        return (Double(b.midX) * Double(imageCols) - 0.5, Double(1 - b.midY) * Double(imageRows) - 0.5)
    }
}

// MARK: - Capture screen

/// Settings switch for the close-up step after each capture (on unless turned off).
enum CloseupSetting {
    static let key = "CloseupStepEnabled"
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}


/// Settings switch for the ARKit reference pass after a recorded close-up (on unless turned off).
enum ArkitReferenceSetting {
    static let key = "ArkitReferenceEnabled"
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
    /// Simulator test only: run the pass without ARKit, fed through process(arkitFrame:).
    static var simulated = false
    static var supported: Bool {
        ARWorldTrackingConfiguration.isSupported && ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    }
}

private func trackingString(_ state: ARCamera.TrackingState) -> String {
    switch state {
    case .normal:
        return "normal"
    case .notAvailable:
        return "not_available"
    case .limited(let reason):
        switch reason {
        case .initializing: return "limited:initializing"
        case .excessiveMotion: return "limited:excessive_motion"
        case .insufficientFeatures: return "limited:insufficient_features"
        case .relocalizing: return "limited:relocalizing"
        @unknown default: return "limited:other"
        }
    }
}

/// ARKit reference pass state, main queue only.
private final class ActiveArkitPass {
    var pass = ArkitReferencePass()
    let onDevice: Bool
    let lastCloseupTimestamp: Double?
    var writer: CloseupVideoWriter?
    var videoTried = false
    var arFrames = 0
    var poses: [[[Double]]] = []
    var intrinsics: [[[Double]]] = []
    var tracking: [String?] = []
    var imageRows = 1440
    var imageCols = 1920
    var firstTimestamp: Double?
    var trackingCounts: [String: Int] = [:]
    var buttonDone = false
    var lastLog = 0

    init(onDevice: Bool, lastCloseupTimestamp: Double?) {
        self.onDevice = onDevice
        self.lastCloseupTimestamp = lastCloseupTimestamp
    }
}

private struct FinishedCapture {
    let frames: [DepthBundleFrame]
    let photoIndex: Int
    let photo: CapturedImagePlanes
    let created: Date
    let extra: [String: Any]
    let source: CaptureSource
}

private enum CaptureStage {
    case idle, burst, marking, closeup, arkit, saving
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

    private var burst = PhotoBurst<CapturedImagePlanes>()
    private var burstNumber = 0
    private var burstInfo: [String: Any] = [:]   // from the first photo of the burst
    private var burstStarted = Date()
    private var burstFiltered = false
    private var busy = false            // from the shutter press until the capture is written
    private var buttonOn = false        // RecordButton's own pressed/idle state
    private var lastGuidance = Date.distantPast
    private var statusUntil = Date.distantPast
    private var savedCount = 0
    private let writeQueue = DispatchQueue(label: "avfdepth.write", qos: .userInitiated)

    private var stage = CaptureStage.idle
    private var pendingCapture: FinishedCapture?
    private var tracker: CloseupTracker?
    private var closeupUpdates = 0
    private var markedOn = "photo"
    private var lastStreamFrame: DepthBundleFrame?
    private var lastStreamAt = Date.distantPast
    // Captured-image size of the close-up: the video frames (the photos have the same size on the iPhone).
    private var imageRows = 1440
    private var imageCols = 1920
    private let overlay = CloseupOverlay()
    private var pendingCloseup: CloseupRecording?
    private var arkit: ActiveArkitPass?
    private var arSession: ARSession?
    private var renderer: CameraRenderer?

    @IBOutlet private var rgbView: MetalView!
    @IBOutlet private var depthView: MetalView!
    @IBOutlet private var recordButton: RecordButton!
    @IBOutlet private var timeLabel: UILabel!
    @IBOutlet weak var fpsButton: UIButton!
    var dismissFunction: Optional<() -> Void> = Optional.none

    func setDismissFunction(_ fn: Optional<() -> Void>) {
        self.dismissFunction = fn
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
        camera.onCloseupDepth = { [weak self] frame, centre in self?.process(closeupDepth: frame, centre: centre) }

        recordButton.setCallback { (pressed: Bool) in
            self.shutterButtonChanged(pressed)
        }
        fpsButton.layer.masksToBounds = true
        fpsButton.layer.cornerRadius = 12.0
        fpsButton.isHidden = true   // shown as Skip / Done during the close-up step

        // Over both camera views (the xib's RGBView sits above DepthView), below the buttons and label.
        overlay.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(overlay, aboveSubview: rgbView)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: rgbView.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: rgbView.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: rgbView.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: rgbView.bottomAnchor),
        ])
        overlay.onMarked = { [weak self] centre, edge in
            self?.overlayMarked(centre: centre, edge: edge)
        }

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
        arSession?.pause()
    }

    override func viewWillDisappear(_ animated: Bool) {
        if stage == .marking || stage == .closeup {
            finishCloseup(reason: "left_screen", keepVideo: false)
        } else if stage == .arkit {
            finishArkit(reason: "left_screen", restartCamera: false)
        }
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
                if let size = info["video_size"] as? [Int], size.count == 2, size[0] > 0, size[1] > 0 {
                    self.imageRows = size[0]
                    self.imageCols = size[1]
                }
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
        guard pressed else {
            // Pressing the button again during the close-up step or the ARKit pass ends it.
            if stage == .marking {
                finishCloseup(reason: "skipped")
            } else if stage == .closeup {
                finishCloseup(reason: "user_done")
            } else if stage == .arkit {
                fpsButtonTapped()
            }
            return
        }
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

    /// Starts a burst of photos (Settings: photos per capture); false while a capture is under way
    /// (including its close-up step). Internal rather than private so the Simulator test can drive a
    /// capture with synthetic photos through process(photoDepth:photo:).
    @discardableResult
    func requestCapture() -> Bool {
        let count = LiDARSettings.photosPerCapture
        guard !busy, burst.start(count: count) else { return false }
        busy = true
        stage = .burst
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
            finishBurst(frames: frames, photoIndex: photoIndex, photo: image)
        case .photoUnavailable:
            captureWritten(.failure(DepthBundleError("unsupported camera image format")))
        case .failed(let message):
            captureWritten(.failure(DepthBundleError(message)))
        case .ignored:
            break
        }
    }

    private func finishBurst(frames: [DepthBundleFrame], photoIndex: Int, photo: CapturedImagePlanes) {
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
        if CloseupSetting.enabled {
            startMarking(capture)
        } else {
            write(capture, closeup: nil, note: "off")
        }
    }

    // MARK: - Close-up step

    private func startMarking(_ capture: FinishedCapture) {
        pendingCapture = capture
        stage = .marking
        if rgbView.isHidden { viewTapped() }     // mark on the camera image, not the depth view
        overlay.showMarking()
        setButtonTitle("Skip")
        fpsButton.isHidden = false
        showStatus("Tap wound centre,\ndrag to its edge", seconds: 600)
    }

    /// Captured-image pixel under a point of the overlay, which covers the camera view exactly.
    /// With the camera running, the preview layer converts (it knows the crop of aspect fill and
    /// the rotation); otherwise (Simulator) the same mapping is computed by hand.
    private func imagePoint(_ p: CGPoint) -> (x: Double, y: Double) {
        if cameraReady, let layer = previewLayer {
            let d = layer.captureDevicePointConverted(fromLayerPoint: p)
            return (Double(d.x) * Double(imageCols) - 0.5, Double(d.y) * Double(imageRows) - 0.5)
        }
        return fillImagePoint(p)
    }

    private func viewPoint(_ q: (x: Double, y: Double)) -> CGPoint {
        if cameraReady, let layer = previewLayer {
            return layer.layerPointConverted(fromCaptureDevicePoint: CGPoint(x: (q.x + 0.5) / Double(imageCols),
                                                                            y: (q.y + 0.5) / Double(imageRows)))
        }
        return fillViewPoint(q)
    }

    /// The landscape image turned 90 degrees clockwise to portrait and scaled to fill the view,
    /// centred: scale and offset of the portrait image in view points.
    private func fillGeometry() -> (s: Double, ox: Double, oy: Double) {
        let w = Double(max(overlay.bounds.width, 1)), h = Double(max(overlay.bounds.height, 1))
        let s = max(w / Double(imageRows), h / Double(imageCols))
        return (s, (w - Double(imageRows) * s) / 2, (h - Double(imageCols) * s) / 2)
    }

    private func fillViewPoint(_ q: (x: Double, y: Double)) -> CGPoint {
        let f = fillGeometry()
        let px = Double(imageRows) - 1 - q.y, py = q.x          // portrait pixel
        return CGPoint(x: f.ox + (px + 0.5) * f.s, y: f.oy + (py + 0.5) * f.s)
    }

    private func fillImagePoint(_ p: CGPoint) -> (x: Double, y: Double) {
        let f = fillGeometry()
        let px = (Double(p.x) - f.ox) / f.s - 0.5, py = (Double(p.y) - f.oy) / f.s - 0.5
        return (py, Double(imageRows) - 1 - px)
    }

    private func viewRadius(_ c: (x: Double, y: Double), _ r: Double) -> CGFloat {
        let a = viewPoint(c), b = viewPoint((x: c.x, y: c.y + r))
        return hypot(b.x - a.x, b.y - a.y)
    }

    /// Without the system button's title fade, which left it blank right after being shown.
    private func setButtonTitle(_ title: String) {
        UIView.performWithoutAnimation {
            fpsButton.setTitle(title, for: .normal)
            fpsButton.layoutIfNeeded()
        }
    }

    private func overlayMarked(centre: CGPoint, edge: CGPoint) {
        let c = imagePoint(centre), e = imagePoint(edge)
        let byHand = fillImagePoint(centre)
        avfLog(String(format: "mark at view (%.0f, %.0f): image (%.1f, %.1f) from the preview layer, (%.1f, %.1f) by hand; edge (%.1f, %.1f)",
                      centre.x, centre.y, c.x, c.y, byHand.x, byHand.y, e.x, e.y))
        markTarget(centre: c, edge: e)
    }

    /// Depth frames to mark on: the latest streamed frame (what the camera view shows now) when it is
    /// fresh and has intrinsics, then the first photo's depth.
    private func markingFrames(_ capture: FinishedCapture) -> [(frame: DepthBundleFrame, from: String)] {
        var out: [(frame: DepthBundleFrame, from: String)] = []
        if let s = lastStreamFrame, Date().timeIntervalSince(lastStreamAt) < 1, s.intrinsics[0][0] > 1 {
            out.append((s, "stream"))
        }
        var f = capture.frames[capture.photoIndex]
        if let k = try? DepthBundleWriter.scaleIntrinsics(f.intrinsics, reference: (cols: capture.photo.cols, rows: capture.photo.rows),
                                                          to: (cols: imageCols, rows: imageRows)) {
            f.intrinsics = k
        }
        out.append((f, "photo"))
        return out
    }

    /// The wound marked in captured-image pixels; starts the close-up recording. Internal for the
    /// Simulator test.
    @discardableResult
    func markTarget(centre: (x: Double, y: Double), edge: (x: Double, y: Double)) -> Bool {
        guard stage == .marking, let capture = pendingCapture else { return false }
        var marked: (target: CloseupTarget, from: String)?
        for source in markingFrames(capture) {
            if let t = CloseupTarget.mark(frame: source.frame, imageRows: imageRows, imageCols: imageCols,
                                          centre: centre, edge: edge) {
                marked = (t, source.from)
                break
            }
        }
        guard let marked else {
            showStatus("No depth there.\nTap the wound again", seconds: 600)
            overlay.showMarking()
            return false
        }
        let target = marked.target
        markedOn = marked.from
        tracker = CloseupTracker(target: target, imageRows: imageRows, imageCols: imageCols)
        closeupUpdates = 0
        stage = .closeup
        setButtonTitle("Done")
        overlay.showTracking(centre: viewPoint(target.centreImage),
                             radius: viewRadius(target.centreImage, target.radiusImage), progress: 0)
        showStatus("Move slowly toward\nthe circle", seconds: 600)
        avfLog(String(format: "marked on %@ depth: centre (%.1f, %.1f) px, %.1f cm away, radius %.1f mm (%.0f px)",
                      markedOn, target.centreImage.x, target.centreImage.y, simd_length(target.centre) * 100,
                      target.radius * 1000, target.radiusImage))
        if cameraReady {
            let photoFrame = capture.frames[capture.photoIndex]
            let photoK = (try? DepthBundleWriter.scaleIntrinsics(photoFrame.intrinsics,
                                                                 reference: (cols: capture.photo.cols, rows: capture.photo.rows),
                                                                 to: (cols: imageCols, rows: imageRows))) ?? photoFrame.intrinsics
            camera.beginCloseup(centre: target.centreImage, radius: target.radiusImage, imageRows: imageRows,
                                imageCols: imageCols, fallbackIntrinsics: photoK)
        }
        return true
    }

    /// One kept close-up depth frame and where Vision saw the wound centre in the matching video
    /// frame (captured-image pixels; nil when lost). Internal for the Simulator test, which supplies
    /// the centre itself.
    func process(closeupDepth frame: DepthBundleFrame, centre: (x: Double, y: Double)?) {
        guard stage == .closeup, tracker != nil else { return }
        let update = tracker!.add(frame, centre: centre)
        closeupUpdates += 1
        if let c = update.centreImage, let r = update.radiusImage {
            overlay.showTracking(centre: viewPoint(c), radius: viewRadius(c, r), progress: update.coverage)
        } else {
            overlay.showLost()
        }
        showStatus(closeupHint(update), seconds: 600)
        if closeupUpdates % 15 == 1 {
            let distance = update.distance.map { String(format: "%.1f cm", $0 * 100) } ?? "no depth"
            let share = update.goodDepthShare.map { String(format: "%.0f%%", $0 * 100) } ?? "-"
            avfLog("close-up update \(closeupUpdates): \(distance), covered \(Int((update.coverage * 100).rounded()))%, " +
                   "tracked \(update.tracked), in view \(update.inView), good depth \(share)")
        }
        if let stop = update.stop {
            finishCloseup(reason: stop.rawValue)
        }
    }

    private func closeupHint(_ u: CloseupTracker.Update) -> String {
        let distance = u.distance.map { String(format: "%.1f cm", $0 * 100) } ?? "--"
        let line = "\(distance)  covered \(Int((u.coverage * 100).rounded()))%"
        let hint: String
        if !u.tracked || !u.inView {
            hint = "keep the circle in view"
        } else if let share = u.goodDepthShare, share < 0.5, (u.distance ?? 0) < 0.2 {
            hint = "too close, move back a bit"
        } else if !u.close {
            hint = "move slowly closer"
        } else {
            hint = "hold here, move gently"
        }
        return line + "\n" + hint
    }

    /// Ends the marking or close-up stage and writes the capture (with whatever the close-up recorded).
    private func finishCloseup(reason: String, keepVideo: Bool = true) {
        guard stage == .marking || stage == .closeup, let capture = pendingCapture else { return }
        let recordingOnCamera = stage == .closeup && cameraReady
        pendingCapture = nil
        stage = .saving
        overlay.hide()
        fpsButton.isHidden = true
        let recorded = tracker
        tracker = nil
        avfLog("close-up step ended: \(reason), \(recorded?.frames.count ?? 0) depth frames")
        guard let recorded, !recorded.frames.isEmpty else {
            if recordingOnCamera { camera.endCloseup(keepVideo: false) { _, _ in } }
            write(capture, closeup: nil, note: reason)
            return
        }
        var recording = CloseupRecording(tracker: recorded, stopReason: reason,
                                         tracking: recordingOnCamera ? "vision" : "supplied")
        recording.info["marked_on"] = markedOn
        let next = reason == "left_screen" ? "left_screen" : nil
        guard recordingOnCamera else {
            afterCloseup(capture, recording, onDevice: false, skipPass: next)
            return
        }
        showStatus("Saving video...", seconds: 30)
        // Holds on to the controller until the capture is written, even if the screen has closed.
        camera.endCloseup(keepVideo: keepVideo) { video, info in
            recording.video = video
            if let t = info["tracking"] as? String { recording.tracking = t }
            for (k, v) in info where k != "tracking" { recording.info[k] = v }
            self.afterCloseup(capture, recording, onDevice: true, skipPass: next)
        }
    }

    // MARK: - ARKit reference pass

    /// After a close-up with frames: the ARKit reference pass, or straight to saving.
    private func afterCloseup(_ capture: FinishedCapture, _ recording: CloseupRecording, onDevice: Bool, skipPass: String?) {
        if let skipPass {
            write(capture, closeup: recording, note: "recorded", arkitStep: skipPass)
        } else if !ArkitReferenceSetting.enabled {
            write(capture, closeup: recording, note: "recorded", arkitStep: "off")
        } else if ArkitReferenceSetting.simulated {
            startArkitPass(capture, recording, onDevice: false)
        } else if onDevice && ArkitReferenceSetting.supported {
            startArkitPass(capture, recording, onDevice: true)
        } else {
            write(capture, closeup: recording, note: "recorded", arkitStep: "unsupported")
        }
    }

    private func startArkitPass(_ capture: FinishedCapture, _ recording: CloseupRecording, onDevice: Bool) {
        if rgbView.isHidden { viewTapped() }
        pendingCapture = capture
        pendingCloseup = recording
        let a = ActiveArkitPass(onDevice: onDevice, lastCloseupTimestamp: recording.frames.last?.timestamp)
        arkit = a
        stage = .arkit
        overlay.hide()
        setButtonTitle("Skip")
        fpsButton.isHidden = false
        showStatus("ARKit pass: starting\nthen move back to 25 cm", seconds: 600)
        avfLog("ARKit pass starting (\(onDevice ? "ARKit" : "simulated"))")
        guard onDevice else { return }
        cameraReady = false
        previewLayer?.isHidden = true
        camera.stop { [weak self] in
            guard let self, self.stage == .arkit, self.arkit === a else { return }
            if self.renderer == nil {
                self.renderer = CameraRenderer(rgbLayer: self.rgbView.layer, depthLayer: self.depthView.layer)
            }
            self.renderer?.renderMode = .rgb
            let session = self.arSession ?? ARSession()
            session.delegate = self
            self.arSession = session
            let config = ARWorldTrackingConfiguration()
            // Raw per-frame depth, as 3d_exporter records; not smoothedSceneDepth.
            config.frameSemantics.insert(.sceneDepth)
            session.run(config, options: [.resetTracking, .removeExistingAnchors])
        }
    }

    private func copyArkitDepth(_ frame: ARFrame) -> DepthBundleFrame? {
        guard let sd = frame.sceneDepth,
              CVPixelBufferGetPixelFormatType(sd.depthMap) == kCVPixelFormatType_DepthFloat32,
              let depth = packPixelBuffer(sd.depthMap, plane: nil, bytesPerPixel: 4) else { return nil }
        var confidence: Data? = nil
        if let cm = sd.confidenceMap,
           CVPixelBufferGetPixelFormatType(cm) == kCVPixelFormatType_OneComponent8,
           let c = packPixelBuffer(cm, plane: nil, bytesPerPixel: 1),
           c.rows == depth.rows, c.cols == depth.cols {
            confidence = c.data
        }
        return DepthBundleFrame(depth: depth.data, confidence: confidence, rows: depth.rows, cols: depth.cols,
                                timestamp: frame.timestamp,
                                intrinsics: DepthBundleWriter.matrixRows(frame.camera.intrinsics),
                                cameraToWorld: DepthBundleWriter.matrixRows(frame.camera.transform),
                                trackingState: trackingString(frame.camera.trackingState))
    }

    fileprivate func arkitFrame(_ frame: ARFrame) {
        guard stage == .arkit, let a = arkit, a.onDevice else { return }
        renderer?.render(frame: frame)
        let image = frame.capturedImage
        a.imageRows = CVPixelBufferGetHeight(image)
        a.imageCols = CVPixelBufferGetWidth(image)
        a.arFrames += 1
        if (a.arFrames - 1) % a.pass.settings.videoStep == 0 {
            if a.writer == nil && !a.videoTried {
                a.videoTried = true
                a.writer = CloseupVideoWriter(width: a.imageCols, height: a.imageRows)
                avfLog("ARKit pass video \(a.writer == nil ? "could not start" : "started") (\(a.imageCols)x\(a.imageRows))")
            }
            if let w = a.writer {
                let before = w.timestamps.count
                w.append(image, timestamp: frame.timestamp)
                if w.timestamps.count > before {
                    a.poses.append(DepthBundleWriter.matrixRows(frame.camera.transform))
                    a.intrinsics.append(DepthBundleWriter.matrixRows(frame.camera.intrinsics))
                    a.tracking.append(trackingString(frame.camera.trackingState))
                }
            }
        }
        // Copy now: holding on to ARFrames stalls the session.
        guard let depth = copyArkitDepth(frame) else { return }
        process(arkitFrame: depth)
    }

    /// One ARKit depth frame of the reference pass (or a synthetic one in the Simulator test).
    func process(arkitFrame frame: DepthBundleFrame) {
        guard stage == .arkit, let a = arkit else { return }
        if a.firstTimestamp == nil { a.firstTimestamp = frame.timestamp }
        a.trackingCounts[frame.trackingState ?? "none", default: 0] += 1
        let u = a.pass.add(frame)
        if u.reachedBack && !a.buttonDone {
            a.buttonDone = true
            setButtonTitle("Done")
        }
        showStatus(arkitHint(u), seconds: 600)
        if a.pass.seen - a.lastLog >= 60 || a.lastLog == 0 {
            a.lastLog = a.pass.seen
            let distance = u.distance.map { String(format: "%.1f cm", $0 * 100) } ?? "no depth"
            avfLog("ARKit pass: \(a.pass.seen) frames, \(a.pass.frames.count) kept, \(distance), tracking \(u.tracking ?? "-"), " +
                   "back reached \(u.reachedBack), video \(a.writer?.timestamps.count ?? 0) frames")
        }
        if let stop = u.stop { finishArkit(reason: stop.rawValue) }
    }

    private func arkitHint(_ u: ArkitReferencePass.Update) -> String {
        let distance = u.distance.map { String(format: "%.1f cm", $0 * 100) } ?? "--"
        guard u.tracking == nil || u.tracking == "normal" else {
            return "ARKit \(distance)  starting\nmove the iPhone back slowly"
        }
        if !u.reachedBack { return "ARKit \(distance)\nmove back to about 25 cm" }
        if u.near { return "ARKit \(distance)\nhold" }
        return "ARKit \(distance)\nnow move slowly in to 12 cm"
    }

    /// Ends the ARKit pass and writes the capture. Skipped or left passes are not saved.
    private func finishArkit(reason: String, error: String? = nil, restartCamera: Bool = true) {
        guard stage == .arkit, let a = arkit, let capture = pendingCapture, let closeup = pendingCloseup else { return }
        arkit = nil
        pendingCapture = nil
        pendingCloseup = nil
        stage = .saving
        fpsButton.isHidden = true
        if a.onDevice {
            arSession?.pause()
            if restartCamera {
                previewLayer?.isHidden = false
                // Gives ARKit a moment to release the camera.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.startCamera() }
            }
        }
        avfLog("ARKit pass ended: \(reason), \(a.pass.frames.count) depth frames kept of \(a.pass.seen), " +
               "video \(a.writer?.timestamps.count ?? 0) frames, tracking \(a.trackingCounts)" + (error.map { ", error \($0)" } ?? ""))
        let saved = reason != "skipped" && reason != "left_screen" && !a.pass.frames.isEmpty
        guard saved else {
            a.writer?.cancel()
            write(capture, closeup: closeup, note: "recorded", arkitStep: reason, arkitError: error)
            return
        }
        var rec = ArkitReferenceRecording(pass: a.pass, stopReason: reason, imageRows: a.imageRows, imageCols: a.imageCols)
        if let t0 = a.lastCloseupTimestamp, let t1 = a.firstTimestamp { rec.secondsAfterCloseup = t1 - t0 }
        rec.info = ["ar_frames_seen": a.pass.seen, "tracking_states": a.trackingCounts,
                    "source": a.onDevice ? "ARWorldTrackingConfiguration.sceneDepth" : "simulated"]
        guard let writer = a.writer else {
            write(capture, closeup: closeup, note: "recorded", arkit: rec, arkitStep: "recorded", arkitError: error)
            return
        }
        showStatus("Saving ARKit video...", seconds: 30)
        let poses = a.poses, intrinsics = a.intrinsics, tracking = a.tracking
        let base = rec
        writer.finish { data in
            DispatchQueue.main.async {
                var out = base
                if let data {
                    out.video = CloseupVideo(name: "arkit/video.mp4", data: data, timestamps: writer.timestamps,
                                             rows: writer.rows, cols: writer.cols)
                    let n = writer.timestamps.count
                    out.videoPoses = Array(poses.prefix(n))
                    out.videoIntrinsics = Array(intrinsics.prefix(n))
                    out.videoTracking = Array(tracking.prefix(n))
                }
                avfLog("ARKit pass video: \(data?.count ?? 0) bytes, \(writer.timestamps.count) frames")
                self.write(capture, closeup: closeup, note: "recorded", arkit: out, arkitStep: "recorded", arkitError: error)
            }
        }
    }

    // MARK: - Writing

    private func write(_ capture: FinishedCapture, closeup: CloseupRecording?, note: String,
                       arkit: ArkitReferenceRecording? = nil, arkitStep: String = "no_closeup", arkitError: String? = nil) {
        stage = .saving
        let geometry = PhotoGeometry(sourceRows: capture.photo.rows, sourceCols: capture.photo.cols, outSize: photoSize)
        let device = deviceInfo()
        showStatus("Saving...", seconds: 30)
        writeQueue.async {
            let result: Result<SavedCapture, Error>
            do {
                result = .success(try RecordSessionViewController.writeCapture(capture, closeup: closeup, note: note,
                                                                               arkit: arkit, arkitStep: arkitStep,
                                                                               arkitError: arkitError,
                                                                               geometry: geometry, device: device))
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { [weak self] in
                self?.captureWritten(result)
            }
        }
    }

    private static func writeCapture(_ capture: FinishedCapture, closeup: CloseupRecording?, note: String,
                                     arkit: ArkitReferenceRecording?, arkitStep: String, arkitError: String?,
                                     geometry g: PhotoGeometry, device: [String: Any]) throws -> SavedCapture {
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
        var extra = capture.extra
        extra["closeup_step"] = note
        extra["arkit_reference_step"] = arkitStep
        if let arkitError { extra["arkit_reference_error"] = arkitError }
        let zip = try DepthBundleWriter.makeBundle(frames: capture.frames, photoIndex: capture.photoIndex,
                                                   geometry: g, device: device, extra: extra,
                                                   created: capture.created, source: capture.source,
                                                   photo: (name: "\(id).jpg", jpeg: jpeg), closeup: closeup,
                                                   arkit: arkit)
        // Depth bundle first, so a reader that sees the photo can expect its bundle to be complete.
        let place = try CaptureStorage.save([(name: "\(id)_depth.zip", data: zip), (name: "\(id).jpg", data: jpeg)])
        avfLog("saved \(id): \(zip.count) bytes, closeup_step \(note), \(closeup?.frames.count ?? 0) close-up frames, " +
               "video \(closeup?.video?.data.count ?? 0) bytes, arkit_reference_step \(arkitStep), " +
               "\(arkit?.frames.count ?? 0) ARKit frames, ARKit video \(arkit?.video?.data.count ?? 0) bytes")
        // Short enough for the two-line status label on a phone.
        var counts = closeup.map { "\(capture.frames.count) + \($0.frames.count) close-up" } ?? "\(capture.frames.count) photos"
        if let arkit { counts += " + \(arkit.frames.count) ARKit" }
        return SavedCapture(name: "\(id) (\(counts))", place: place)
    }

    private func captureWritten(_ result: Result<SavedCapture, Error>) {
        busy = false
        stage = .idle
        overlay.hide()
        fpsButton.isHidden = true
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
            avfLog("save failed: \(error.localizedDescription)")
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
        lastStreamFrame = frame
        lastStreamAt = Date()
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
        // The ARKit pass draws only the camera image.
        guard stage != .arkit else { return }
        let showDepth = depthView.isHidden
        depthView.isHidden = !showDepth
        rgbView.isHidden = showDepth
    }

    /// The xib's FPS button, reused as Skip (while marking) and Done (while recording the close-up).
    @IBAction func fpsButtonTapped() {
        switch stage {
        case .marking:
            finishCloseup(reason: "skipped")
        case .closeup:
            finishCloseup(reason: "user_done")
        case .arkit:
            finishArkit(reason: arkit?.buttonDone == true ? "user_done" : "skipped")
        default:
            break
        }
    }

    private func setViewProperties() {
        self.view.backgroundColor = UIColor(named: "BackgroundColor")
    }

    private func showUnsupportedAlert() {
        let alert = UIAlertController(title: "Unsupported device", message: "This app needs the LiDAR camera (iPhone 12 Pro or later).", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default, handler: { _ in
            self.dismissFunction?()
        }))
        self.present(alert, animated: true)
    }
}
extension RecordSessionViewController: ARSessionDelegate {
    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        arkitFrame(frame)
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        avfLog("ARKit session failed: \(error.localizedDescription)")
        finishArkit(reason: "failed", error: error.localizedDescription)
    }

    func sessionWasInterrupted(_ session: ARSession) {
        finishArkit(reason: "failed", error: "ARKit session interrupted")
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

// MARK: - Close-up step views and video

/// Drawn over the camera view. While marking, a touch sets the wound centre and the drag sets its
/// edge; while recording, it shows the marked circle where it is now and a ring for coverage.
final class CloseupOverlay: UIView {
    var onMarked: ((CGPoint, CGPoint) -> Void)?
    private let circle = CAShapeLayer()
    private let ring = CAShapeLayer()
    private let dot = CAShapeLayer()
    private var marking = false
    private var touchStart: CGPoint?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        backgroundColor = .clear
        isMultipleTouchEnabled = false
        circle.fillColor = UIColor.clear.cgColor
        circle.strokeColor = UIColor.white.cgColor
        circle.lineWidth = 2
        circle.lineDashPattern = [6, 4]
        ring.fillColor = UIColor.clear.cgColor
        ring.strokeColor = UIColor.systemGreen.cgColor
        ring.lineWidth = 6
        ring.lineCap = .round
        dot.fillColor = UIColor.systemRed.cgColor
        for l in [circle, ring, dot] { layer.addSublayer(l) }
        hide()
    }

    func hide() {
        isHidden = true
        marking = false
        touchStart = nil
        clear()
    }

    func showMarking() {
        isHidden = false
        marking = true
        isUserInteractionEnabled = true
    }

    /// The 2D tracker has lost the wound: keep the screen clear until it finds it again.
    func showLost() {
        isHidden = false
        marking = false
        isUserInteractionEnabled = false
        clear()
    }

    func showTracking(centre: CGPoint, radius: CGFloat, progress: Double) {
        isHidden = false
        marking = false
        isUserInteractionEnabled = false
        draw(centre: centre, radius: radius, progress: progress)
    }

    private func clear() {
        circle.path = nil
        ring.path = nil
        dot.path = nil
    }

    private func draw(centre: CGPoint, radius: CGFloat, progress: Double?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let r = max(radius, 4)
        circle.path = UIBezierPath(arcCenter: centre, radius: r, startAngle: 0, endAngle: 2 * .pi, clockwise: true).cgPath
        dot.path = UIBezierPath(ovalIn: CGRect(x: centre.x - 5, y: centre.y - 5, width: 10, height: 10)).cgPath
        if let progress {
            ring.path = UIBezierPath(arcCenter: centre, radius: r + 8, startAngle: -.pi / 2, endAngle: 1.5 * .pi,
                                     clockwise: true).cgPath
            ring.strokeEnd = CGFloat(min(max(progress, 0), 1))
        } else {
            ring.path = nil
        }
        CATransaction.commit()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard marking, let t = touches.first else { return }
        let p = t.location(in: self)
        touchStart = p
        draw(centre: p, radius: 4, progress: nil)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard marking, let s = touchStart, let t = touches.first else { return }
        let p = t.location(in: self)
        draw(centre: s, radius: hypot(p.x - s.x, p.y - s.y), progress: nil)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard marking, let s = touchStart, let t = touches.first else { return }
        touchStart = nil
        onMarked?(s, t.location(in: self))
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchStart = nil
    }
}

/// HEVC video of the camera image during the close-up step. Pixels stay landscape, as captured;
/// the track is tagged to play upright.
final class CloseupVideoWriter {
    let url: URL
    let rows: Int
    let cols: Int
    private(set) var timestamps: [Double] = []
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var firstTimestamp: Double?

    init?(width: Int, height: Int) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("closeup_\(UUID().uuidString).mp4")
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return nil }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 8_000_000],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        input.transform = CGAffineTransform(rotationAngle: .pi / 2)
        guard writer.canAdd(input) else { return nil }
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.startWriting() else { return nil }
        self.url = url
        self.rows = height
        self.cols = width
        self.writer = writer
        self.input = input
        self.adaptor = adaptor
    }

    func append(_ buffer: CVPixelBuffer, timestamp: Double) {
        guard writer.status == .writing else { return }
        if firstTimestamp == nil {
            firstTimestamp = timestamp
            writer.startSession(atSourceTime: .zero)
        }
        guard input.isReadyForMoreMediaData, let t0 = firstTimestamp else { return }
        let time = CMTime(seconds: timestamp - t0, preferredTimescale: 6000)
        if adaptor.append(buffer, withPresentationTime: time) {
            timestamps.append(timestamp)
        }
    }

    /// The finished file's bytes, or nil if nothing was written or encoding failed. `done` runs on
    /// any queue.
    func finish(_ done: @escaping (Data?) -> Void) {
        guard firstTimestamp != nil, writer.status == .writing else {
            cancel()
            done(nil)
            return
        }
        input.markAsFinished()
        writer.finishWriting { [self] in
            let data = writer.status == .completed ? try? Data(contentsOf: url) : nil
            try? FileManager.default.removeItem(at: url)
            done(data)
        }
    }

    func cancel() {
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: url)
    }
}
