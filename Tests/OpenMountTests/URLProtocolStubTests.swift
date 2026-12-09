// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation

/// The URLProtocol stub mechanism: a stubbed session serves canned
/// responses by URL prefix and records every request. This is the
/// transport seam for RC-client and dependency-downloader tests.
@Suite
struct URLProtocolStubTests {

    @Test func servesCannedResponseAndRecordsRequest() async throws {
        let prefix = "http://stub-test-\(UUID().uuidString).example/"
        URLProtocolStub.setResponse((200, #"{"diskCache":{"bytesUsed":42}}"#), for: prefix + "vfs/stats")

        let session = StubbedSession.make()
        let (data, response) = try await session.data(
            from: URL(string: prefix + "vfs/stats")!)

        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(data: data, encoding: .utf8) == #"{"diskCache":{"bytesUsed":42}}"#)
        #expect(URLProtocolStub.requestedURLs.contains(prefix + "vfs/stats"))

        URLProtocolStub.removeResponse(for: prefix + "vfs/stats")
        URLProtocolStub.clearRequests(prefix: prefix)
    }

    @Test func failsRequestsMatchingNoResponse() async {
        let prefix = "http://stub-unmatched-\(UUID().uuidString).example/"
        let session = StubbedSession.make()

        do {
            _ = try await session.data(from: URL(string: prefix + "nope")!)
            Issue.record("expected a transport error for an unstubbed URL")
        } catch {
            // Expected: URLError via didFailWithError.
            #expect((error as? URLError) != nil)
        }
        URLProtocolStub.clearRequests(prefix: prefix)
    }
}
