// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation

/// URLProtocol-based HTTP stub: serves canned responses matched by URL
/// prefix. Tests build a URLSession whose configuration uses this
/// protocol, then inject that session into the service under test.
/// State is process-global and mutated from parallel test suites, so
/// every access is lock-guarded: unsynchronized dictionary mutation
/// crashes the whole run. Prefix keys should still be unique per test
/// so parallel suites never read each other's canned responses.
final class URLProtocolStub: URLProtocol {
    private static let lock = NSLock()
    private static var storage: [String: (status: Int, body: String)] = [:]
    private static var requestedStorage: [String] = []

    /// Registers a canned reply for a URL prefix.
    static func setResponse(_ reply: (status: Int, body: String), for urlPrefix: String) {
        lock.lock()
        storage[urlPrefix] = reply
        lock.unlock()
    }

    /// Drops one canned reply.
    static func removeResponse(for urlPrefix: String) {
        lock.lock()
        storage.removeValue(forKey: urlPrefix)
        lock.unlock()
    }

    /// Drops every canned reply.
    static func clearResponses() {
        lock.lock()
        storage.removeAll()
        lock.unlock()
    }

    /// Snapshot of all canned replies (for assertions).
    static var responses: [String: (status: Int, body: String)] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    /// Snapshot of every recorded request URL, in order (for assertions).
    static var requestedURLs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return requestedStorage
    }

    /// Forgets all recorded requests.
    static func clearRequests() {
        lock.lock()
        requestedStorage.removeAll()
        lock.unlock()
    }

    /// Forgets recorded requests under one URL prefix (parallel-safe
    /// cleanup: other suites' entries survive).
    static func clearRequests(prefix: String) {
        lock.lock()
        requestedStorage.removeAll { $0.hasPrefix(prefix) }
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url?.absoluteString ?? ""
        let match: (status: Int, body: String)?
        Self.lock.lock()
        Self.requestedStorage.append(url)
        match = Self.storage.first { url.hasPrefix($0.key) }?.value
        Self.lock.unlock()
        guard let match else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        guard let response = HTTPURLResponse(
            url: request.url ?? URL(string: "http://stub")!,
            statusCode: match.status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(match.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

enum StubbedSession {
    /// URLSession whose traffic is served entirely by URLProtocolStub.
    static func make() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [URLProtocolStub.self]
        return URLSession(configuration: config)
    }
}

/// Exclusive lease over a stub whose URL prefix is FIXED (not
/// test-unique): parallel tests that must stub the same real endpoint
/// (graph.microsoft.com and friends) serialize through this actor so
/// registrations never overlap or erase each other mid-flight.
actor StubLease {
    /// The single lease per process: every fixed-URL stub user must go
    /// through THIS instance or the exclusion is meaningless.
    static let shared = StubLease()

    private var held = false

    /// Runs `body` while the response is exclusively registered for
    /// `urlPrefix`. Waits for any current holder first. Returns whatever
    /// `body` returns.
    func withExclusiveResponse<T>(
        _ response: (status: Int, body: String),
        for urlPrefix: String,
        _ body: @Sendable () async -> T
    ) async -> T {
        while held {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        held = true
        defer { held = false }
        URLProtocolStub.setResponse(response, for: urlPrefix)
        let result = await body()
        URLProtocolStub.removeResponse(for: urlPrefix)
        return result
    }
}

/// Request-inspecting URLProtocol stub keyed by URL prefix so parallel tests
/// can assert POST JSON payloads without stepping on each other.
final class RecordingURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest, Data?) -> (Int, String)
    private static let lock = NSLock()
    private static var handlers: [String: Handler] = [:]

    static func setHandler(forPrefix prefix: String, _ handler: @escaping Handler) {
        lock.lock()
        handlers[prefix] = handler
        lock.unlock()
    }

    static func removeHandler(forPrefix prefix: String) {
        lock.lock()
        handlers.removeValue(forKey: prefix)
        lock.unlock()
    }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecordingURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            var data = Data()
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            stream.close()
            body = data
        }
        let url = request.url?.absoluteString ?? ""
        Self.lock.lock()
        let fn = Self.handlers.first { url.hasPrefix($0.key) }?.value
        Self.lock.unlock()
        let (status, reply) = fn?(request, body) ?? (500, "{}")
        guard let response = HTTPURLResponse(
            url: request.url ?? URL(string: "http://stub")!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Thread-safe Sendable accumulator for assertions inside @Sendable URLProtocol handlers.
final class LockedArray<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Element] = []

    func append(_ element: Element) {
        lock.lock()
        storage.append(element)
        lock.unlock()
    }

    func snapshot() -> [Element] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func removeAll() {
        lock.lock()
        storage.removeAll()
        lock.unlock()
    }
}
