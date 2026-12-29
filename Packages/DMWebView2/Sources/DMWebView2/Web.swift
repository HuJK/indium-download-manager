import CWebView2
import DMRuntime
import Foundation

/// The C side, as the main actor sees it: who hears of what happens to a page or a place, by its number.
@MainActor
enum Web {
    /// One thing that happened (CWebView2/webview.cpp says which there are).
    struct Event {
        var what: String, a: String, b: String, number: Int64
        /// Not 0: the engine waits for an answer.
        var wait: Int64
        /// The body of a request to the app (`own`).
        var body = Data()

        func answer(_ yes: Bool, _ text: String = "", page: Int64 = 0) { indium_web_answer(wait, yes ? 1 : 0, text, page) }
    }

    private static var last: Int64 = 0
    private static var ears: [Int64: @MainActor (Event) -> Void] = [:]
    private static var answers: [Int64: Answer] = [:]
    /// What each page still has to answer, and which of its sessions: it ends with them.
    private static var asked: [Int64: [Int64: String]] = [:]
    private static var hasBegun = false

    static func begin(_ loader: URL) {
        guard !hasBegun else { return }
        hasBegun = true
        indium_web_begin(loader.path) { page, what, a, b, number, wait in
            let what = String(cString: what), isOwn = what == "own"
            var event = Event(what: what, a: String(cString: a), b: isOwn ? "" : String(cString: b), number: number, wait: wait)
            if isOwn { event.body = Data(bytes: b, count: Int(number)) }
            DispatchQueue.main.async { [event] in MainActor.assumeIsolated { Web.hear(page, event) } }
        }
    }

    static func number() -> Int64 {
        last += 1
        return last
    }

    static func listen(_ number: Int64, _ ear: @escaping @MainActor (Event) -> Void) { ears[number] = ear }

    /// The page, or the place, is gone: nobody hears of it, and what it was asked comes to an end.
    static func forget(_ number: Int64) {
        ears[number] = nil
        interrupt(number)
    }
    /// What it was asked so far comes to nothing. `session`: only what that one was asked.
    static func interrupt(_ number: Int64, session: String? = nil) {
        for (question, of) in asked[number] ?? [:] where session == nil || session == of {
            asked[number]?[question] = nil
            answers.removeValue(forKey: question)?.end(.failure(gone))
        }
        if asked[number]?.isEmpty == true { asked[number] = nil }
    }

    static var gone: JSHostError { JSHostError("Error", "the page is closed") }

    fileprivate static func hear(_ page: Int64, _ event: Event) {
        guard event.what != "answered", event.what != "cleared" else { return answered(page, event) }
        if let ear = ears[page] { ear(event) } else if event.wait != 0 { event.answer(false) }
    }

    private static func answered(_ page: Int64, _ event: Event) {
        asked[page]?[event.number] = nil
        guard let waiting = answers.removeValue(forKey: event.number) else { return }
        let value = (try? JSHostValue.parse(event.b)) ?? .object([:])
        guard event.what == "answered", !event.a.isEmpty else { return waiting.end(.success(value)) }
        waiting.end(.failure(JSHostError("Error", value["error"]?["message"]?.stringValue ?? value["message"]?.stringValue ?? "WebView2 \(event.a)")))
    }

    /// What a page will have said. (What is in here is not the main actor's by itself. It has to be, or the answer may come while somebody just begins to
    /// wait for it, who then waits for ever.)
    @MainActor
    final class Answer {
        private var result: Result<JSHostValue, any Error>?
        private var waiting: [CheckedContinuation<JSHostValue, any Error>] = []

        func end(_ result: Result<JSHostValue, any Error>) {
            self.result = result
            waiting.forEach { $0.resume(with: result) }
            waiting = []
        }
        func value() async throws -> JSHostValue {
            if let result { return try result.get() }
            return try await withCheckedThrowingContinuation { waiting.append($0) }
        }
    }

    /// Asks a page something now.
    static func ask(_ page: Int64, session: String = "", _ begin: @MainActor (_ number: Int64) -> Void) -> Answer {
        let answer = Answer(), question = number()
        guard ears[page] != nil else {
            answer.end(.failure(gone))
            return answer
        }
        answers[question] = answer
        asked[page, default: [:]][question] = session
        begin(question)
        return answer
    }
}
