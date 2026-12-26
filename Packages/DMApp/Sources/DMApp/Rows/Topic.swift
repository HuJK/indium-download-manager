import DMCore
import Foundation
import Observation

/// The screens' side.
protocol TopicScreens {
    /// What `Core.screens` has under that name from now on: JSON.
    static func show(_ name: String, _ data: Data)
    /// The least time between two looks at a topic: downloads change many times a second.
    static var pause: Duration { get }
}

/// Something a screen shows. It is made again when what it read has changed, and sent when it is different then.
@MainActor
final class Topic {
    private let name: String
    private let screens: any TopicScreens.Type
    private let make: @MainActor () -> (any Encodable)?
    private var sent: Data?
    private var last = ContinuousClock.now - .seconds(1)
    private var hasEnded = false
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()

    init(_ name: String, on screens: any TopicScreens.Type, _ make: @escaping @MainActor () -> (any Encodable)?) { (self.name, self.screens, self.make) = (name, screens, make) }

    /// Nobody shows it any more.
    func end() {
        hasEnded = true
        screens.show(name, Data("null".utf8))
    }

    /// The screens were not there when it was sent.
    func sendAgain() { if let sent { screens.show(name, sent) } }

    func look() {
        guard !hasEnded else { return }
        last = .now
        let value = withObservationTracking(make) { [weak self] in
            // It is told before the change, and only once: look again when all of it has happened.
            Task { @MainActor [weak self] in
                guard let self else { return }
                let due = last + screens.pause
                if due > .now { try? await Task.sleep(until: due, clock: .continuous) }
                look()
            }
        }
        let data = value.flatMap { try? Self.encoder.encode($0) } ?? Data("null".utf8)
        guard data != sent else { return }
        sent = data
        screens.show(name, data)
    }
}

/// A page that is open. It is made again whenever what it read has changed.
@MainActor
final class FormPage {
    let id: String
    private let make: @MainActor () -> Form
    /// It is gone, whoever closed it.
    private let gone: @MainActor () -> Void
    private var topic: Topic?
    private var actions: [String: (JSONValue) -> Void] = [:]
    private static var last = 0

    init(gone: @escaping @MainActor () -> Void = {}, _ make: @escaping @MainActor () -> Form) {
        Self.last += 1
        (id, self.make, self.gone) = ("page/\(Self.last)", make, gone)
    }

    // MARK: For the places it is in

    func begin(on screens: any TopicScreens.Type) {
        guard topic == nil else { return }
        topic = Topic(id, on: screens) { [weak self] in
            guard let self else { return nil }
            var writer = FormWriter()
            let form = writer.write(make())
            actions = writer.actions
            return form
        }
        topic?.look()
    }

    func end() {
        topic?.end()
        topic = nil
        gone()
    }

    func sendAgain() { topic?.sendAgain() }

    func act(_ name: String, _ value: JSONValue) { actions[name]?(value) }
}
