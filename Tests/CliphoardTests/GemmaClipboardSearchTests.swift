import XCTest
@testable import Cliphoard

final class GemmaClipboardSearchTests: XCTestCase {
    @MainActor func testOneRequestIndexesBeyondTenAndRefreshesAnOpenQuery() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let modelPath = environment["CLIPHOARD_GEMMA_FIXTURE_MODEL"],
              let mediaPath = environment["CLIPHOARD_NATIVE_SEARCH_MEDIA"] else {
            throw XCTSkip("Native regression requires the pinned Gemma model and public picture fixtures")
        }
        let media = URL(fileURLWithPath: mediaPath)
        let modelDirectory = URL(fileURLWithPath: modelPath, isDirectory: true).resolvingSymlinksInPath()
        let folder = modelDirectory.deletingLastPathComponent()
            .appendingPathComponent("gemma-clipboard-fixture-\(UUID())")
        let suite = "gemma-clipboard-fixture-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        defaults.set("images", forKey: "searchModality")
        defaults.set("gemma2", forKey: "imageSearchModel")
        let store = ClipStore(directory: folder)
        store.entitlement = .pro(orderID: "synthetic-fixture", issued: .distantPast)
        XCTAssertFalse(store.safeMode)
        var cat: ClipItem?
        var protected: ClipItem?
        for index in 0..<13 {
            let bytes = try Data(contentsOf: media.appendingPathComponent(index == 0 ? "chelsea.png" : "dog.jpg"))
            let name = "picture-\(index).png"
            try XCTUnwrap(Crypto.seal(bytes)).write(to: folder.appendingPathComponent(name))
            let item = ClipItem(kind: .image, text: "Image")
            if index == 12 { item.sourceApp = "com.1password.1password"; protected = item }
            item.payloadFile = name
            item.ocrText = ""
            store.add(item)
            if index == 0 { cat = item }
        }
        let catID = try XCTUnwrap(cat?.id)
        let protectedImage = try XCTUnwrap(protected)
        XCTAssertTrue(SensitiveClipPolicy.requiresAuthentication(protectedImage))
        XCTAssertEqual(store.items.last?.id, catID, "The cat must be beyond the old first batch")
        let controller = MediaSearchController(store: store, defaults: defaults,
            assets: GemmaMediaAssets(directory: modelDirectory))
        controller.prepare(download: false)
        await controller.waitForCurrentPreparation()
        XCTAssertTrue(controller.prepared, controller.status)
        guard controller.prepared else { return }
        XCTAssertEqual(controller.clipboardPictureCount, 0, "Selecting a model does not consent to clipboard indexing")

        controller.search("cat", modalities: [.images], context: "open-cat-query")
        controller.indexClipboardPictures()
        let deadline = ContinuousClock.now + .seconds(14)
        while ContinuousClock.now < deadline {
            if controller.clipboardPictureCount == 12 && controller.matches.first?.clipID == catID { break }
            try await Task.sleep(for: .milliseconds(75))
        }
        XCTAssertEqual(controller.clipboardPictureCount, 12)
        XCTAssertNil(protectedImage.embeddings[MediaSearchController.clipboardImageSignature])
        XCTAssertEqual(controller.resultContext, "open-cat-query")
        XCTAssertEqual(controller.matches.map(\.clipID), [catID],
            "The existing query must gain the actual Gemma result without a second search")
    }
}
