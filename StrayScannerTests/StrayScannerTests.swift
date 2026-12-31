//
//  StrayScannerTests.swift
//  StrayScannerTests
//
//  AVF Depth Simulator test. The Simulator has no LiDAR camera, so the app reports
//  "unsupported" there (without a camera permission prompt); the test checks the capture screen
//  and the unsupported-device path, then drives photo bursts through the real controller with
//  synthetic photo depth: one with the close-up step (mark the wound, then synthetic streamed depth
//  while moving toward it, with the wound centre a 2D tracker would report), others skipping it or
//  with it turned off, and checks the files it saves. The ARKit reference pass after a close-up runs
//  in its simulated mode (no ARKit in the Simulator), fed with synthetic ARKit frames. Screenshots and the saved files go to
//  $SIMSHOT_DIR (set by the build workflow through TEST_RUNNER_SIMSHOT_DIR) and to the test result
//  attachments.
//

import XCTest
import UIKit
import SwiftUI
@testable import StrayScanner

@MainActor
final class ExporterSimulatorTests: XCTestCase {
    private var outDir: URL {
        let path = ProcessInfo.processInfo.environment["SIMSHOT_DIR"] ?? NSTemporaryDirectory()
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private func wait(_ seconds: Double) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func snapshot(_ window: UIWindow, _ name: String) {
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        let image = renderer.image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        try? image.pngData()?.write(to: outDir.appendingPathComponent("\(name).png"))
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func views<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
        var found: [T] = []
        if let v = view as? T { found.append(v) }
        for sub in view.subviews { found += views(type, in: sub) }
        return found
    }

    private func listing(_ dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    private func statusText(_ controller: RecordSessionViewController) -> String {
        views(UILabel.self, in: controller.view).compactMap { $0.text }.joined(separator: " | ")
    }

    /// The status labels once they contain `text`, or after `seconds`.
    private func waitForStatus(_ controller: RecordSessionViewController, _ text: String, seconds: Double = 15) -> String {
        var s = statusText(controller)
        var waited = 0.0
        while !s.contains(text) && waited < seconds {
            wait(0.1)
            waited += 0.1
            s = statusText(controller)
        }
        return s
    }

    /// meta.json of a depth zip (the first entry, stored uncompressed).
    private func bundleMeta(_ zip: Data) -> [String: Any]? {
        let b = [UInt8](zip)
        guard b.count > 30, Array(b.prefix(4)) == [0x50, 0x4b, 0x03, 0x04] else { return nil }
        func le16(_ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
        let size = le16(18) | le16(20) << 16, n = le16(26), e = le16(28)
        let start = 30 + n + e
        guard String(decoding: b[30..<(30 + n)], as: UTF8.self) == "meta.json", start + size <= b.count else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(b[start..<(start + size)]))) as? [String: Any]
    }

    /// One more synthetic burst of 5 photos through the controller, skipping the close-up step when
    /// it is on; returns the status label once it reads `saved`.
    private func syntheticCapture(_ controller: RecordSessionViewController, firstPhoto: Int,
                                  alreadyRequested: Bool = false, until saved: String) -> String {
        let synthetic = SyntheticCapture()
        if !alreadyRequested {
            XCTAssertTrue(controller.requestCapture())
        }
        for i in firstPhoto..<(firstPhoto + 5) {
            controller.process(photoDepth: synthetic.depthFrame(i), photo: { synthetic.imagePlanes() })
        }
        if CloseupSetting.enabled {
            let s = waitForStatus(controller, "Tap wound", seconds: 5)
            XCTAssertTrue(s.contains("Tap wound"), "status label: \(s)")
            controller.fpsButtonTapped()
        }
        return waitForStatus(controller, saved)
    }

    func testCaptureScreenAndSyntheticCapture() throws {
        CaptureStorage.useAppFolder()
        LiDARSettings.photosPerCapture = 5
        LiDARSettings.unfilteredDepth = true
        CloseupSetting.enabled = true
        ArkitReferenceSetting.enabled = true
        ArkitReferenceSetting.simulated = true
        defer {
            CaptureStorage.useAppFolder()
            CloseupSetting.enabled = true
            ArkitReferenceSetting.enabled = true
            ArkitReferenceSetting.simulated = false
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = RecordSessionViewController(nibName: "RecordSessionView",
                                                     bundle: Bundle(for: RecordSessionViewController.self))
        var dismissed = false
        controller.setDismissFunction { dismissed = true }
        window.rootViewController = controller
        window.makeKeyAndVisible()
        wait(2)
        snapshot(window, "1_capture_screen")

        let labels = views(UILabel.self, in: controller.view).compactMap { $0.text }
        XCTAssertTrue(labels.contains("Point at the target"), "status label text: \(labels)")

        // The LiDAR camera is missing in the Simulator: pressing the button must show the app's alert.
        let button = try XCTUnwrap(views(RecordButton.self, in: controller.view).first)
        button.buttonPressed()
        wait(1.5)
        snapshot(window, "2_button_in_simulator")
        let alert = controller.presentedViewController as? UIAlertController
        XCTAssertEqual(alert?.title, "Unsupported device")
        XCTAssertEqual(alert?.message, "This app needs the LiDAR camera (iPhone 12 Pro or later).")
        controller.dismiss(animated: false)
        wait(0.5)

        // One burst of 5 photos through the controller with synthetic photo depth, then the close-up step.
        let docs = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
            .appendingPathComponent("captures", isDirectory: true)
        try? FileManager.default.removeItem(at: docs)
        let synthetic = SyntheticCapture()
        controller.process(photoDepth: synthetic.depthFrame(0), photo: { synthetic.imagePlanes() })
        XCTAssertFalse(statusText(controller).contains("Saved"), "a photo outside a burst is ignored")
        XCTAssertTrue(controller.requestCapture())
        XCTAssertFalse(controller.requestCapture(), "a second press during a burst is ignored")
        for i in 0..<5 {
            controller.process(photoDepth: synthetic.depthFrame(i), photo: { synthetic.imagePlanes() })
            if i == 1 {
                XCTAssertTrue(statusText(controller).contains("Hold still... 2/5"), statusText(controller))
                XCTAssertFalse(controller.requestCapture(), "a press in the middle of a burst is ignored")
            }
        }

        var status = waitForStatus(controller, "Tap wound", seconds: 5)
        XCTAssertTrue(status.contains("Tap wound"), "status label: \(status)")
        XCTAssertFalse(controller.requestCapture(), "no new capture while marking")
        let skip = views(UIButton.self, in: controller.view).first { !$0.isHidden && $0.title(for: .normal) == "Skip" }
        XCTAssertNotNil(skip, "Skip button shown while marking")
        snapshot(window, "3a_mark_wound")
        XCTAssertFalse(controller.markTarget(centre: (x: -500, y: -500), edge: (x: -400, y: -500)),
                       "a mark with no depth under it is refused")
        XCTAssertTrue(statusText(controller).contains("No depth there"), "status label: \(statusText(controller))")

        // Mark the synthetic wound: centre and edge in captured-image pixels, as the overlay reports them.
        let d0 = synthetic.distance
        let centre = synthetic.woundCentre(at: d0)
        let edge = (x: centre.x + synthetic.radius / d0 * synthetic.fx, y: centre.y)
        XCTAssertTrue(controller.markTarget(centre: centre, edge: edge))
        XCTAssertTrue(statusText(controller).contains("Move slowly"), "status label: \(statusText(controller))")
        let done = views(UIButton.self, in: controller.view).first { !$0.isHidden && $0.title(for: .normal) == "Done" }
        XCTAssertNotNil(done, "Done button shown while recording the close-up")

        // Streamed depth while moving from 25 cm to 12 cm along the optical axis, then holding, with
        // the wound centre a 2D tracker would report (lost for the first 3 frames).
        for k in 0..<180 {
            let d = max(0.12, 0.25 - 0.13 * Double(k) / 40)
            controller.process(closeupDepth: synthetic.approachFrame(k, at: d),
                               centre: k < 3 ? nil : synthetic.woundCentre(at: d))
            if k == 2 {
                XCTAssertTrue(statusText(controller).contains("keep the circle in view"), statusText(controller))
            }
            if k == 36 {
                wait(0.3)
                snapshot(window, "3b_closeup")
            }
            if statusText(controller).contains("ARKit") { break }
        }

        // The ARKit reference pass: back from 12 to 25 cm, slowly in to 12 cm, hold (60 frames a second).
        status = waitForStatus(controller, "ARKit pass", seconds: 5)
        XCTAssertTrue(status.contains("ARKit pass"), "status label: \(status)")
        XCTAssertNotNil(views(UIButton.self, in: controller.view).first { !$0.isHidden && $0.title(for: .normal) == "Skip" },
                        "Skip button shown before moving back")
        XCTAssertFalse(controller.requestCapture(), "no new capture during the ARKit pass")
        var arkitFrames = 0
        for k in 0..<800 {
            let d = k < 90 ? 0.12 + 0.13 * Double(k) / 90 : max(0.12, 0.25 - 0.13 * Double(k - 90) / 180)
            controller.process(arkitFrame: synthetic.arkitFrame(k, at: d))
            arkitFrames += 1
            if k == 30 {
                XCTAssertTrue(statusText(controller).contains("move back"), statusText(controller))
            }
            if k == 150 {
                XCTAssertTrue(statusText(controller).contains("move slowly in"), statusText(controller))
                XCTAssertNotNil(views(UIButton.self, in: controller.view).first { !$0.isHidden && $0.title(for: .normal) == "Done" },
                                "Done button once moved back")
                wait(0.3)
                snapshot(window, "3c_arkit_pass")
            }
            if statusText(controller).contains("Sav") { break }
        }
        XCTAssertLessThan(arkitFrames, 400, "the pass stopped on distance, not the time limit")
        status = waitForStatus(controller, "Saved #1")
        let files = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? []
        snapshot(window, "3_after_synthetic_capture")
        XCTAssertTrue(status.contains("Saved #1"), "status label: \(status)")
        XCTAssertTrue(status.contains("(5 + "), "status label: \(status)")
        XCTAssertTrue(status.contains("close-up"), "status label: \(status)")
        XCTAssertTrue(status.contains("ARKit)"), "status label: \(status)")
        XCTAssertEqual(files.filter { $0.pathExtension == "jpg" }.count, 1, "\(files)")
        XCTAssertEqual(files.filter { $0.lastPathComponent.hasSuffix("_depth.zip") }.count, 1, "\(files)")
        // The zip carries a copy of the photo (stored, so its bytes appear as they are).
        let firstZip = try XCTUnwrap(files.first { $0.lastPathComponent.hasSuffix("_depth.zip") })
        let firstJpg = try XCTUnwrap(files.first { $0.pathExtension == "jpg" })
        let zipBytes = try Data(contentsOf: firstZip), jpgBytes = try Data(contentsOf: firstJpg)
        XCTAssertNotNil(zipBytes.range(of: jpgBytes), "the depth zip contains the photo")
        XCTAssertNotNil(zipBytes.range(of: Data(firstJpg.lastPathComponent.utf8)), "under the photo's name")
        XCTAssertGreaterThan(zipBytes.count, 5 * 768 * 576 * 4, "five 768x576 Float32 depth maps")
        XCTAssertNotNil(zipBytes.range(of: Data("\"capture_api\" : \"AVFoundation\"".utf8)), "meta.json says AVFoundation")
        XCTAssertNotNil(zipBytes.range(of: Data("closeup/depth/000.npy".utf8)), "close-up depth in the zip")
        let meta = try XCTUnwrap(bundleMeta(zipBytes), "meta.json")
        XCTAssertEqual(meta["closeup_step"] as? String, "recorded")
        let closeup = try XCTUnwrap(meta["closeup"] as? [String: Any])
        XCTAssertEqual(closeup["stop_reason"] as? String, "coverage")
        XCTAssertEqual(closeup["tracking"] as? String, "supplied")
        XCTAssertEqual(closeup["marked_on"] as? String, "photo")
        XCTAssertEqual(closeup["depth_size"] as? [Int], [240, 320])
        XCTAssertEqual(closeup["image_size"] as? [Int], [1440, 1920])
        XCTAssertTrue(closeup["video"] is NSNull, "no camera images in the Simulator, so no video")
        XCTAssertEqual((closeup["coverage"] as? Double) ?? 0, 1, accuracy: 0.02)
        XCTAssertLessThan((closeup["min_distance_m"] as? Double) ?? 1, 0.15)
        let closeupFrames = try XCTUnwrap(closeup["frames"] as? [[String: Any]])
        XCTAssertGreaterThan(closeupFrames.count, 20)
        XCTAssertLessThan(closeupFrames.count, 120, "stopped on coverage before the time limit")
        XCTAssertTrue(closeupFrames[0]["circle_image"] is NSNull, "lost frames have no circle")
        XCTAssertTrue(closeupFrames[0]["camera_to_world"] is NSNull, "no poses")
        let lastCircle = try XCTUnwrap(closeupFrames.last?["circle_image"] as? [Double])
        let near = synthetic.woundCentre(at: 0.12)
        XCTAssertEqual(lastCircle[0], near.x, accuracy: 0.5)
        XCTAssertEqual(lastCircle[1], near.y, accuracy: 0.5)
        // 12 mm at 12.3 cm (the wound bed) with a 1400 px focal length.
        XCTAssertEqual(lastCircle[2], 1400 * 0.012 / 0.123, accuracy: 4)
        let target = try XCTUnwrap(closeup["target"] as? [String: Any])
        XCTAssertEqual((target["radius_m"] as? Double) ?? 0, 0.012, accuracy: 0.0005)
        XCTAssertEqual(meta["arkit_reference_step"] as? String, "recorded")
        let arkit = try XCTUnwrap(meta["arkit_reference"] as? [String: Any])
        XCTAssertEqual(arkit["stop_reason"] as? String, "distance_reached")
        XCTAssertEqual(arkit["depth_size"] as? [Int], [192, 256])
        XCTAssertEqual(arkit["source"] as? String, "simulated")
        XCTAssertTrue(arkit["video"] is NSNull, "no camera images in the Simulator, so no ARKit video")
        let arkitMetaFrames = try XCTUnwrap(arkit["frames"] as? [[String: Any]])
        let arkitSeen = try XCTUnwrap(arkit["ar_frames_seen"] as? Int)
        XCTAssertEqual(arkitMetaFrames.count, (arkitSeen + 5) / 6, "every 6th of \(arkitSeen) ARKit frames")
        XCTAssertGreaterThan(arkitMetaFrames.count, 40)
        XCTAssertEqual(arkitMetaFrames.first?["tracking_state"] as? String, "normal")
        XCTAssertNotNil(arkitMetaFrames.first?["camera_to_world"] as? [[Double]], "ARKit frames have poses")
        XCTAssertNotNil(zipBytes.range(of: Data("arkit/confidence/000.npy".utf8)), "ARKit confidence in the zip")
        XCTAssertTrue(controller.requestCapture(), "a new capture can start once the last one is saved")
        XCTAssertFalse(dismissed)

        for file in files {
            let target = outDir.appendingPathComponent("simulator_" + file.lastPathComponent)
            try? FileManager.default.removeItem(at: target)
            try? FileManager.default.copyItem(at: file, to: target)
        }

        // A folder chosen in Settings (OneDrive on the phone, a plain folder here): later captures
        // go only there.
        let chosen = FileManager.default.temporaryDirectory.appendingPathComponent("OneDrive_test", isDirectory: true)
        try? FileManager.default.removeItem(at: chosen)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        try CaptureStorage.choose(chosen)
        XCTAssertEqual(CaptureStorage.chosenFolderName, "OneDrive_test")
        XCTAssertNil(CaptureStorage.checkChosenFolder())
        XCTAssertEqual(listing(chosen), [], "the write check leaves nothing behind")

        // The shutter was already pressed above ("a new capture can start"); this one skips the close-up.
        status = syntheticCapture(controller, firstPhoto: 100, alreadyRequested: true, until: "Saved #2")
        XCTAssertTrue(status.contains("Saved #2 to OneDrive_test"), "status label: \(status)")
        XCTAssertFalse(status.contains("close-up"), "status label: \(status)")
        XCTAssertTrue(status.contains("(5 photos)"), "status label: \(status)")
        let inChosen = listing(chosen)
        XCTAssertEqual(inChosen.filter { $0.hasSuffix(".jpg") }.count, 1, "\(inChosen)")
        XCTAssertEqual(inChosen.filter { $0.hasSuffix("_depth.zip") }.count, 1, "\(inChosen)")
        XCTAssertEqual(inChosen.count, 2, "\(inChosen)")
        XCTAssertEqual(listing(docs).count, 2, "nothing new in the app folder: \(listing(docs))")
        let zipName = try XCTUnwrap(inChosen.first { $0.hasSuffix("_depth.zip") })
        let zipData = try Data(contentsOf: chosen.appendingPathComponent(zipName))
        XCTAssertGreaterThan(zipData.count, 100_000)
        XCTAssertEqual(Array(zipData.prefix(4)), [0x50, 0x4b, 0x03, 0x04], "zip header")
        let skippedMeta = bundleMeta(zipData)
        XCTAssertEqual(skippedMeta?["closeup_step"] as? String, "skipped")
        XCTAssertNil(skippedMeta?["closeup"], "no close-up section when skipped")
        XCTAssertEqual(skippedMeta?["arkit_reference_step"] as? String, "no_closeup")
        XCTAssertNil(skippedMeta?["arkit_reference"], "no ARKit pass without a close-up")

        // The chosen folder has gone: the capture is kept on the iPhone and the screen says so.
        try FileManager.default.removeItem(at: chosen)
        status = syntheticCapture(controller, firstPhoto: 200, until: "Saved #3")
        snapshot(window, "4_saved_on_iphone_instead")
        XCTAssertTrue(status.contains("Saved #3 on iPhone, not in OneDrive_test"), "status label: \(status)")
        XCTAssertEqual(listing(docs).count, 4, "\(listing(docs))")
        XCTAssertFalse(dismissed)

        // Close-up step turned off in Settings: saved straight after the burst.
        CaptureStorage.useAppFolder()
        CloseupSetting.enabled = false
        status = syntheticCapture(controller, firstPhoto: 300, until: "Saved #4")
        XCTAssertTrue(status.contains("Saved #4"), "status label: \(status)")
        XCTAssertEqual(listing(docs).count, 6, "\(listing(docs))")
        let newest = try XCTUnwrap(listing(docs).filter { $0.hasSuffix("_depth.zip") }.last)
        XCTAssertEqual(bundleMeta(try Data(contentsOf: docs.appendingPathComponent(newest)))?["closeup_step"] as? String, "off")
        CloseupSetting.enabled = true

        // A close-up, then the ARKit pass skipped before moving back: saved without it.
        XCTAssertTrue(controller.requestCapture())
        for i in 400..<405 {
            controller.process(photoDepth: synthetic.depthFrame(i), photo: { synthetic.imagePlanes() })
        }
        status = waitForStatus(controller, "Tap wound", seconds: 5)
        XCTAssertTrue(controller.markTarget(centre: centre, edge: edge), "status label: \(status)")
        for k in 0..<180 {
            let d = max(0.12, 0.25 - 0.13 * Double(k) / 40)
            controller.process(closeupDepth: synthetic.approachFrame(k, at: d), centre: synthetic.woundCentre(at: d))
            if statusText(controller).contains("ARKit") { break }
        }
        status = waitForStatus(controller, "ARKit pass", seconds: 5)
        XCTAssertTrue(status.contains("ARKit pass"), "status label: \(status)")
        for k in 0..<10 { controller.process(arkitFrame: synthetic.arkitFrame(k, at: 0.12)) }
        controller.fpsButtonTapped()
        status = waitForStatus(controller, "Saved #5")
        XCTAssertTrue(status.contains("Saved #5") && status.contains("close-up") && !status.contains("ARKit)"), "status label: \(status)")
        XCTAssertEqual(listing(docs).count, 8, "\(listing(docs))")
        let skippedPass = try XCTUnwrap(listing(docs).filter { $0.hasSuffix("_depth.zip") }.last)
        let skippedPassMeta = bundleMeta(try Data(contentsOf: docs.appendingPathComponent(skippedPass)))
        XCTAssertEqual(skippedPassMeta?["closeup_step"] as? String, "recorded")
        XCTAssertEqual(skippedPassMeta?["arkit_reference_step"] as? String, "skipped")
        XCTAssertNil(skippedPassMeta?["arkit_reference"], "a skipped ARKit pass is not saved")

        // Settings screen with a folder chosen.
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        try CaptureStorage.choose(chosen)
        let settings = UIHostingController(rootView: SettingsView())
        window.rootViewController = settings
        wait(1.5)
        snapshot(window, "5_settings")
        // Scrolled to the end: the "LiDAR photo depth" and "Close-up step" sections.
        if let scroll = views(UIScrollView.self, in: settings.view).max(by: { $0.contentSize.height < $1.contentSize.height }) {
            let bottom = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
            scroll.setContentOffset(CGPoint(x: 0, y: max(-scroll.adjustedContentInset.top, bottom)), animated: false)
            wait(1)
        }
        snapshot(window, "5b_settings_lidar_depth")
        CaptureStorage.useAppFolder()
        window.rootViewController = UIHostingController(rootView: SettingsView())
        wait(1.5)
        snapshot(window, "6_settings_default")
        try? FileManager.default.removeItem(at: chosen)
    }
}
