import XCTest
@testable import DMCore

final class LocalTextTests: XCTestCase {
    func testTheKeyIsTheEnglishWithPlaceholders() {
        let name = "ed2k", port: UInt16 = 4662, count = 3
        XCTAssertEqual(LocalText("No tasks").key, "No tasks")
        XCTAssertEqual(LocalText("Install \"\(name)\"").key, "Install \"%@\"")
        // Only a counted number is one for the translator: a port is written without separators.
        XCTAssertEqual(LocalText("Port \(port), \(count: count) files").key, "Port %@, %lld files")
        // A percent sign is one only when the text is a format.
        XCTAssertEqual(LocalText("At 100%").key, "At 100%")
        XCTAssertEqual(LocalText("\(name) at 100%").key, "%@ at 100%%")
    }

    func testWithoutATableTheEnglishIsShown() {
        let name = "a%@b", count = 12345
        XCTAssertEqual(L("At 100%"), "At 100%")
        XCTAssertEqual(L("\"\(name)\" has \(count: count) files, 100%"), "\"a%@b\" has 12345 files, 100%")
        XCTAssertEqual(L("Error: \(UserFacingError("no network"))"), "Error: \(UserFacingError("no network"))")
        XCTAssertEqual(L("Firewall||settings"), "Firewall", "what tells two uses apart is not shown")
        XCTAssertEqual(["One", "Two", "Three"].joinedAsList(), "One, Two, Three")
    }

    /// What platforms without the system's formatting do.
    func testATranslationMayTurnTheOrderAround() {
        let arguments = LocalText("\("One") has \(count: 2)").arguments
        XCTAssertEqual(LocalText.fill("%@: %lld", arguments), "One: 2")
        XCTAssertEqual(LocalText.fill("%2$lld in %1$@, 100%%", arguments), "2 in One, 100%")
        XCTAssertEqual(LocalText.fill("%@ %lld %@ 5%", arguments), "One 2 %@ 5%")
    }

    /// A task keeps its engine; the name shown is today's, whatever language the app was in when it was made.
    func testABuiltInEngineIsNamedAsItIsNow() throws {
        let old = #"{"id":"builtin/webobj","displayName":"Page File","backgroundCapable":true}"#
        XCTAssertEqual(try JSONDecoder().decode(EngineRef.self, from: Data(old.utf8)), .webObject)
        let plugin = EngineRef(id: "official/x", displayName: "X", backgroundCapable: false)
        XCTAssertEqual(try JSONDecoder().decode(EngineRef.self, from: JSONEncoder().encode(plugin)), plugin)
    }
}
