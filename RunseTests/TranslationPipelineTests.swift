import Foundation
import RunseCore
import XCTest

/// B1: TranslationPipeline unit tests (review B1: the core pipeline
/// had zero tests while every other core piece did).
///
/// The pipeline builds its HTTPProviderClient internally on
/// URLSession.shared, and this task forbids touching business code,
/// so the offline seam is a URLProtocol stub registered on the
/// shared session. No real network, no real key: the stub answers
/// canned SSE streams, and the request log proves which provider
/// (primary or fallback) each segment actually hit.
@MainActor
final class TranslationPipelineTests: XCTestCase {
    private let primary = ProviderProfile.defaultDeepSeek()
    private let fallback = ProviderProfile.qwenMTFlash()
    private let fakeKey = "test-key"

    private var template: PromptTemplate {
        PromptTemplate.builtIns().first(where: { $0.id == PromptTemplate.defaultTranslateID })!
    }

    /// (segment index, partial/final text) delivered by the
    /// pipeline's onSegmentUpdate — the same channel the UI uses to
    /// keep finished segments on screen.
    private var updates: [(Int, String)] = []

    override func setUp() {
        super.setUp()
        updates = []
        StubURLProtocol.reset()
        _ = URLProtocol.registerClass(StubURLProtocol.self)
    }

    override func tearDown() {
        URLProtocol.unregisterClass(StubURLProtocol.self)
        StubURLProtocol.reset()
        super.tearDown()
    }

    // MARK: - 1. Fallback rules (pure logic)

    func testCanFallbackRules() {
        // Cancellation and 401/402: the backup cannot help, so the
        // pipeline must not spend a second call on them.
        XCTAssertFalse(TranslationPipeline.canFallback(for: CancellationError()))
        XCTAssertFalse(TranslationPipeline.canFallback(for: LLMProviderError.invalidStatus(401, "", nil)))
        XCTAssertFalse(TranslationPipeline.canFallback(for: LLMProviderError.invalidStatus(402, "", nil)))
        // 429 / 5xx / timeout / empty output: worth one retry on the backup.
        XCTAssertTrue(TranslationPipeline.canFallback(for: LLMProviderError.invalidStatus(429, "", nil)))
        XCTAssertTrue(TranslationPipeline.canFallback(for: LLMProviderError.invalidStatus(500, "", nil)))
        XCTAssertTrue(TranslationPipeline.canFallback(for: LLMProviderError.invalidStatus(503, "", nil)))
        XCTAssertTrue(TranslationPipeline.canFallback(for: LLMProviderError.timeout))
        XCTAssertTrue(TranslationPipeline.canFallback(for: LLMProviderError.emptyOutput))
        // A missing primary key is not in the no-fallback list: the
        // backup has its own key, so falling back can still succeed.
        XCTAssertTrue(TranslationPipeline.canFallback(for: LLMProviderError.missingAPIKey))
    }

    // MARK: - 2. 401/402 never fall back

    func testPrimary401DoesNotFallBack() async throws {
        StubURLProtocol.setHandler { _ in StubURLProtocol.StubResponse(statusCode: 401) }
        let pipeline = TranslationPipeline()
        let outcome = try await pipeline.translatePartial(
            segments: ["你好"], profile: primary, apiKey: fakeKey,
            targetLanguage: "English", template: template, glossary: [],
            fallbackProfile: fallback, fallbackAPIKey: "test-fallback-key"
        ) { _, _ in }

        XCTAssertFalse(outcome.isComplete)
        XCTAssertEqual(outcome.failedSegmentIndex, 0)
        XCTAssertTrue(outcome.results.isEmpty)
        if case let .invalidStatus(code, _, _)? = outcome.error as? LLMProviderError {
            XCTAssertEqual(code, 401)
        } else {
            XCTFail("expected invalidStatus(401), got \(String(describing: outcome.error))")
        }
        // No request ever reached the fallback provider.
        XCTAssertEqual(StubURLProtocol.loggedModels(), ["deepseek-flash"])
        XCTAssertFalse(pipeline.lastFallbackUsed)
    }

    func testPrimary402DoesNotFallBack() async throws {
        StubURLProtocol.setHandler { _ in StubURLProtocol.StubResponse(statusCode: 402) }
        let pipeline = TranslationPipeline()
        let outcome = try await pipeline.translatePartial(
            segments: ["你好"], profile: primary, apiKey: fakeKey,
            targetLanguage: "English", template: template, glossary: [],
            fallbackProfile: fallback, fallbackAPIKey: "test-fallback-key"
        ) { _, _ in }

        XCTAssertFalse(outcome.isComplete)
        XCTAssertEqual(outcome.failedSegmentIndex, 0)
        if case let .invalidStatus(code, _, _)? = outcome.error as? LLMProviderError {
            XCTAssertEqual(code, 402)
        } else {
            XCTFail("expected invalidStatus(402), got \(String(describing: outcome.error))")
        }
        XCTAssertEqual(StubURLProtocol.loggedModels(), ["deepseek-flash"])
        XCTAssertFalse(pipeline.lastFallbackUsed)
    }

