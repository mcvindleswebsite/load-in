import XCTest

/// Looks at what iOS does with a playlist file in Messages and in Files.
final class Probe: XCTestCase {
    private static var n = 0

    private func look(_ app: XCUIApplication, _ name: String) {
        Self.n += 1
        let path = "/tmp/probe/\(String(format: "%02d", Self.n))-\(name)"
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: path + ".png"))
        try? app.debugDescription.write(toFile: path + ".txt", atomically: true, encoding: .utf8)
    }

    private func any(_ app: XCUIApplication, _ format: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: format)).firstMatch
    }

    override func setUp() {
        continueAfterFailure = true
    }

    func test1Copy() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "text"]
        app.launch()
        let copy = any(app, "identifier == 'actionGroupCell' AND label == 'Copy'")
        print("PROBE share sheet: \(copy.waitForExistence(timeout: 30))")
        sleep(1)
        if copy.exists { copy.tap() }
        sleep(3)
        look(app, "copied")
    }

    func test2Messages() {
        let messages = XCUIApplication(bundleIdentifier: "com.apple.MobileSMS")
        messages.launch()
        sleep(6)
        let talk = messages.cells.firstMatch
        if talk.exists { talk.tap(); sleep(3) }
        let field = any(messages, "identifier == 'messageBodyField'")
        field.tap()
        sleep(3)
        look(messages, "field")
        for name in ["Continue", "Not Now", "OK"] {
            let button = messages.buttons[name]
            if button.exists { button.tap(); sleep(2) }
        }
        let paste = any(messages, "label == 'Paste'")
        for _ in 0..<3 where !paste.exists {
            field.press(forDuration: 1.2)
            sleep(2)
        }
        look(messages, "menu")
        guard paste.exists else { return }
        paste.tap()
        sleep(4)
        look(messages, "pasted")
        let send = any(messages, "identifier == 'sendButton' OR label == 'Send' OR label == 'send'")
        if send.exists { send.tap() }
        sleep(5)
        look(messages, "sent")
        let transcript = messages.collectionViews["TranscriptCollectionView"]
        let file = transcript.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Tapes' OR label CONTAINS[c] 'loadin' OR label CONTAINS 'Load In'")).firstMatch
        print("PROBE bubble: \(file.exists)")
        if file.exists { file.tap() } else { transcript.cells.element(boundBy: max(0, transcript.cells.count - 1)).tap() }
        sleep(5)
        look(messages, "tapped")
        openIt(messages)
    }

    func test3Contact() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "playlists"]
        app.launch()
        sleep(6)
        let person = any(app, "label CONTAINS 'Goes to'")
        print("PROBE goes to: \(person.exists)")
        guard person.exists else { return look(app, "nobody") }
        person.tap()
        sleep(5)
        look(app, "contacts")
        // One with several numbers, then one with a single one.
        for name in ["Kate Bell", "John Appleseed", "Anna Haro"] {
            let contact = any(app, "label CONTAINS '\(name)'")
            guard contact.exists, contact.isHittable else { continue }
            contact.tap()
            sleep(3)
            look(app, "chosen")
            break
        }
        let number = any(app, "label CONTAINS '555' AND elementType != 48")
        if number.exists, number.isHittable { number.tap(); sleep(3); look(app, "number") }
    }

    /// From a preview to Load In, whichever way there is.
    private func openIt(_ app: XCUIApplication) {
        let us = XCUIApplication()
        if us.state != .runningForeground {
            for format in ["label CONTAINS 'Load In' AND elementType == 9", "label == 'Share'", "identifier == 'QLOverlayDefaultActionButtonAccessibilityIdentifier'", "label CONTAINS[c] 'share'"] {
                let way = any(app, format)
                guard way.exists, way.isHittable else { continue }
                way.tap()
                sleep(4)
                look(app, "shared")
                break
            }
        }
        if us.state != .runningForeground {
            let target = any(app, "label CONTAINS 'Load In' AND NOT (label CONTAINS 'playlist')")
            if target.exists { target.tap(); sleep(5) }
        }
        print("PROBE state of Load In: \(us.state.rawValue)")
        look(us, "loadin")
    }
}
