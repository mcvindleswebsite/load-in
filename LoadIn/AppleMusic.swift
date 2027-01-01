import Foundation
import MediaPlayer

/// A playlist's songs from Apple Music don't come from the other iPhone: Music adds them to the
/// library itself when it's asked to.
enum AppleMusic {
    enum Answer: Equatable {
        /// With the song's number in the library, if Music told.
        case added(Int64?)
        case refused
        /// On some versions of iOS it never answers. It may have added the song all the same.
        case silent
    }

    /// iOS asks the first time.
    static func isAllowed() async -> Bool {
        await MPMediaLibrary.requestAuthorization() == .authorized
    }

    /// Asks for a song by Apple Music's number for it.
    static func add(_ number: Int64, patience: TimeInterval) async -> Answer {
        await withCheckedContinuation { continuation in
            let first = FirstAnswer(continuation)
            // Not on the main thread, because on some versions of iOS this doesn't return either.
            DispatchQueue.global(qos: .userInitiated).async {
                MPMediaLibrary.default().addItem(withProductID: String(number)) { songs, error in
                    if let error = error as NSError? {
                        Core.note("Music refused a song: \(error.domain) \(error.code)")
                        first.give(.refused)
                    } else {
                        let song = songs.first.map { Int64(bitPattern: $0.persistentID) }
                        first.give(.added(song == 0 ? nil : song))
                    }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + patience) { first.give(.silent) }
        }
    }

    /// Only the first one counts.
    private final class FirstAnswer: @unchecked Sendable {
        private var continuation: CheckedContinuation<Answer, Never>?
        private let lock = NSLock()

        init(_ continuation: CheckedContinuation<Answer, Never>) { self.continuation = continuation }

        func give(_ answer: Answer) {
            lock.lock()
            defer { lock.unlock() }
            continuation?.resume(returning: answer)
            continuation = nil
        }
    }
}
