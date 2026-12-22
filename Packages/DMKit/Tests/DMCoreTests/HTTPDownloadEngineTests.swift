import DMCore
import DMTestSupport
import Foundation
import XCTest

/// HTTPDownloadEngine over URLSessionTransport. DMCurl's tests run the same cases over libcurl.
@MainActor
final class HTTPDownloadEngineTests: XCTestCase {
    private func cases() -> EngineCases { EngineCases(transport: URLSessionTransport()) }

    func testDownloadsFilesAndReportsHTTPErrors() async throws { try await cases().downloadsFilesAndReportsHTTPErrors() }
    func testAddsFilesToAFolderTask() async throws { try await cases().addsFilesToAFolderTask() }
    func testFollowsRedirectsAndUsesTheSuggestedName() async throws { try await cases().followsRedirectsAndUsesTheSuggestedName() }
    func testPausesAndResumesWithRange() async throws { try await cases().pausesAndResumesWithRange() }
    func testChangedFileStartsOver() async throws { try await cases().changedFileStartsOver() }
    func testServerWithoutValidatorStartsOver() async throws { try await cases().serverWithoutValidatorStartsOver() }
    func testResumesAfterARestart() async throws { try await cases().resumesAfterARestart() }
    func testCancelRemovesPartialFiles() async throws { try await cases().cancelRemovesPartialFiles() }
    func testLimitsConnectionsPerHost() async throws { try await cases().limitsConnectionsPerHost() }
    func testBlobEntriesFail() async throws { try await cases().blobEntriesFail() }
    func testRefusedLoginWaitsForTheUser() async throws { try await cases().refusedLoginWaitsForTheUser() }
}
