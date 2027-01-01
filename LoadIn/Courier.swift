import Contacts
import ContactsUI
import MessageUI
import UIKit

/// The parts of iOS that hand things to other people.
@MainActor
enum Courier {
    enum Result {
        case sent, cancelled
        /// This iPhone can't send it that way.
        case unable
    }

    /// iOS doesn't hold on to the one that waits for an answer, so that has to happen here.
    private static var waiting: NSObject?

    static var canText: Bool {
        MFMessageComposeViewController.canSendText() && MFMessageComposeViewController.canSendAttachments()
    }

    /// Opens a text with the update in it, one after the other if it's in parts.
    static func text(_ parcel: Parcel, to number: String) async -> Result {
        for (index, file) in parcel.files.enumerated() {
            let part = parcel.files.count > 1 ? " (\(index + 1) of \(parcel.files.count))" : ""
            let words = "“\(parcel.name)” has changed\(part). Tap the file and open it in Load In."
            let result = await text(words, with: URL(fileURLWithPath: file), to: number)
            guard result == .sent else { return result }
        }
        return .sent
    }

    private static func text(_ words: String, with file: URL, to number: String) async -> Result {
        guard waiting == nil, canText, let top = await top() else { return .unable }
        let screen = MFMessageComposeViewController()
        screen.body = words
        if !number.isEmpty { screen.recipients = [number] }
        guard screen.addAttachmentURL(file, withAlternateFilename: nil) else {
            Core.note("Messages doesn't take the file")
            return .unable
        }
        // Swiping it away wouldn't say how it ended.
        screen.isModalInPresentation = true
        return await withCheckedContinuation { continuation in
            let delegate = TextDelegate { result in
                waiting = nil
                continuation.resume(returning: result)
            }
            waiting = delegate
            screen.messageComposeDelegate = delegate
            top.present(screen, animated: true)
        }
    }

    /// AirDrop, and every app that takes files.
    static func share(_ parcel: Parcel) async -> Result {
        guard waiting == nil, let top = await top() else { return .unable }
        let screen = UIActivityViewController(activityItems: parcel.files.map { URL(fileURLWithPath: $0) }, applicationActivities: nil)
        waiting = screen
        return await withCheckedContinuation { continuation in
            screen.completionWithItemsHandler = { activity, completed, _, _ in
                // Backing out of one app leads back to the choice, which isn't the end yet.
                guard waiting != nil, completed || activity == nil else { return }
                waiting = nil
                continuation.resume(returning: completed ? .sent : .cancelled)
            }
            top.present(screen, animated: true)
        }
    }

    /// Lets someone pick a phone number. iOS shows the contacts itself, so this app never sees them.
    static func chooseContact() async -> (name: String, number: String)? {
        guard waiting == nil, let top = await top() else { return nil }
        let screen = CNContactPickerViewController()
        screen.displayedPropertyKeys = [CNContactPhoneNumbersKey]
        screen.predicateForEnablingContact = NSPredicate(format: "phoneNumbers.@count > 0")
        // With one number there's nothing to choose.
        screen.predicateForSelectionOfContact = NSPredicate(format: "phoneNumbers.@count == 1")
        screen.isModalInPresentation = true
        return await withCheckedContinuation { continuation in
            let delegate = ContactDelegate { choice in
                waiting = nil
                continuation.resume(returning: choice)
            }
            waiting = delegate
            screen.delegate = delegate
            top.present(screen, animated: true)
        }
    }

    /// Whatever is in front, once it has stopped moving: iOS doesn't show anything over a screen
    /// that's still on its way in or out.
    private static func top() async -> UIViewController? {
        var top: UIViewController?
        for _ in 0..<20 {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            top = scenes.first { $0.keyWindow != nil }?.keyWindow?.rootViewController
            while let next = top?.presentedViewController { top = next }
            if let top, !top.isBeingPresented, !top.isBeingDismissed { return top }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return top
    }
}

private final class TextDelegate: NSObject, MFMessageComposeViewControllerDelegate {
    private let done: @MainActor (Courier.Result) -> Void

    init(_ done: @escaping @MainActor (Courier.Result) -> Void) { self.done = done }

    func messageComposeViewController(_ controller: MFMessageComposeViewController, didFinishWith result: MessageComposeResult) {
        let done = done
        controller.dismiss(animated: true) {
            Task { @MainActor in done(result == .sent ? .sent : .cancelled) }
        }
    }
}

private final class ContactDelegate: NSObject, CNContactPickerDelegate {
    private let done: @MainActor ((name: String, number: String)?) -> Void

    init(_ done: @escaping @MainActor ((name: String, number: String)?) -> Void) { self.done = done }

    func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) {
        finish(contact, number: contact.phoneNumbers.first?.value)
    }

    func contactPicker(_ picker: CNContactPickerViewController, didSelect contactProperty: CNContactProperty) {
        finish(contactProperty.contact, number: contactProperty.value as? CNPhoneNumber)
    }

    func contactPickerDidCancel(_ picker: CNContactPickerViewController) {
        let done = done
        Task { @MainActor in done(nil) }
    }

    private func finish(_ contact: CNContact, number: CNPhoneNumber?) {
        let done = done
        let choice = number.map { (name: Self.name(of: contact) ?? $0.stringValue, number: $0.stringValue) }
        Task { @MainActor in done(choice) }
    }

    /// What they're called, as short as it gets. Asking a contact for something iOS didn't pass
    /// along would be a crash.
    private static func name(of contact: CNContact) -> String? {
        for key in [CNContactNicknameKey, CNContactGivenNameKey, CNContactOrganizationNameKey] where contact.isKeyAvailable(key) {
            if let name = contact.value(forKey: key) as? String, !name.isEmpty { return name }
        }
        return nil
    }
}
