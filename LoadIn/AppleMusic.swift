import Foundation
import MediaPlayer

/// A playlist's songs from Apple Music don't come from the other iPhone: Music adds them to the
/// library itself when it's asked to.
enum AppleMusic {
    /// iOS asks the first time.
    static func isAllowed() async -> Bool {
        await MPMediaLibrary.requestAuthorization() == .authorized
    }

    /// Adds a song by Apple Music's number for it, and returns its number in the library.
    static func add(_ number: Int64) async -> Int64? {
        await withCheckedContinuation { continuation in
            let answer = FirstAnswer(continuation)
            // On some versions of iOS this never comes back, so it isn't waited for forever, and it
            // doesn't get to hold up the screen.
            DispatchQueue.global(qos: .userInitiated).async {
                MPMediaLibrary.default().addItem(withProductID: String(number)) { added, error in
                    if let error = error as NSError? { Core.note("Music didn't add a song: \(error.domain) \(error.code)") }
                    answer.give(added.first.map { Int64(bitPattern: $0.persistentID) }.flatMap { $0 == 0 ? nil : $0 })
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) { answer.give(nil) }
        }
    }

    /// Only the first one counts.
    private final class FirstAnswer: @unchecked Sendable {
        private var continuation: CheckedContinuation<Int64?, Never>?
        private let lock = NSLock()

        init(_ continuation: CheckedContinuation<Int64?, Never>) { self.continuation = continuation }

        func give(_ answer: Int64?) {
            lock.lock()
            defer { lock.unlock() }
            continuation?.resume(returning: answer)
            continuation = nil
        }
    }
}
