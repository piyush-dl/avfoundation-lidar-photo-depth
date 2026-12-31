//
//  StrayScannerTests.swift
//  StrayScannerTests
//
//  AVF Depth Simulator test. The Simulator has no LiDAR camera, so the app reports
//  "unsupported" there (without a camera permission prompt); the test checks the capture screen
//  and the unsupported-device path, then drives photo bursts through the real controller with
//  synthetic photo depth and checks the files it saves. Screenshots and the saved files go to $SIMSHOT_DIR (set by the build
//  workflow through TEST_RUNNER_SIMSHOT_DIR) and to the test result attachments.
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

    /// One more synthetic burst of 5 photos through the controller; returns the status label once it reads `saved`.
    private func syntheticCapture(_ controller: RecordSessionViewController, firstPhoto: Int,
                                  alreadyRequested: Bool = false, until saved: String) -> String {
        let synthetic = SyntheticCapture()
        if !alreadyRequested {
            XCTAssertTrue(controller.requestCapture())
        }
        for i in firstPhoto..<(firstPhoto + 5) {
            controller.process(photoDepth: synthetic.depthFrame(i), photo: { synthetic.imagePlanes() })
        }
        var status = ""
        for _ in 0..<150 {
            wait(0.1)
            status = views(UILabel.self, in: controller.view).compactMap { $0.text }.joined(separator: " | ")
            if status.contains(saved) { break }
        }
        return status
    }

    func testCaptureScreenAndSyntheticCapture() throws {
        CaptureStorage.useAppFolder()
        LiDARSettings.photosPerCapture = 5
        LiDARSettings.unfilteredDepth = true
        defer { CaptureStorage.useAppFolder() }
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

        // One burst of 5 photos through the controller with synthetic photo depth.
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

        var files: [URL] = []
        var status = ""
        for _ in 0..<150 {
            wait(0.1)
            files = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? []
            status = statusText(controller)
            if status.contains("Saved #1") { break }
        }
        snapshot(window, "3_after_synthetic_capture")
        XCTAssertTrue(status.contains("Saved #1"), "status label: \(status)")
        XCTAssertTrue(status.contains("5 photos"), "status label: \(status)")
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

        // The shutter was already pressed above ("a new capture can start").
        status = syntheticCapture(controller, firstPhoto: 100, alreadyRequested: true, until: "Saved #2")
        XCTAssertTrue(status.contains("Saved #2 to OneDrive_test"), "status label: \(status)")
        let inChosen = listing(chosen)
        XCTAssertEqual(inChosen.filter { $0.hasSuffix(".jpg") }.count, 1, "\(inChosen)")
        XCTAssertEqual(inChosen.filter { $0.hasSuffix("_depth.zip") }.count, 1, "\(inChosen)")
        XCTAssertEqual(inChosen.count, 2, "\(inChosen)")
        XCTAssertEqual(listing(docs).count, 2, "nothing new in the app folder: \(listing(docs))")
        let zipName = try XCTUnwrap(inChosen.first { $0.hasSuffix("_depth.zip") })
        let zipData = try Data(contentsOf: chosen.appendingPathComponent(zipName))
        XCTAssertGreaterThan(zipData.count, 100_000)
        XCTAssertEqual(Array(zipData.prefix(4)), [0x50, 0x4b, 0x03, 0x04], "zip header")

        // The chosen folder has gone: the capture is kept on the iPhone and the screen says so.
        try FileManager.default.removeItem(at: chosen)
        status = syntheticCapture(controller, firstPhoto: 200, until: "Saved #3")
        snapshot(window, "4_saved_on_iphone_instead")
        XCTAssertTrue(status.contains("Saved #3 on iPhone, not in OneDrive_test"), "status label: \(status)")
        XCTAssertEqual(listing(docs).count, 4, "\(listing(docs))")
        XCTAssertFalse(dismissed)

        // Settings screen with a folder chosen.
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        try CaptureStorage.choose(chosen)
        let settings = UIHostingController(rootView: SettingsView())
        window.rootViewController = settings
        wait(1.5)
        snapshot(window, "5_settings")
        // Scrolled to the end: the "LiDAR photo depth" section.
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
