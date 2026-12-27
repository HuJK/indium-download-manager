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
    func testStopsWithTheApp() async throws { try await cases().stopsWithTheApp() }
    func testGoesOnAfterALostConnection() async throws { try await cases().goesOnAfterALostConnection() }
    func testBeginsAgainOnlySoOften() async throws { try await cases().beginsAgainOnlySoOften() }
    func testSaysAtOnceThatNobodyIsThere() async throws {
        #if os(Windows)
        // The app's transport there does (DMCurl, the same case).
        throw XCTSkip("Foundation hears of a refused connection after a minute on Windows")
        #endif
        try await cases().saysAtOnceThatNobodyIsThere()
    }
    func testAsksAgainAfterASleep() async throws { try await cases().asksAgainAfterASleep() }
    func testChangedFileStartsOver() async throws { try await cases().changedFileStartsOver() }
    func testServerWithoutValidatorStartsOver() async throws { try await cases().serverWithoutValidatorStartsOver() }
    func testFetchesWhatIsWantedFirst() async throws { try await cases().fetchesWhatIsWantedFirst() }
    func testLeavesAConnectionThatIsStuck() async throws { try await cases().leavesAConnectionThatIsStuck() }
    func testResumesWithPartsLeftOut() async throws { try await cases().resumesWithPartsLeftOut() }
    func testKeepsTheOrderWhereTheServerDoes() async throws { try await cases().keepsTheOrderWhereTheServerDoes() }
    func testResumesAfterARestart() async throws { try await cases().resumesAfterARestart() }
    func testCancelRemovesPartialFiles() async throws { try await cases().cancelRemovesPartialFiles() }
    func testLimitsConnectionsPerHost() async throws { try await cases().limitsConnectionsPerHost() }
    func testLimitsTheFilesOfATask() async throws { try await cases().limitsTheFilesOfATask() }
    func testBlobEntriesFail() async throws { try await cases().blobEntriesFail() }
    func testRefusedLoginWaitsForTheUser() async throws { try await cases().refusedLoginWaitsForTheUser() }
}