    // MARK: - 3. Throwing wrapper

    func testTranslateThrowsOnFailure() async throws {
        StubURLProtocol.setHandler { _ in StubURLProtocol.StubResponse(statusCode: 401) }
        let pipeline = TranslationPipeline()
        do {
            _ = try await pipeline.translate(
                segments: ["你好"], profile: primary, apiKey: fakeKey,
                targetLanguage: "English", template: template, glossary: []
            ) { _, _ in }
            XCTFail("expected translate to throw")
        } catch {
            if case let .invalidStatus(code, _, _)? = error as? LLMProviderError {
                XCTAssertEqual(code, 401)
            } else {
                XCTFail("expected invalidStatus(401), got \(error)")
            }
        }
    }

    // MARK: - 4. 500 falls back once; usage split by model

    func testFallbackOn500AndUsageSplitByModel() async throws {
        // Primary: first call succeeds, later calls fail 500 (the
        // client attempts those 3 times in total, first try + 2
        // retries, then the pipeline falls back once). Fallback:
        // always succeeds.
        let primaryCalls = RequestCounter()
        StubURLProtocol.setHandler { request in
            if StubURLProtocol.model(of: request) == "qwen-mt-flash" {
                return StubURLProtocol.StubResponse(statusCode: 200, body: StubURLProtocol.sseBody(chunks: [
                    StubURLProtocol.sseChunk(content: "World", usage: ["prompt_tokens": 20, "completion_tokens": 10, "total_tokens": 30]),
                ]))
            }
            if primaryCalls.next() == 1 {
                return StubURLProtocol.StubResponse(statusCode: 200, body: StubURLProtocol.sseBody(chunks: [
                    StubURLProtocol.sseChunk(content: "Hello", usage: ["prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15]),
                ]))
            }
            return StubURLProtocol.StubResponse(statusCode: 500)
        }
        let pipeline = TranslationPipeline()
        let outcome = try await pipeline.translatePartial(
            segments: ["你好", "世界"], profile: primary, apiKey: fakeKey,
            targetLanguage: "English", template: template, glossary: [],
            fallbackProfile: fallback, fallbackAPIKey: "test-fallback-key"
        ) { index, partial in self.updates.append((index, partial)) }

        XCTAssertTrue(outcome.isComplete)
        XCTAssertEqual(outcome.results.map(\.translation), ["Hello", "World"])
        XCTAssertEqual(outcome.results[0].providerID, primary.id)
        XCTAssertEqual(outcome.results[1].providerID, fallback.id)
        XCTAssertTrue(pipeline.lastFallbackUsed)
        // F1: usage is attributed to the model that produced it.
        XCTAssertEqual(pipeline.lastUsage["total_tokens"] ?? -1, 45)
        XCTAssertEqual(pipeline.lastUsageByModel["deepseek-flash"]?["total_tokens"] ?? -1, 15)
        XCTAssertEqual(pipeline.lastUsageByModel["qwen-mt-flash"]?["total_tokens"] ?? -1, 30)
        // The client attempted the 500 three times in total (first try + 2 retries), then one fallback call.
        XCTAssertEqual(
            StubURLProtocol.loggedModels(),
            ["deepseek-flash", "deepseek-flash", "deepseek-flash", "deepseek-flash", "qwen-mt-flash"]
        )
        XCTAssertTrue(updates.contains(where: { $0 == (0, "Hello") }))
        XCTAssertTrue(updates.contains(where: { $0 == (1, "World") }))
    }

    // MARK: - 5. Empty / reasoning-only output is never a translation

    func testEmptyOutputIsNotReturnedAsTranslation() async throws {
        // Reasoning only, no content: the client throws emptyOutput
        // and, with no fallback configured, the run stops there.
        StubURLProtocol.setHandler { _ in
            StubURLProtocol.StubResponse(statusCode: 200, body: StubURLProtocol.sseBody(chunks: [
                StubURLProtocol.sseChunk(reasoning: "let me think this through"),
            ]))
        }
        let pipeline = TranslationPipeline()
        let outcome = try await pipeline.translatePartial(
            segments: ["你好"], profile: primary, apiKey: fakeKey,
            targetLanguage: "English", template: template, glossary: []
        ) { _, _ in }

        XCTAssertFalse(outcome.isComplete)
        XCTAssertEqual(outcome.failedSegmentIndex, 0)
        XCTAssertEqual(outcome.error as? LLMProviderError, .emptyOutput)
        // The reasoning text must not leak into the results.
        XCTAssertTrue(outcome.results.isEmpty)
        XCTAssertEqual(StubURLProtocol.loggedModels(), ["deepseek-flash"])
    }

    func testReasoningOnlyResponseFallsBackToBackup() async throws {
        StubURLProtocol.setHandler { request in
            if StubURLProtocol.model(of: request) == "qwen-mt-flash" {
                return StubURLProtocol.StubResponse(statusCode: 200, body: StubURLProtocol.sseBody(chunks: [
                    StubURLProtocol.sseChunk(content: "World"),
                ]))
            }
            return StubURLProtocol.StubResponse(statusCode: 200, body: StubURLProtocol.sseBody(chunks: [
                StubURLProtocol.sseChunk(reasoning: "let me think this through"),
            ]))
        }
        let pipeline = TranslationPipeline()
        let outcome = try await pipeline.translatePartial(
            segments: ["你好"], profile: primary, apiKey: fakeKey,
            targetLanguage: "English", template: template, glossary: [],
            fallbackProfile: fallback, fallbackAPIKey: "test-fallback-key"
        ) { _, _ in }

        XCTAssertTrue(outcome.isComplete)
        XCTAssertEqual(outcome.results.map(\.translation), ["World"])
        XCTAssertEqual(outcome.results[0].providerID, fallback.id)
        XCTAssertTrue(pipeline.lastFallbackUsed)
    }

    // MARK: - 6. Cancellation keeps finished segments, stops the rest

    func testCancellationPreservesCompletedSegments() async throws {
        // First request answers at once; later requests hang 5s, so
        // the cancellation lands while segment 1 is mid-flight.
        let calls = RequestCounter()
        StubURLProtocol.setHandler { _ in
            if calls.next() == 1 {
                return StubURLProtocol.StubResponse(statusCode: 200, body: StubURLProtocol.sseBody(chunks: [
                    StubURLProtocol.sseChunk(content: "Hello", usage: ["prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2]),
                ]))
            }
            return StubURLProtocol.StubResponse(statusCode: 200, body: StubURLProtocol.sseBody(chunks: [
                StubURLProtocol.sseChunk(content: "World"),
            ]), delay: 5)
        }
        let pipeline = TranslationPipeline()
        let task = Task { @MainActor in
            _ = try await pipeline.translatePartial(
                segments: ["你好", "世界"], profile: primary, apiKey: fakeKey,
                targetLanguage: "English", template: template, glossary: []
            ) { index, partial in self.updates.append((index, partial)) }
        }
        // Wait until segment 0 is delivered and segment 1 is in
        // flight, then cancel.
        let deadline = Date().addingTimeInterval(4)
        while !updates.contains(where: { $0 == (0, "Hello") })
            || StubURLProtocol.loggedRequests().count < 2,
            Date() < deadline
        {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard updates.contains(where: { $0 == (0, "Hello") }),
        StubURLProtocol.loggedRequests().count >= 2
        else {
            task.cancel()
            _ = try? await task.value
            return XCTFail("segment 0 did not finish and segment 1 did not start before the deadline")
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "expected CancellationError, got \(error)")
        }
        // Segment 1 never delivered anything, and no further
        // segment was attempted.
        XCTAssertFalse(updates.contains(where: { $0.0 == 1 }))
        XCTAssertEqual(StubURLProtocol.loggedRequests().count, 2)
    }

    // MARK: - 7. Blank segments pass through without a provider call

    func testBlankSegmentsPassThroughWithoutNetwork() async throws {
        StubURLProtocol.setHandler { _ in
            StubURLProtocol.StubResponse(statusCode: 200, body: StubURLProtocol.sseBody(chunks: [
                StubURLProtocol.sseChunk(content: "Hello"),
            ]))
        }
        let pipeline = TranslationPipeline()
        let outcome = try await pipeline.translatePartial(
            segments: ["", "   ", "你好"], profile: primary, apiKey: fakeKey,
            targetLanguage: "English", template: template, glossary: []
        ) { _, _ in }

        XCTAssertTrue(outcome.isComplete)
        XCTAssertEqual(outcome.results.map(\.translation), ["", "   ", "Hello"])
        XCTAssertEqual(outcome.results.map(\.providerID), [primary.id, primary.id, primary.id])
        // Only the one non-blank segment hit the network.
        XCTAssertEqual(StubURLProtocol.loggedRequests().count, 1)
    }
}

// MARK: - URLProtocol stub (test-only, no business code touched)

/// Answers canned responses for every URLSession.shared request
/// while a test runs. Registered in setUp, removed in tearDown.
private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    struct StubResponse {
        var statusCode: Int
        var headers: [String: String] = [:]
        var body = Data()
        /// Seconds to wait before answering (cancellation tests).
        var delay: TimeInterval = 0
    }

    private static let stateLock = NSLock()
    private nonisolated(unsafe) static var handler: ((URLRequest) -> StubResponse)?
    private nonisolated(unsafe) static var requests: [URLRequest] = []
    /// Model parsed from each logged request's body, in the same
    /// order as `requests` (nil when the body carried no model).
    private nonisolated(unsafe) static var models: [String?] = []

    static func setHandler(_ newHandler: ((URLRequest) -> StubResponse)?) {
        stateLock.withLock { handler = newHandler }
    }

    static func reset() {
        stateLock.withLock { handler = nil; requests = []; models = [] }
    }

    static func loggedRequests() -> [URLRequest] {
        stateLock.withLock { requests }
    }

    static func loggedModels() -> [String] {
        stateLock.withLock { models.compactMap { $0 } }
    }

    /// The "model" field of the request JSON body — tells primary
    /// (deepseek-flash) apart from fallback (qwen-mt-flash).
    /// The model is captured in startLoading() when the request is
    /// logged, because URLSession turns httpBody into httpBodyStream
    /// when it builds the task, so reading httpBody afterwards is
    /// always nil. Handlers run synchronously from startLoading()
    /// right after logging, so the request they receive is the one
    /// just logged; return the model recorded alongside it.
    static func model(of request: URLRequest) -> String? {
        stateLock.withLock {
            if let last = requests.last, last == request {
                return models.last.flatMap { $0 }
            }
            return model(from: bodyData(of: request))
        }
    }

    /// The request body, read once. Prefers httpBody; when
    /// URLSession has already converted it to httpBodyStream, drains
    /// the stream instead. The stub never forwards the request, so
    /// draining the stream has no side effect.
    private static func bodyData(of request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return nil
        }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 {
                break
            }
            data.append(buffer, count: read)
        }
        return data
    }

    /// The "model" field of a JSON request body, if any.
    private static func model(from body: Data?) -> String? {
        guard let body,
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return json["model"] as? String
    }

    /// One SSE stream: a "data: {...}" line per chunk, then [DONE].
    static func sseBody(chunks: [String]) -> Data {
        var text = ""
        for chunk in chunks {
            text += "data: \(chunk)\n\n"
        }
        text += "data: [DONE]\n\n"
        return Data(text.utf8)
    }

    /// One SSE chunk: a content delta, a reasoning delta, or both,
    /// optionally carrying a usage block.
    static func sseChunk(content: String? = nil, reasoning: String? = nil, usage: [String: Int]? = nil) -> String {
        var delta: [String: Any] = [:]
        if let content {
            delta["content"] = content
        }
        if let reasoning {
            delta["reasoning_content"] = reasoning
        }
        var chunk: [String: Any] = [
            "id": "test",
            "model": "deepseek-flash",
            "choices": [["delta": delta]],
        ]
        if let usage {
            chunk["usage"] = usage
        }
        let data = try! JSONSerialization.data(withJSONObject: chunk, options: [])
        return String(data: data, encoding: .utf8)!
    }

    override class func canInit(with _: URLRequest) -> Bool {
        stateLock.withLock { handler != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    private let instanceLock = NSLock()
    private var cancelled = false

    override func startLoading() {
        let stubRequest = request
        let model = StubURLProtocol.model(from: StubURLProtocol.bodyData(of: stubRequest))
        StubURLProtocol.stateLock.withLock {
            StubURLProtocol.requests.append(stubRequest)
            StubURLProtocol.models.append(model)
        }
        let currentHandler = StubURLProtocol.stateLock.withLock { StubURLProtocol.handler }
        guard let currentHandler else { return }
        let stub = currentHandler(stubRequest)
        DispatchQueue.global().async { [weak self] in
            guard let self else { return }
            if stub.delay > 0 {
                Thread.sleep(forTimeInterval: stub.delay)
            }
            let isCancelled = self.instanceLock.withLock { self.cancelled }
            guard !isCancelled,
                  let url = stubRequest.url,
                  let response = HTTPURLResponse(url: url, statusCode: stub.statusCode, httpVersion: "HTTP/1.1", headerFields: stub.headers)
            else
            {
                return
            }
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !stub.body.isEmpty {
                self.client?.urlProtocol(self, didLoad: stub.body)
            }
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        instanceLock.withLock { cancelled = true }
    }
}

/// Thread-safe call counter for scripted stub behavior.
private final class RequestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.withLock { value += 1; return value }
    }
}
