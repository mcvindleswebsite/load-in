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

    func test1Compose() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "text"]
        app.launch()
        sleep(10)
        look(app, "compose")
        for format in ["identifier == 'sendButton'", "label == 'Send'", "label == 'send'", "identifier CONTAINS[c] 'send'"] {
            let send = any(app, format)
            if send.exists, send.isHittable {
                send.tap()
                sleep(4)
                look(app, "sent")
                break
            }
        }
    }

    func test2Messages() {
        let messages = XCUIApplication(bundleIdentifier: "com.apple.MobileSMS")
        messages.launch()
        sleep(6)
        look(messages, "messages")
        for name in ["Continue", "Not Now", "OK"] {
            let button = messages.buttons[name]
            if button.exists { button.tap(); sleep(2) }
        }
        let talk = messages.cells.firstMatch
        if talk.exists { talk.tap(); sleep(4); look(messages, "talk") }
        let file = any(messages, "label CONTAINS 'Tapes' OR label CONTAINS 'loadin' OR label CONTAINS 'Load In playlist'")
        if file.exists {
            file.tap()
            sleep(4)
            look(messages, "tapped")
            openIt(messages)
        }
    }

    func test3Files() {
        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        files.launch()
        sleep(6)
        look(files, "files")
        for name in ["Browse", "On My iPhone"] {
            let place = any(files, "label == '\(name)'")
            if place.exists { place.tap(); sleep(2); look(files, "in") }
        }
        let file = any(files, "label BEGINSWITH 'Tapes'")
        if file.exists {
            file.tap()
            sleep(5)
            look(files, "tapped")
            openIt(files)
        }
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
