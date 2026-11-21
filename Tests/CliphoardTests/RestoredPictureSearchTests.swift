import XCTest
@testable import Cliphoard

@MainActor
final class RestoredPictureSearchTests: XCTestCase {
    func testRestoredModelIndexesExistingPicturesAndUpdatesSameQuery() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let modelPath = env["CLIPHOARD_BENCH_MODELS"], let mediaPath = env["CLIPHOARD_BENCH_MEDIA"] else {
            throw XCTSkip("Provide the benchmark's prepared OpenVision model and public pictures")
        }
        let root = URL(fileURLWithPath: modelPath).appendingPathComponent("coreml")
        let media = URL(fileURLWithPath: mediaPath)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("restored-pictures-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = UserDefaults.standard
        let fixtureDefaults: [String: Any] = [
            "searchModality": "images", "imageSearchModel": "clip", "imageUnderstandingEnabled": true,
            ModelRestorationPreferences.key(.pictures): "ready"
        ]
        let prior = fixtureDefaults.keys.map { ($0, defaults.object(forKey: $0)) }
        for (key, value) in fixtureDefaults { defaults.set(value, forKey: key) }
        defer { for (key, value) in prior { defaults.set(value, forKey: key) } }

        let store = ClipStore(directory: directory)
        store.entitlement = .pro(orderID: "synthetic-fixture", issued: .distantPast)
        XCTAssertFalse(store.safeMode)
        var clips: [ClipItem] = []
        for (filename, id) in [("chelsea.png", "cat"), ("dog.jpg", "dog"), ("coffee.png", "coffee")] {
            let item = ClipItem(kind: .image, text: "Image")
            let file = "\(id).png"
            let payload = try Data(contentsOf: media.appendingPathComponent(filename))
            try XCTUnwrap(Crypto.seal(payload)).write(to: directory.appendingPathComponent(file))
            item.payloadFile = file
            // Already OCR-processed, with no words the query could match.
            item.ocrText = ""
            store.add(item)
            clips.append(item)
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(store.items.count, 3)
        XCTAssertFalse(store.imageSearchModelReady)
        XCTAssertTrue(clips.allSatisfy(ClipStore.needsCLIPVector))
        let panel = PanelViewModel(store: store)
        panel.query = "cat"
        XCTAssertTrue(panel.results.isEmpty)

        store.prepareImageSearchModel(allowDownload: false, restoring: true, root: root)
        let deadline = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < deadline {
            if store.imageSearchModelReady && clips.allSatisfy({ !ClipStore.needsCLIPVector($0) }) &&
                panel.results.prefix(3).contains(where: { $0.id == clips[0].id }) { break }
            try await Task.sleep(for: .milliseconds(60))
        }
        XCTAssertTrue(store.imageSearchModelReady, "Restoration must first load the known prepared model")
        XCTAssertTrue(clips.allSatisfy { !ClipStore.needsCLIPVector($0) },
                      "Restoration must schedule pending pictures even when the earlier pass finished")
        XCTAssertTrue(panel.results.prefix(3).contains { $0.id == clips[0].id },
                      "The already-entered cat query must update automatically after indexing")
    }
}
