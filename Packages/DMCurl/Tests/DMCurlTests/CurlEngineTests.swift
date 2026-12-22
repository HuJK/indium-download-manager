import DMCore
import DMCurl
import DMTestSupport
import Foundation
import XCTest

/// HTTPDownloadEngine over libcurl: the URLSession engine's stand-in on Android, Windows and Linux.
@MainActor
final class CurlEngineTests: XCTestCase {
    private func cases() -> EngineCases { EngineCases(transport: CurlTransport()) }

    func testDownloadsFilesAndReportsHTTPErrors() async throws { try await cases().downloadsFilesAndReportsHTTPErrors() }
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
