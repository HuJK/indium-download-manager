import DMCore
@testable import DMRuntime
import Foundation
import XCTest

/// Wasm/wit/indium.wit is the one definition: what the app answers, and what it calls, are what is there.
final class InterfaceTests: XCTestCase {
    func testTheAppHasEveryFunctionOfTheDefinition() throws {
        let file = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../../Wasm/wit/indium.wit").standardizedFileURL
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
