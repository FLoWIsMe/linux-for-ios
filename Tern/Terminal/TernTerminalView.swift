import UIKit
import SwiftTerm
import TernCore

/// SwiftTerm's view with the delete key behaviour people expect from an iOS keyboard.
///
/// The software keyboard decides on its own whether the delete key has anything to delete: it
/// looks at the `UITextInput` document behind the view, and SwiftTerm's document is only a shadow
/// of what the keyboard itself typed on the current line. After a tab completion, a history recall
/// or a paste that shadow is empty, so the key did nothing at all, and holding it never got going.
/// This view keeps the document in step with the line being edited at the prompt (without sending
/// anything to the shell), and full of words while a command owns the screen, so every press still
/// reaches the command and a long press speeds up from characters to words, the way it does in every
/// other text field on the system. The keyboard does the speeding up by itself when the document has
/// words to take. When it only repeats the key, `DeleteKeyAccelerator` does it instead.
final class TernTerminalView: TerminalView {
    /// The line being edited at the prompt, or nil while a command or a read owns the input.
    var editorLine: (() -> String?)?
    /// Deletes the word before the cursor and returns true, or returns false when there is no line
    /// editor to do it (a command is running), in which case the command gets a run of backspaces.
    var deleteWordBackward: (() -> Bool)?

    private var accelerator = DeleteKeyAccelerator()
    private var isSyncingDocument = false
    private var syncScheduled = false

    /// Stands in for the command's line in the document while a command runs: each press takes some of
    /// it and sends the command as many backspaces. It has to be words. Given spaces, the keyboard
    /// still takes them one at a time once it has switched to words, at the slower pace it keeps for
    /// words, so a long press slowed down on any line the keyboard had not typed itself: a remote
    /// shell's history, a file in vim.
    private static let filler = String(repeating: "shell ", count: 100)
    /// Topped up when less than this is left, which takes a press of ten seconds.
    private static let fillerMinimum = 300

    override var hasText: Bool { true }

    override func deleteBackward() {
        let action = accelerator.press(at: ProcessInfo.processInfo.systemUptime)
        // While marked text (a composition) or a keyboard chosen range is pending, SwiftTerm has to
        // handle the key itself so its document stays in step with the keyboard.
        let keyboardOwnsRange = markedTextRange != nil || !(selectedTextRange?.isEmpty ?? true)
        switch action {
        case .character:
            super.deleteBackward()
        case .word:
            if keyboardOwnsRange {
                super.deleteBackward()
            } else if deleteWordBackward?() != true {
                // No line editor to ask: ssh, vim or a question owns the line. Only backspaces mean
                // the same to all of them.
                for _ in 0..<lastWordLength { super.deleteBackward() }
            }
        case .pause:
            if keyboardOwnsRange {
                super.deleteBackward()
            }
        }
        scheduleDocumentSync()
    }

    /// The length of the last word in the document, with the spaces after it. While a command runs that
    /// is what was typed at it, or a word of the filler when nobody knows what is on its line.
    private var lastWordLength: Int {
        guard let whole = textRange(from: beginningOfDocument, to: endOfDocument), let document = text(in: whole) else { return 1 }
        let spaces = document.reversed().prefix { $0 == " " }.count
        return max(1, spaces + document.dropLast(spaces).reversed().prefix { $0 != " " }.count)
    }

    /// Enter empties the document, and a command that keeps running reports no change of mode or line.
    override func insertText(_ text: String) {
        super.insertText(text)
        scheduleDocumentSync()
    }

    override func resignFirstResponder() -> Bool {
        accelerator.reset()
        return super.resignFirstResponder()
    }

    // MARK: Text input document

    /// Brings the document up to date on the next turn of the main run loop. Never done inline:
    /// the call may come from inside one of SwiftTerm's own input callbacks, and the document must
    /// only change between them.
    func scheduleDocumentSync() {
        guard !syncScheduled else { return }
        syncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.syncScheduled = false
            self.syncInputDocument()
        }
    }

    /// Makes the document match the prompt line, or tops up the filler while a command runs.
    private func syncInputDocument() {
        guard !isSyncingDocument, markedTextRange == nil,
              let whole = textRange(from: beginningOfDocument, to: endOfDocument) else { return }
        let current = text(in: whole) ?? ""
        let desired: String
        if let line = editorLine?() {
            desired = line
        } else {
            // Whatever was typed since the last top up stays at the end, where the keyboard deletes first.
            let filler = current.commonPrefix(with: Self.filler).count
            if filler >= Self.fillerMinimum { return }
            desired = Self.filler + current.dropFirst(filler)
        }
        guard desired != current else { return }
        // SwiftTerm mirrors every document edit to the terminal as backspaces and text. Nothing may
        // reach the shell for this edit, so the delegate steps aside for its duration; SwiftTerm
        // delivers input synchronously on the main thread, which is where this runs.
        isSyncingDocument = true
        let delegate = terminalDelegate
        terminalDelegate = nil
        replace(whole, withText: desired)
        terminalDelegate = delegate
        isSyncingDocument = false
    }
}
