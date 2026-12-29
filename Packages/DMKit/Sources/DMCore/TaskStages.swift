import Foundation

// What an engine says of a task besides its bytes (docs/architecture.md, the task and its engine): the stages it goes through,
// how far the present one is, and what its own fields are like now.

/// A part of the work the user sees by itself: "Downloading", then "Converting".
public struct TaskStage: Codable, Hashable, Sendable {
    public var id: String
    public var title: String
    /// How much of the whole it is, next to the others'.
    public var weight: Double

    public init(id: String, title: String, weight: Double = 1) {
        self.id = id
        self.title = title
        self.weight = weight.isFinite && weight > 0 ? weight : 0
    }
}

/// How far the present stage is, by bytes or otherwise.
public struct StageProgress: Codable, Hashable, Sendable {
    /// One of the task's `stages`; nil where it has none.
    public var stage: String?
    public var fraction: Double?
    public var receivedBytes: Int64?
    public var expectedBytes: Int64?

    public init(stage: String? = nil, fraction: Double? = nil, receivedBytes: Int64? = nil, expectedBytes: Int64? = nil) {
        self.stage = stage
        self.fraction = fraction.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
        self.receivedBytes = receivedBytes
        self.expectedBytes = expectedBytes
    }

    /// 0...1, or nil when nobody knows.
    public var done: Double? {
        if let fraction { return fraction }
        guard let receivedBytes, let expectedBytes, expectedBytes > 0 else { return nil }
        return min(1, max(0, Double(receivedBytes) / Double(expectedBytes)))
    }
}

/// What one of the task's own fields (`taskOptions`) is like now, where it is not as declared.
public struct FieldState: Codable, Hashable, Sendable {
    public var enabled: Bool?
    public var shown: Bool?
    public var title: String?

    public init(enabled: Bool? = nil, shown: Bool? = nil, title: String? = nil) {
        self.enabled = enabled
        self.shown = shown
        self.title = title
    }

    /// What is not said stays as it was.
    func with(_ new: FieldState) -> FieldState { FieldState(enabled: new.enabled ?? enabled, shown: new.shown ?? shown, title: new.title ?? title) }
}

/// `fields`: a new value, and what the field is like.
public struct FieldChange: Hashable, Sendable {
    public var value: JSONValue?
    public var state: FieldState

    public init(value: JSONValue? = nil, state: FieldState = FieldState()) {
        self.value = value
        self.state = state
    }
}

extension DownloadTask {
    /// The stage it is at.
    public var stage: TaskStage? {
        guard let stages, let first = stages.first else { return nil }
        return stages.first { $0.id == stageProgress?.stage } ?? first
    }

    /// The whole work, 0...1, for what shows one bar for everything (the Live Activity, the Dock): the stages before this one,
    /// and what is done of it. Nil when nobody knows.
    public var overallFraction: Double? {
        if state == .completed || state == .seeding { return 1 }
        guard let stages, let now = stage else { return fractionCompleted }
        let all = stages.reduce(0) { $0 + $1.weight }
        guard all > 0 else { return fractionCompleted }
        let before = stages.prefix { $0.id != now.id }.reduce(0) { $0 + $1.weight }
        return min(1, (before + now.weight * (stageProgress?.done ?? 0)) / all)
    }

    /// What `progress` says of the stage. A report without a name is about the present one.
    mutating func report(_ progress: EngineProgress) {
        guard stages != nil || progress.fraction != nil || stageProgress != nil else { return }
        let named = progress.stage.flatMap { name in stages?.contains { $0.id == name } == true ? name : nil }
        stageProgress = StageProgress(stage: named ?? stage?.id, fraction: progress.fraction, receivedBytes: progress.receivedBytes, expectedBytes: progress.expectedBytes)
    }

    /// `stages`: another list may come later (whether a file needs converting is often known once it is here).
    mutating func plan(_ new: [TaskStage]) {
        var known = Set<String>()
        let new = new.filter { !$0.id.isEmpty && known.insert($0.id).inserted }
        stages = new.isEmpty ? nil : new
        if new.isEmpty || stageProgress?.stage.map({ name in !new.contains { $0.id == name } }) == true { stageProgress = nil }
    }

    /// `fields`.
    mutating func change(_ fields: [String: FieldChange]) {
        for (name, change) in fields {
            if let value = change.value {
                var descriptor = effectiveDescriptor
                descriptor.options[name] = value
                self.descriptor = descriptor
            }
            if change.state != FieldState() { fieldStates = (fieldStates ?? [:]).merging([name: change.state]) { $0.with($1) } }
        }
    }

    /// Nobody works on it, and nobody is about to.
    public var isIdle: Bool { [.completed, .paused, .failed].contains(state) }

    /// The fields the user can use now, as they are now: all of them while the task is not done, then those that say so
    /// (`always`). A button needs a program that runs, or says that it does not.
    public func usable(_ declared: [PluginField]) -> [(field: PluginField, isEnabled: Bool)] {
        declared.compactMap { field in
            let now = fieldStates?[field.name], isAlways = field.always == true
            guard now?.shown != false, state != .completed || isAlways else { return nil }
            var field = field
            if let title = now?.title { field.title = title }
            return (field, now?.enabled != false && (field.kind != .action || isAlways || [.downloading, .seeding, .needsUser].contains(state)))
        }
    }

    /// The values its engine reported for these fields (`taskInfo`), in their order.
    /// - Parameter live: what it says now (`TaskStore.liveProgress`).
    public func info(_ declared: [PluginField], live: EngineProgress?) -> [(field: PluginField, value: JSONValue)] {
        let known = live.map(\.info).flatMap { $0.isEmpty ? nil : $0 } ?? info
        return declared.compactMap { field in
            guard !isIdle || field.always == true, let value = known?[field.name], value != .null, value != .string("") else { return nil }
            return (field, value)
        }
    }
}

extension PluginField {
    /// A number as the field takes it: whole where `step` says so, and between `min` and `max`.
    public func fitting(_ number: Double) -> Double {
        var number = number
        if let step, step > 0 { number = (number / step).rounded() * step }
        if let max { number = Swift.min(number, max) }
        if let min { number = Swift.max(number, min) }
        return number
    }
}
