import Foundation

/// Which of a page's titles a recording is named after. A page that changes without loading (YouTube) has
/// the site's name, or the last video's, when its player begins; the right one comes later, and after the
/// end perhaps the next video's. So each media source keeps the title the page had while it played, and the
/// longest one, the video and not the ad before it, gives the recording its name.
public struct RecordingTitles: Sendable {
    private struct Video: Sendable {
        var length = 0.0
        var title: String?
        var page: URL?
        var ended = false
    }

    private var videos: [String: Video] = [:]
    private var current: String?
    /// The last title since the recording was asked for; nil: it has not changed.
    private var latest: String?
    private var page: URL?
    private var told: String?

    /// `page`: where the page was when the recording was asked for.
    public init(page: URL?) { self.page = page }

    /// The page got another title. Returns the recording's when that changed.
    public mutating func page(is title: String, at url: URL?) -> String? {
        latest = title
        // After the end another address means another video, unless one is playing by then (`plays`).
        if let current, let video = videos[current], !video.ended || video.page == url {
            videos[current]!.title = title
            videos[current]!.page = url
        }
        page = url
        return change()
    }

    /// The player is on this media source, `length` seconds long as far as known.
    public mutating func plays(_ source: String, length: Double, ended: Bool, at url: URL?) -> String? {
        if source != current {
            current = source
            if videos[source] == nil { videos[source] = Video(title: latest, page: url) }
        }
        videos[source]!.length = max(videos[source]!.length, length)
        videos[source]!.ended = ended
        return change()
    }

    private mutating func change() -> String? {
        // Nothing plays yet: the page's.
        let best = videos.isEmpty ? latest : videos.values.max { $0.length < $1.length }?.title
        guard let best, best != told else { return nil }
        told = best
        return best
    }
}
