//
//  StrayScannerTests.swift
//  StrayScannerTests
//
//  3d_exporter Simulator test. The Simulator has no camera or LiDAR, so ARKit reports
//  "unsupported" there; the test checks the capture screen and the unsupported-device path,
//  then drives one capture through the real controller with synthetic depth frames and checks
//  the files it saves. Screenshots and the saved files go to $SIMSHOT_DIR (set by the build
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

    /// One more synthetic capture through the controller; returns the status label once it reads `saved`.
    private func syntheticCapture(_ controller: RecordSessionViewController, firstFrame: Int,
                                  alreadyRequested: Bool = false, until saved: String) -> String {
        let synthetic = SyntheticCapture()
        if !alreadyRequested {
            for i in firstFrame..<(firstFrame + 10) { controller.process(depthFrame: synthetic.depthFrame(i), photo: { nil }) }
            XCTAssertTrue(controller.requestCapture())
        }
        for i in (firstFrame + 10)..<(firstFrame + 30) {
            controller.process(depthFrame: synthetic.depthFrame(i), photo: { synthetic.imagePlanes() })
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

        // ARKit is unsupported in the Simulator: pressing the button must show the app's alert.
        let button = try XCTUnwrap(views(RecordButton.self, in: controller.view).first)
        button.buttonPressed()
        wait(1.5)
        snapshot(window, "2_button_in_simulator")
        let alert = controller.presentedViewController as? UIAlertController
        XCTAssertEqual(alert?.title, "Unsupported device")
        controller.dismiss(animated: false)
        wait(0.5)

        // One capture through the controller with synthetic frames.
        let docs = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
            .appendingPathComponent("captures", isDirectory: true)
        try? FileManager.default.removeItem(at: docs)
        let synthetic = SyntheticCapture()
        for i in 0..<10 { controller.process(depthFrame: synthetic.depthFrame(i), photo: { nil }) }
        XCTAssertTrue(controller.requestCapture())
        XCTAssertFalse(controller.requestCapture(), "a second press during a capture is ignored")
        for i in 10..<30 {
            controller.process(depthFrame: synthetic.depthFrame(i), photo: { synthetic.imagePlanes() })
        }

        var files: [URL] = []
        var status = ""
        for _ in 0..<150 {
            wait(0.1)
            files = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? []
            status = views(UILabel.self, in: controller.view).compactMap { $0.text }.joined(separator: " | ")
            if status.contains("Saved #1") { break }
        }
        snapshot(window, "3_after_synthetic_capture")
        XCTAssertTrue(status.contains("Saved #1"), "status label: \(status)")
        XCTAssertTrue(status.contains("15 frames"), "status label: \(status)")
        XCTAssertEqual(files.filter { $0.pathExtension == "jpg" }.count, 1, "\(files)")
        XCTAssertEqual(files.filter { $0.lastPathComponent.hasSuffix("_depth.zip") }.count, 1, "\(files)")
        // The zip carries a copy of the photo (stored, so its bytes appear as they are).
        let firstZip = try XCTUnwrap(files.first { $0.lastPathComponent.hasSuffix("_depth.zip") })
        let firstJpg = try XCTUnwrap(files.first { $0.pathExtension == "jpg" })
        let zipBytes = try Data(contentsOf: firstZip), jpgBytes = try Data(contentsOf: firstJpg)
        XCTAssertNotNil(zipBytes.range(of: jpgBytes), "the depth zip contains the photo")
        XCTAssertNotNil(zipBytes.range(of: Data(firstJpg.lastPathComponent.utf8)), "under the photo's name")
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
        status = syntheticCapture(controller, firstFrame: 100, alreadyRequested: true, until: "Saved #2")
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
        status = syntheticCapture(controller, firstFrame: 200, until: "Saved #3")
        snapshot(window, "4_saved_on_iphone_instead")
        XCTAssertTrue(status.contains("Saved #3 on iPhone, not in OneDrive_test"), "status label: \(status)")
        XCTAssertEqual(listing(docs).count, 4, "\(listing(docs))")
        XCTAssertFalse(dismissed)

        // Settings screen with a folder chosen.
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        try CaptureStorage.choose(chosen)
        window.rootViewController = UIHostingController(rootView: SettingsView())
        wait(1.5)
        snapshot(window, "5_settings")
        CaptureStorage.useAppFolder()
        window.rootViewController = UIHostingController(rootView: SettingsView())
        wait(1.5)
        snapshot(window, "6_settings_default")
        try? FileManager.default.removeItem(at: chosen)
    }
}
