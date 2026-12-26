import DMCore
@testable import DMRuntime
import DMTestSupport
import Foundation
import XCTest

/// Wasm/wit/indium.wit is the one definition: what the app answers, and what it calls, are what is there.
final class InterfaceTests: XCTestCase {
    override class func setUp() { Engines.chosen }

    /// The one rule of handles: a record with `kind` and `id`, and an interface with the kind's name whose functions all take that
    /// `id` first. An environment to come has all of them with that.
    func testEveryHandleIsOfOneShape() throws {
        let file = sourceFile(#filePath).appendingPathComponent("../../../../../Wasm/wit/indium.wit").standardizedFileURL
        let text = try String(contentsOf: file, encoding: .utf8)
        let records = text.matches(of: #/record ([a-z-]+) \{(?:\s*///[^\n]*\n)*\s*kind: string,\s*id: (?:string|task-id),/#).map { String($0.1) }
        XCTAssertEqual(records.sorted(), ["page", "picked-file", "picked-folder", "subtask", "tab", "task-handle"], "a record of each kind")
        XCTAssertEqual(records.count, HandleKind.allCases.count)
        for kind in HandleKind.allCases {
            let interface = try XCTUnwrap(text.components(separatedBy: "\ninterface \(kind.rawValue) {").last?.components(separatedBy: "\n}\n").first, kind.rawValue)
            let functions = interface.matches(of: #/\n  %?([a-z-]+): async func\(([a-z-]+)/#)
            XCTAssertEqual(functions.count, kind.operations.count, kind.rawValue)
            for function in functions { XCTAssertEqual(function.2, "id", "\(kind.rawValue).\(function.1)") }
        }
    }

    func testTheAppHasEveryFunctionOfTheDefinition() throws {
        let file = sourceFile(#filePath).appendingPathComponent("../../../../../Wasm/wit/indium.wit").standardizedFileURL
        let text = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").filter { !$0.contains("///") && !$0.hasPrefix("//") }.joined(separator: "\n")
        func camel(_ name: Substring) -> String {
            let parts = name.drop { $0 == "%" }.split(separator: "-")
            return parts.prefix(1).joined() + parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
        }
        var atOnce: [String] = [], later: [String] = []
        for interface in text.split(separator: "\ninterface ").dropFirst() {
            let name = camel(interface.prefix { $0 != " " }), body = interface.components(separatedBy: "\nworld ")[0]
            for function in body.matches(of: #/\n  (%?[a-z-]+): (async )?func\(/#) {
                if function.2 == nil { atOnce.append("\(name).\(camel(function.1))") } else { later.append("\(name).\(camel(function.1))") }
            }
        }
        let asked = Set(later).filter { $0.hasPrefix("engine.") || $0.hasPrefix("daemon.") }
        XCTAssertEqual(Set(atOnce), Set(ProgramCalls.atOnce))
        XCTAssertEqual(Set(later).subtracting(asked), Set(ProgramCalls.later))
        // What the app calls: a script has an answer to each (indium.js).
        let script = try Prelude.source("indium")
        let methods = Set(script.matches(of: #/\n    '((?:engine|daemon)\.[A-Za-z]+)':/#).map { String($0.1) })
        // (Whether there is an onStart at all is only a script's to say; a page's requests come without base64.)
        XCTAssertEqual(methods.subtracting(["engine.starts"]), asked.subtracting(["daemon.request"]))
    }
}
