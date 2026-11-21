import AppKit
import CoreText
import CoreML
import Foundation
import Tokenizers
import XCTest
@testable import Cliphoard

/// Opt-in benchmark. Uses shipping model loaders and rankers on a named, public fixture set.
@MainActor
final class NativeSearchBenchmarkTests: XCTestCase {
    struct Document: Decodable { let id: String; let text: String }
    struct Picture: Decodable { let id: String; let file: String }
    struct Video: Decodable { let id: String }
    struct Query: Decodable {
        let id: String
        let text: String
        let relevant: [String]
    }
    struct Corpus: Decodable {
        let documents: [Document]
        let textQueries: [Query]
        let tagQueries: [Query]
        let pictures: [Picture]
        let pictureQueries: [Query]
        let speech: [Document]
        let sounds: [Picture]
        let soundQueries: [Query]
        let videos: [Video]
        let videoQueries: [Query]
    }

    private let env = ProcessInfo.processInfo.environment
    private var media: URL!
    private var models: URL!
    private var corpus: Corpus!
    private var download = false
    private var groups: Set<String> = []
    private let clock = ContinuousClock()
    private enum Failure: Error { case invalidVector, missingFixture, invalidMeasurement }

    func testBenchmark() async throws {
        guard let manifest = env["CLIPHOARD_BENCH_MANIFEST"], let media = env["CLIPHOARD_BENCH_MEDIA"],
              let models = env["CLIPHOARD_BENCH_MODELS"] else {
            throw XCTSkip("Opt in with tools/search-benchmark/run.py")
        }
        self.media = URL(fileURLWithPath: media)
        self.models = URL(fileURLWithPath: models)
        corpus = try JSONDecoder().decode(Corpus.self, from: Data(contentsOf: URL(fileURLWithPath: manifest)))
        download = env["CLIPHOARD_BENCH_DOWNLOAD"] == "1"
        groups = Set((env["CLIPHOARD_BENCH_CELLS"] ?? "").split(separator: ",").map(String.init))
        let valid: Set<String> = ["text", "openvision", "gemma", "speech", "exact"]
        XCTAssertTrue(groups.isSubset(of: valid), "Unknown benchmark groups")
        let defaults = UserDefaults.standard
        let keyValues: [String: Any] = ["activeBasket": "general", "overlayBaskets": [String](),
                                       "tagAssignmentThreshold": 0.28]
        let prior = keyValues.keys.map { ($0, defaults.object(forKey: $0)) }
        for (key, value) in keyValues { defaults.set(value, forKey: key) }
        defer { for (key, value) in prior { defaults.set(value, forKey: key) } }
        if wants("exact") { await run("exact-ocr-files") { try self.exact() } }
        if wants("text") {
            for level in DeepSearchLevel.allCases where level != .gemma2 {
                let details = level.isOgma ? VectorDetail.allCases.map(Optional.some) : [nil]
                for detail in details {
                    let name = level.modelName ?? "hashing"
                    let cell = detail.map { "\(name)-\($0.dimension)" } ?? name
                    await run(cell) {
                        let embedder = try await self.textModel(level, detail: detail)
                        return try await self.text(embedder)
                    }
                }
            }
        }
        if wants("openvision") { await run("openvision-pictures") { try await self.openVision() } }
        if wants("gemma") || wants("speech") {
            let engine: GemmaMediaEmbedder
            let started = clock.now
            do {
                engine = try await prepareGemma()
            } catch {
                if wants("gemma") {
                    for cell in ["gemma-runtime", "gemma-text", "gemma-pictures", "gemma-audio-video"] {
                        recordError(cell, error: error)
                    }
                }
                if wants("speech") {
                    for model in MediaSpeechModel.allCases { recordError("whisper-\(model.rawValue)", error: error) }
                }
                return
            }
            if wants("gemma") {
                emit(["cell": "gemma-runtime", "status": "measured", "elapsedMs": milliseconds(since: started)])
                await run("gemma-text") {
                    let embedder = GemmaTextEmbedder(compute: { text, query in
                        if query { return try await engine.embedQuery(text) }
                        return try await engine.embedDocument(text)
                    }, changed: {})
                    defer { embedder.cancel() }
                    return try await self.text(embedder)
                }
                await run("gemma-pictures") { try await self.gemmaPictures(engine) }
                await run("gemma-audio-video") { try await self.gemmaMedia(engine) }
            }
            if wants("speech") {
                for model in MediaSpeechModel.allCases {
                    await run("whisper-\(model.rawValue)") { try await self.speech(model, engine: engine) }
                }
            }
            await engine.close()
        }
    }

