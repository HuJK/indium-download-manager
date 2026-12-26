import DMCore
import Foundation

/// The player's window (`FilmPlayer.kt`): it reads most films by itself, from an address of this app's, and the others through FFmpeg.
/// What it plays, and in which order, is the shared `FilePlayer`'s.
@MainActor
final class FilmWindow: FilmScreen {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Player", isDirectory: true)

    func comeToFront() { Kotlin.ask("player/show") }
    func wait(for film: Film) { Kotlin.ask("player/wait", ["number": .number(Double(film.number)), "title": .string(film.title), "isSound": .bool(film.isSound)]) }
    func open(_ address: FilmAddress, of film: Film) {
        Kotlin.ask("player/open", ["number": .number(Double(film.number)), "url": .string(address.url.absoluteString), "at": .number(address.at), "isPaused": .bool(address.isPaused)])
    }
    func steps(next: Bool, previous: Bool) { Kotlin.ask("player/steps", ["next": .bool(next), "previous": .bool(previous)]) }
    func close() { Kotlin.ask("player/close") }
    func log(_ text: String) { Kotlin.log(text) }
}