    private func wants(_ group: String) -> Bool { groups.isEmpty || groups.contains(group) }

    private func run(_ cell: String, _ measure: () async throws -> [String: Any]) async {
        let start = clock.now
        do {
            var values = try await measure()
            values["cell"] = cell
            values["elapsedMs"] = milliseconds(since: start)
            values["status"] = "measured"
            emit(values)
        } catch { recordError(cell, error: error) }
    }

    private func recordError(_ cell: String, error: Error) {
        let reason = String(describing: error)
        emit(["cell": cell, "status": "error", "reason": reason])
        XCTFail("\(cell): \(reason)")
    }

    private func emit(_ row: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else {
            return XCTFail("Benchmark reported a non-JSON result")
        }
        print("CLIPHOARD_BENCH " + String(decoding: data, as: UTF8.self))
        fflush(stdout)
    }

    private func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: clock.now).components
        return Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15
    }

    private func bytes(_ filename: String) throws -> Data {
        guard filename == URL(fileURLWithPath: filename).lastPathComponent else { throw Failure.missingFixture }
        return try Data(contentsOf: media.appendingPathComponent(filename))
    }

    private func checked(_ vector: [Float], dimension: Int) throws -> [Float] {
        guard ClipIndexer.isUsable(vector, dimension: dimension),
              abs(SemanticRanker.cosine(vector, vector) - 1) < 0.04 else { throw Failure.invalidVector }
        return vector
    }

    struct ResultRow {
        let query: Query
        let returned: [String]
        let milliseconds: Double
        var json: [String: Any] {
            ["id": query.id, "query": query.text, "relevant": query.relevant,
             "top5": Array(returned.prefix(5)), "returned": returned.count, "queryMs": milliseconds]
        }
    }

    private func report(_ rows: [ResultRow], candidates: [String]) throws -> [String: Any] {
        let known = Set(candidates)
        guard known.count == candidates.count, !known.isEmpty, !rows.isEmpty,
              Set(rows.map(\.query.id)).count == rows.count,
              rows.allSatisfy({ Set($0.query.relevant).isSubset(of: known) && Set($0.returned).isSubset(of: known) })
        else { throw Failure.invalidMeasurement }
        let positives = rows.filter { !$0.query.relevant.isEmpty }
        let negatives = rows.filter { $0.query.relevant.isEmpty }
        guard !positives.isEmpty else { throw Failure.invalidMeasurement }

        func hits(at k: Int) -> Int {
            positives.filter { !Set($0.returned.prefix(k)).isDisjoint(with: $0.query.relevant) }.count
        }
        let recall = positives.map {
            Double(Set($0.returned.prefix(5)).intersection($0.query.relevant).count) / Double($0.query.relevant.count)
        }.reduce(0, +) / Double(positives.count)
        let reciprocal = positives.map { row in
            row.returned.firstIndex { row.query.relevant.contains($0) }.map { 1 / Double($0 + 1) } ?? 0
        }.reduce(0, +) / Double(positives.count)
        let latencies = rows.map(\.milliseconds).sorted()
        return ["candidates": known.count, "positives": positives.count, "negatives": negatives.count,
                "hitsAt1": hits(at: 1), "hitsAt3": hits(at: 3), "hitsAt5": hits(at: 5),
                "recallAt5": recall, "mrr": reciprocal,
                "negativeQueriesWithResults": negatives.filter { !$0.returned.isEmpty }.count,
                "p95QueryMs": latencies[Int(ceil(Double(latencies.count) * 0.95)) - 1],
                "queries": rows.map(\.json)]
    }

    private func textModel(_ level: DeepSearchLevel, detail: VectorDetail?) async throws -> any TextEmbedder {
        guard let name = level.modelName else { return HashingEmbedder() }
        let found = try await ModelAssets.ensure(name, allowDownload: download, root: models.appendingPathComponent("coreml"))
        let model = try await MLModel.load(contentsOf: found.compiledModel, configuration: MLModelConfiguration())
        if let detail {
            guard let tokenizer = OgmaTokenizer(folder: found.tokenizerFolder) else { throw Failure.missingFixture }
            return OgmaEmbedder(modelName: name, model: model, tokenizer: tokenizer, dimension: detail.dimension,
                                outputName: detail.outputName, relevanceFloor: detail.relevanceFloor)
        }
        let tokenizer = try await AutoTokenizer.from(modelFolder: found.tokenizerFolder)
        return HFEmbedder(modelName: name, model: model, tokenizer: tokenizer, dimension: level.dimension,
                          queryPrefix: level.queryPrefix, docPrefix: level.docPrefix, relevanceFloor: level.hfRelevanceFloor)
    }

    private func text(_ model: any TextEmbedder) async throws -> [String: Any] {
        let items = corpus.documents.map { ClipItem(kind: .text, text: $0.text) }
        let ids = Dictionary(uniqueKeysWithValues: zip(items.map(\.id), corpus.documents.map(\.id)))
        let start = clock.now
        if let asyncModel = model as? GemmaTextEmbedder {
            for tag in TagSpace.names { _ = try checked(await asyncModel.vector(tag), dimension: model.dimension) }
        }
        for item in items {
            let text = SemanticRanker.searchText(item)
            let vector: [Float]
            if let asyncModel = model as? GemmaTextEmbedder { vector = await asyncModel.vector(text) }
            else { vector = model.embed(text) }
            item.embeddings[model.signature] = ModelEmbedding(vector: try checked(vector, dimension: model.dimension))
        }
        let indexing = milliseconds(since: start)
        var results: [String: [ResultRow]] = [:]
        for q in corpus.textQueries {
            let queryStart = clock.now
            let vector: [Float]
            if let asyncModel = model as? GemmaTextEmbedder { vector = await asyncModel.vector(q.text, query: true) }
            else { vector = model.embed(q.text, query: true) }
            _ = try checked(vector, dimension: model.dimension)
            let queryMs = milliseconds(since: queryStart)
            func rank(_ mode: String, using fn: () -> [ClipItem]) {
                let now = clock.now
                let ordered = fn().compactMap { ids[$0.id] }
                results[mode, default: []].append(.init(query: q, returned: ordered,
                                                       milliseconds: queryMs + milliseconds(since: now)))
            }
            rank("neural") { SemanticRanker.neural(query: q.text, items: items, embedder: model) }
            rank("smart") { SemanticRanker.smart(query: q.text, items: items, embedder: model) }
        }
        // General intentionally has no model-derived tags. Use the actual
        // specialist baskets for the category benchmark and keep text modes comparable.
        let defaults = UserDefaults.standard
        let overlays = defaults.object(forKey: "overlayBaskets")
        defaults.set(["dev", "finance"], forKey: "overlayBaskets")
        defer { defaults.set(overlays, forKey: "overlayBaskets") }
        if let asyncModel = model as? GemmaTextEmbedder {
            for tag in TagSpace.names { _ = try checked(await asyncModel.vector(tag), dimension: model.dimension) }
        }
        let classifications = items.map { item in
            item.embeddings[model.signature].map { ClipIndexer.tags(for: $0.vector, embedder: model) } ?? []
        }
        for query in corpus.tagQueries {
            let now = clock.now
            if let asyncModel = model as? GemmaTextEmbedder {
                _ = try checked(await asyncModel.vector(query.text, query: true), dimension: model.dimension)
            }
            let tag = TagSpace.nearestTag(toQuery: query.text, embedder: model)
            let candidates = zip(items, classifications).compactMap { item, assigned in
                tag.map(assigned.contains) == true ? ids[item.id] : nil
            }
            results["tag", default: []].append(.init(query: query, returned: candidates, milliseconds: milliseconds(since: now)))
        }
        return ["signature": model.signature, "indexMs": indexing, "tagBaskets": ["dev", "finance"],
                "metrics": try results.mapValues { try report($0, candidates: corpus.documents.map(\.id)) }]
    }

    private func openVision() async throws -> [String: Any] {
        try await ModelAssets.ensureImageModels(allowDownload: download, root: models.appendingPathComponent("coreml"))
        guard let model = CLIPEmbedder.load() else { throw Failure.invalidVector }
        let start = clock.now
        let pictures = try corpus.pictures.map { picture -> ClipItem in
            let item = ClipItem(kind: .image, text: "")
            let v = try checked(model.embed(imageData: bytes(picture.file)), dimension: CLIPEmbedder.dimension)
            item.embeddings[CLIPEmbedder.signature] = ModelEmbedding(vector: v)
            XCTAssertTrue(item.ocrText == nil)
            return item
        }
        let indexMs = milliseconds(since: start)
        let ids = Dictionary(uniqueKeysWithValues: zip(pictures.map(\.id), corpus.pictures.map(\.id)))
        var rows: [ResultRow] = []
        var single: [[String: Any]] = []
        for query in corpus.pictureQueries {
            let now = clock.now
            let vector = try checked(model.embed(text: query.text), dimension: CLIPEmbedder.dimension)
            let matches = ClipStore.rankImageMatches(queryVector: vector, items: pictures)
            rows.append(.init(query: query, returned: matches.compactMap { ids[$0.0.id] }, milliseconds: milliseconds(since: now)))
            if ["cat", "dog", "miss-snow"].contains(query.id) {
                let sameImage = ClipStore.rankImageMatches(queryVector: vector, items: Array(pictures.prefix(1)))
                single.append(["query": query.id, "returned": sameImage.count])
            }
        }
        try requireCatHit(rows)
        let reference = try checked(model.embed(imageData: bytes("reference.jpg")), dimension: CLIPEmbedder.dimension)
        let referenceHits = ClipStore.rankReferenceImages(queryVector: reference, items: pictures)
        let names = referenceHits.compactMap { ids[$0.0.id] }
        XCTAssertEqual(names.first, "cat-close", "A different encoding and mirror crop should retrieve the source image")
        return ["signature": CLIPEmbedder.signature, "indexMs": indexMs,
                "metrics": try report(rows, candidates: corpus.pictures.map(\.id)),
                "referenceImageTop5": Array(names.prefix(5)), "singlePicture": single]
    }

    private func prepareGemma() async throws -> GemmaMediaEmbedder {
        let asset = GemmaMediaAssets(directory: models.appendingPathComponent("gemma"))
        let url: URL
        if download { url = try await asset.download() }
        else { url = try await asset.verifiedModel() }
        let engine = GemmaMediaEmbedder()
        try await engine.prepare(modelURL: url, cacheURL: models.appendingPathComponent("gemma-runtime"))
        return engine
    }

    private func gemmaPictures(_ engine: GemmaMediaEmbedder) async throws -> [String: Any] {
        let start = clock.now
        var pictures: [(String, [Float])] = []
        for entry in corpus.pictures {
            pictures.append((entry.id, try checked(await engine.embedImage(bytes(entry.file)), dimension: 768)))
        }
        var backgrounds: [[Float]] = []
        for query in GemmaPictureRelevance.backgroundQueries {
            backgrounds.append(try checked(await engine.embedQuery(query), dimension: 768))
        }
        let indexMs = milliseconds(since: start)
        var rows: [ResultRow] = []
        var unfiltered: [ResultRow] = []
        for query in corpus.pictureQueries {
            let now = clock.now
            let vector = try checked(await engine.embedQuery(query.text), dimension: 768)
            let selected = pictures.compactMap { name, image -> (String, Float)? in
                GemmaPictureRelevance.score(query: vector, image: image, backgrounds: backgrounds).map { (name, $0) }
            }.sorted { $0.1 > $1.1 }.map { $0.0 }
            rows.append(.init(query: query, returned: selected, milliseconds: milliseconds(since: now)))
            let raw = pictures.sorted { SemanticRanker.cosine(vector, $0.1) > SemanticRanker.cosine(vector, $1.1) }.map { $0.0 }
            unfiltered.append(.init(query: query, returned: raw, milliseconds: milliseconds(since: now)))
        }
        try requireCatHit(rows)
        return ["signature": GemmaMediaAssets.signature, "indexMs": indexMs,
                "metrics": try report(rows, candidates: pictures.map { $0.0 }),
                "rawCosineControl": try report(unfiltered, candidates: pictures.map { $0.0 })]
    }

    private func requireCatHit(_ rows: [ResultRow]) throws {
        let cat = try XCTUnwrap(rows.first { $0.query.id == "cat" })
        XCTAssertFalse(Set(cat.returned.prefix(3)).isDisjoint(with: cat.query.relevant),
                       "The exact cat query must retrieve a cat photo in the first three results")
    }

    private func mediaEntry(id: UUID, filename: String, duration: Double, digest: String,
                            vectors: [MediaSearchCache.TimedVector],
                            passages: [MediaSearchController.SpeechPassage] = []) -> MediaSearchController.Entry {
        let identity = MediaSearchCache.Identity(contentSHA256: digest, modelRevision: GemmaMediaAssets.signature,
            preprocessingRevision: "jpeg1024-pcm16mono16k-v1", samplingRevision: "v1-balanced")
        return .init(clipID: id, fingerprint: "synthetic-fixture", bookmark: Data(), path: filename,
                     modified: Date(timeIntervalSince1970: 0), size: 0, stillImage: false, preset: "balanced",
                     speech: passages.isEmpty ? "off" : "sampled", speechModel: "turbo",
                     record: .init(identity: identity, duration: duration, vectors: vectors), passages: passages)
    }

    private func gemmaMedia(_ engine: GemmaMediaEmbedder) async throws -> [String: Any] {
        let start = clock.now
        var clips: [ClipItem] = []
        var names: [UUID: String] = [:]
        var entries: [MediaSearchController.Entry] = []
        let audioFiles = corpus.speech.map(\.id) + corpus.sounds.map(\.id) + ["tone"]
        let videoFiles = corpus.videos.map(\.id)
        for name in audioFiles + videoFiles {
            let filename = name + (videoFiles.contains(name) ? ".mp4" : ".wav")
            let url = media.appendingPathComponent(filename)
            let decoder = try await MediaAssetDecoder(url: url)
            defer { decoder.cancel() }
            let metadata = decoder.metadata
            XCTAssertEqual(metadata.hasVideo, videoFiles.contains(name))
            XCTAssertTrue(metadata.hasAudio)
            var moments: [MediaSearchCache.TimedVector] = []
            if metadata.hasVideo {
                let sampling = try MediaSamplingPlan.make(duration: metadata.duration, preset: .balanced, modality: .video)
                try await decoder.frames(plan: sampling) { frame in
                    let vector = try self.checked(await engine.embedImage(frame.jpeg), dimension: 768)
                    moments.append(.init(modality: .video, start: frame.actualTimestamp, end: frame.actualTimestamp, vector: vector))
                }
            }
            let sampling = try MediaSamplingPlan.make(duration: metadata.duration, preset: .balanced, modality: .audio)
            try await decoder.audio(plan: sampling) { window in
                let vector = try self.checked(await engine.embedAudio(window.wav), dimension: 768)
                moments.append(.init(modality: .audio, start: window.start, end: window.end, vector: vector))
            }
            let item = ClipItem(kind: .file, text: filename)
            clips.append(item)
            names[item.id] = name
            let entry = mediaEntry(id: item.id, filename: filename, duration: metadata.duration,
                digest: metadata.contentSHA256, vectors: moments)
            try MediaSearchCache().validate(entry.record)
            entries.append(entry)
        }
        let indexMs = milliseconds(since: start)
        func rank(_ queries: [Query], lane: SearchModality,
                  candidates: [String]) async throws -> ([String: Any], [[String: Any]]) {
            var rows: [ResultRow] = []
            var hits: [[String: Any]] = []
            let eligible = entries.filter { names[$0.clipID].map(candidates.contains) ?? false }
            for q in queries {
                let now = clock.now
                let vector = try self.checked(await engine.embedQuery(q.text), dimension: 768)
                let matches = MediaSearchController.rankEntries(eligible, queryVector: vector, queryIsEmpty: false,
                    modalities: [lane], imageBackgrounds: []).sorted { $0.score > $1.score }
                XCTAssertTrue(matches.allSatisfy { $0.modality == lane })
                rows.append(.init(query: q, returned: matches.compactMap { names[$0.clipID] }, milliseconds: milliseconds(since: now)))
                if let top = matches.first {
                    if lane == .video, q.relevant.contains(names[top.clipID] ?? "") {
                        XCTAssertTrue((0.8...3.8).contains(top.start), "A relevant image exists only during the middle shot")
                    }
                    hits.append(["query": q.id, "clip": names[top.clipID]!, "start": top.start,
                                 "end": top.end, "score": top.score, "source": top.source])
                }
            }
            return (try self.report(rows, candidates: candidates), hits)
        }
        let (sound, audioHits) = try await rank(corpus.soundQueries, lane: .audio, candidates: audioFiles)
        let (motion, videoHits) = try await rank(corpus.videoQueries, lane: .video, candidates: videoFiles)
        let startQuery = clock.now
        let vector = try checked(await engine.embedQuery("cat"), dimension: 768)
        let matches = MediaSearchController.rankEntries(entries, queryVector: vector, queryIsEmpty: false,
            modalities: [.audio, .video], imageBackgrounds: []).sorted { $0.score > $1.score }
        // All uses production rank fusion. Attach an independently relevant text
        // result so an audio/video duplicate cannot displace the only good text.
        let catText = ClipItem(kind: .text, text: "cat care")
        let talkingOrder = matches.filter { $0.modality == .audio }.map(\.clipID)
        let frameOrder = matches.filter { $0.modality == .video }.map(\.clipID)
        var backgrounds: [[Float]] = []
        for prompt in GemmaPictureRelevance.backgroundQueries { backgrounds.append(try await engine.embedQuery(prompt)) }
        var imageRanks: [(UUID, Float)] = []
        for picture in corpus.pictures {
            let item = ClipItem(kind: .image, text: "")
            names[item.id] = picture.id
            clips.append(item)
            let image = try await engine.embedImage(bytes(picture.file))
            if let score = GemmaPictureRelevance.score(query: vector, image: image, backgrounds: backgrounds) {
                imageRanks.append((item.id, score))
            }
        }
        let pictureOrder = imageRanks.sorted { $0.1 > $1.1 }.map { $0.0 }
        let mixed = PanelViewModel.combineSearchResults(query: "cat", scoped: [catText] + clips,
            lanes: [.text: [catText.id], .images: pictureOrder, .audio: talkingOrder, .video: frameOrder])
        XCTAssertEqual(mixed.filter { $0.id == catText.id }.count, 1)
        XCTAssertEqual(Set(mixed.map(\.id)).count, mixed.count)
        XCTAssertTrue(mixed.contains { names[$0.id] == "cat-close" || names[$0.id] == "cats-sofa" },
                      "All search must retain picture-only matches")
        return ["signature": GemmaMediaAssets.signature, "indexMs": indexMs,
                "audio": sound, "video": motion, "audioTopWindows": audioHits, "videoTopFrames": videoHits,
                "mixedCatTop5": mixed.prefix(5).map { names[$0.id] ?? "cat-text" },
                "mixedQueryMs": milliseconds(since: startQuery)]
    }

    private func speech(_ model: MediaSpeechModel, engine: GemmaMediaEmbedder) async throws -> [String: Any] {
        let start = clock.now
        let transcriber = MediaSpeechTranscriber(modelsRoot: models.appendingPathComponent("speech"))
        try await transcriber.prepare(model: model, allowDownload: download)
        let prepareMs = milliseconds(since: start)
        var rows: [[String: Any]] = []
        var totalWords = 0
        var errors = 0
        var entries: [MediaSearchController.Entry] = []
        var names: [UUID: String] = [:]
        for fixture in corpus.speech + [.init(id: "cat-video", text: corpus.speech[0].text)] {
            let file = fixture.id + (fixture.id == "cat-video" ? ".mp4" : ".wav")
            let reader = try await MediaAssetDecoder(url: media.appendingPathComponent(file))
            defer { reader.cancel() }
            let plan = try MediaSpeechTranscriber.fullTranscriptionPlan(duration: reader.metadata.duration)
            var segments: [MediaSpeechSegment] = []
            let started = clock.now
            try await reader.audio(plan: plan) { window in
                segments += try await transcriber.transcribe(wav: window.wav, start: window.start,
                    end: window.end, model: model, language: "en")
            }
            let observed = segments.map(\.text).joined(separator: " ")
            let expected = words(fixture.text)
            let distance = editDistance(words(observed), expected)
            if !segments.isEmpty {
                XCTAssertTrue(segments.allSatisfy { $0.start >= 0 && $0.end > $0.start && $0.end <= reader.metadata.duration + 0.05 })
            }
            errors += distance
            totalWords += expected.count
            rows.append(["clip": fixture.id, "reference": fixture.text, "transcript": observed,
                         "wordErrors": distance, "referenceWords": expected.count,
                         "audioSeconds": reader.metadata.duration, "elapsedMs": milliseconds(since: started),
                         "timestamps": segments.map { [$0.start, $0.end] }])
            var passages: [MediaSearchController.SpeechPassage] = []
            for segment in segments {
                for chunk in MediaSearchController.textChunks(segment.text) {
                    let vector = try checked(await engine.embedDocument(chunk), dimension: 768)
                    passages.append(.init(start: segment.start, end: segment.end, text: chunk, vector: vector))
                }
            }
            let id = UUID()
            names[id] = fixture.id
            entries.append(mediaEntry(id: id, filename: file, duration: reader.metadata.duration,
                digest: reader.metadata.contentSHA256, vectors: [], passages: passages))
        }
        try await transcriber.unload()
        let queries: [Query] = [
            .init(id: "vet", text: "feline veterinary appointment", relevant: ["cat-voice", "cat-video"]),
            .init(id: "sunset", text: "walk across a bridge before sunset", relevant: ["bridge-voice"]),
            .init(id: "brewing", text: "how to make coffee with beans and hot water", relevant: ["coffee-voice"])
        ]
        var ranked: [ResultRow] = []
        for query in queries {
            let now = clock.now
            let vector = try checked(await engine.embedQuery(query.text), dimension: 768)
            let matches = MediaSearchController.rankEntries(entries, queryVector: vector, queryIsEmpty: false,
                modalities: [.audio], imageBackgrounds: []).sorted { $0.score > $1.score }
            XCTAssertTrue(matches.allSatisfy { $0.passage != nil })
            ranked.append(.init(query: query, returned: matches.compactMap { names[$0.clipID] },
                                milliseconds: milliseconds(since: now)))
        }
        return ["artifact": model.variant, "prepareMs": prepareMs, "wordErrorRate": Double(errors) / Double(totalWords),
                "wordErrors": errors, "referenceWords": totalWords, "clips": rows,
                "transcriptSearch": try report(ranked, candidates: Array(names.values))]
    }

    private func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private func editDistance(_ lhs: [String], _ rhs: [String]) -> Int {
        var last = Array(0...rhs.count)
        for (i, word) in lhs.enumerated() {
            var next = [i + 1]
            for (j, other) in rhs.enumerated() {
                next.append(min(last[j + 1] + 1, next[j] + 1, last[j] + (word == other ? 0 : 1)))
            }
            last = next
        }
        return last[rhs.count]
    }

    private func exact() throws -> [String: Any] {
        let token = "VERMILION COMPASS"
        let image = NSImage(size: NSSize(width: 800, height: 180), flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            (token as NSString).draw(at: NSPoint(x: 40, y: 55), withAttributes: [
                .font: NSFont.systemFont(ofSize: 53, weight: .medium), .foregroundColor: NSColor.black
            ])
            return true
        }
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { throw Failure.missingFixture }
        let start = clock.now
        let ocr = ImageUnderstanding.analyzeWithVision(png).text
        XCTAssertTrue(ocr.localizedCaseInsensitiveContains(token), "Vision must recover the fixture from pixels")
        let ocrMs = milliseconds(since: start)
        let txt = media.appendingPathComponent("project-notes.txt")
        let rtf = media.appendingPathComponent("project-notes.rtf")
        let pdf = media.appendingPathComponent("project-notes.pdf")
        try "Meeting marker: AMBER TELESCOPE.".write(to: txt, atomically: true, encoding: .utf8)
        try Data(#"{\rtf1\ansi Meeting marker: IVORY SATELLITE.}"#.utf8).write(to: rtf)
        var box = CGRect(x: 0, y: 0, width: 450, height: 180)
        let buffer = NSMutableData()
        guard let consumer = CGDataConsumer(data: buffer),
              let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else { throw Failure.missingFixture }
        ctx.beginPDFPage(nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "COPPER PLANET", attributes: [
            .font: NSFont.systemFont(ofSize: 28)
        ]))
        ctx.textPosition = CGPoint(x: 40, y: 70)
        CTLineDraw(line, ctx)
        ctx.endPDFPage()
        ctx.closePDF()
        try (buffer as Data).write(to: pdf)

        let storeRoot = FileManager.default.temporaryDirectory.appendingPathComponent("CliphoardBenchmark-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: storeRoot) }
        let store = ClipStore(directory: storeRoot)
        XCTAssertFalse(store.safeMode, "Exact benchmark requires a writable synthetic store")
        let screenshot = ClipItem(kind: .image, text: "")
        screenshot.ocrText = ocr
        store.add(screenshot)
        var exactMatches: [String: Int] = [:]
        exactMatches["ocr"] = store.filtered(kind: .image, query: token, pinnedOnly: false).count
        let defaults = UserDefaults.standard
        let prior = defaults.object(forKey: "documentTextEnabled")
        defaults.set(true, forKey: "documentTextEnabled")
        defer { defaults.set(prior, forKey: "documentTextEnabled") }
        for (file, query) in [(txt, "amber telescope"), (rtf, "ivory satellite"), (pdf, "copper planet")] {
            let item = ClipItem(kind: .file, text: file.lastPathComponent)
            item.filePath = file.path
            item.ocrText = try DocumentTextExtractor.extract(file).text
            store.add(item)
            exactMatches[file.pathExtension] = store.filtered(kind: .file, query: query, pinnedOnly: false).count
        }
        for query in corpus.textQueries where !query.relevant.isEmpty && ["espresso", "traceback"].contains(query.id) {
            for document in corpus.documents where query.relevant.contains(document.id) {
                store.add(ClipItem(kind: .text, text: document.text))
            }
            exactMatches[query.id] = store.filtered(kind: .text, query: query.text, pinnedOnly: false).count
        }
        XCTAssertEqual(exactMatches.count, 6)
        XCTAssertTrue(exactMatches.values.allSatisfy { $0 == 1 }, "\(exactMatches)")
        XCTAssertTrue(store.filtered(kind: nil, query: "underwater volcanic eruption", pinnedOnly: false).isEmpty)
        return ["matches": exactMatches, "ocrMs": ocrMs, "absentQueryReturned": 0]
    }
}
