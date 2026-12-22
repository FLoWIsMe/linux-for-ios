import XCTest
@testable import TernCore

#if os(macOS) || os(Linux)
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Stands in for ios_system. `ssh` runs until it is told to finish or interrupted, and keystrokes go
/// where the test says they go.
private final class StubExecutor: CommandExecutor {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var state = (routing: CommandInputRouting.cooked, started: [[String]](), interrupts: 0, stdin: Int32(-1))

    var routing: CommandInputRouting {
        get { lock.lock(); defer { lock.unlock() }; return state.routing }
        set { lock.lock(); state.routing = newValue; lock.unlock() }
    }
    var started: [[String]] { lock.lock(); defer { lock.unlock() }; return state.started }
    var interrupts: Int { lock.lock(); defer { lock.unlock() }; return state.interrupts }
    /// What the running command was given as its standard input.
    var stdin: Int32 { lock.lock(); defer { lock.unlock() }; return state.stdin }

    func finish() { release.signal() }

    func commandExists(_ name: String) -> Bool { ["ssh", "next"].contains(name) }
    func availableCommands() -> [String] { ["next", "ssh"] }
    func run(_ command: ExternalCommand) -> Int32 {
        lock.lock()
        state.started.append(command.argv)
        state.stdin = command.stdin
        lock.unlock()
        if command.argv[0] == "ssh" { release.wait() }
        return 0
    }
    func interruptRunningCommand() {
        lock.lock()
        state.interrupts += 1
        lock.unlock()
        release.signal()
    }
    func inputRouting() -> CommandInputRouting { routing }
}

/// Where keystrokes and Ctrl-C end up while a command runs.
final class CommandInputTests: XCTestCase {
    private var home = ""
    private var terminal: FakeTerminal!
    private var executor: StubExecutor!
    private var session: ShellSession!
    /// The terminal the command asks its questions on, as ios_system's tty pipe.
    private var tty: (read: Int32, write: Int32)!

    override func setUpWithError() throws {
        try super.setUpWithError()
        home = NSTemporaryDirectory() + "tern-input-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        terminal = FakeTerminal()
        executor = StubExecutor()
        tty = try XCTUnwrap(FileDescriptorIO.makePipe())
        let configuration = ShellSessionConfiguration(
            homeDirectory: home, environment: [:], historyFileURL: nil, promptStyle: .minimal,
            autosuggestions: false, syntaxHighlighting: false, terminalSize: TerminalSize(columns: 80, rows: 24)
        )
        session = ShellSession(configuration: configuration, executor: executor, output: terminal)
        session.start()
        XCTAssertTrue(waitUntil { self.atPrompt })
    }

    override func tearDownWithError() throws {
        session?.terminate()
        executor.finish()
        session = nil
        FileDescriptorIO.closeQuietly(tty.read)
        FileDescriptorIO.closeQuietly(tty.write)
        try? FileManager.default.removeItem(atPath: home)
        try super.tearDownWithError()
    }

    private var atPrompt: Bool { terminal.screen.hasSuffix("$ ") && session.mode == .prompt }

    @discardableResult
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func type(_ text: String) { session.handleInput(Array(text.utf8)) }

    /// Runs `line` and turns raw mode on, which ssh does as it starts.
    private func startRaw(_ line: String) {
        type(line + "\r")
        XCTAssertTrue(waitUntil { self.session.runningCommand?.first == "ssh" })
        session.setRawInput(true)
    }

    /// Everything waiting in a pipe right now.
    private func drain(_ fd: Int32) -> [UInt8] {
        var result: [UInt8] = []
        while FileDescriptorIO.hasUnreadBytes(fd) {
            var byte: UInt8 = 0
            guard read(fd, &byte, 1) == 1 else { break }
            result.append(byte)
        }
        return result
    }

    func testAnswersReachTheQuestionInRawMode() {
        startRaw("ssh host")
        executor.routing = .question(tty.write)
        type("yes\r")
        XCTAssertEqual(drain(tty.read), Array("yes\n".utf8))
        XCTAssertEqual(drain(executor.stdin), [], "the answer went to standard input")
        // The question is answered; from here on the remote side gets the keys.
        executor.routing = .raw
        type("ls\r")
        XCTAssertEqual(drain(executor.stdin), Array("ls\r".utf8))
        XCTAssertEqual(drain(tty.read), [])
        executor.finish()
        XCTAssertTrue(waitUntil { self.atPrompt })
    }

    func testCtrlCAtAQuestionLeavesTheWholeLine() {
        startRaw("ssh host; next")
        executor.routing = .question(tty.write)
        type("ye")
        type("\u{3}")
        XCTAssertEqual(drain(tty.read), Array("ye".utf8) + [0x03])
        // ssh reads the key and exits by itself, with status 0.
        executor.finish()
        XCTAssertTrue(waitUntil { self.atPrompt })
        XCTAssertEqual(executor.started, [["ssh", "host"]], "the line went on after Ctrl-C")
        XCTAssertEqual(session.shell.lastExitStatus, 130)
        XCTAssertEqual(executor.interrupts, 0)
    }

    func testCtrlCInterruptsACommandThatIgnoresItsQuestion() {
        startRaw("ssh host")
        executor.routing = .question(tty.write)
        type("\u{3}")
        XCTAssertTrue(waitUntil { self.atPrompt })
        XCTAssertEqual(executor.interrupts, 1)
    }

    func testCtrlCInterruptsARawCommandThatIsNotReading() {
        // ssh, still connecting. Someone has already typed the answer they expect to need.
        startRaw("ssh host")
        type("next\r")
        type("\u{3}")
        XCTAssertTrue(waitUntil { self.atPrompt }, terminal.screen)
        XCTAssertEqual(executor.interrupts, 1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(executor.started, [["ssh", "host"]], "what was typed at ssh ran as a command")
        XCTAssertTrue(terminal.screen.contains("^C"))
    }

    func testCtrlCBelongsToARawCommandThatReads() {
        startRaw("ssh host")
        type("\u{3}")
        XCTAssertEqual(drain(executor.stdin), [0x03])
        RunLoop.main.run(until: Date().addingTimeInterval(ShellSession.unreadInterruptDelay + 0.3))
        XCTAssertEqual(executor.interrupts, 0)
        // Busy for a moment now, but it has shown that it reads the keyboard.
        type("\u{3}")
        RunLoop.main.run(until: Date().addingTimeInterval(ShellSession.unreadInterruptDelay + 0.3))
        XCTAssertEqual(executor.interrupts, 0)
        XCTAssertNotNil(session.runningCommand)
    }

    func testCtrlCInterruptsARawCommandWithoutAKeyboard() {
        startRaw("ssh host < /dev/null")
        type("\u{3}")
        XCTAssertEqual(executor.interrupts, 1)
        XCTAssertTrue(waitUntil { self.atPrompt })
    }

    func testPagersKeepCtrlC() {
        startRaw("ssh host; next")
        executor.routing = .rawToDescriptor(tty.write)
        type("\u{3}")
        type("q")
        XCTAssertEqual(drain(tty.read), [0x03, UInt8(ascii: "q")])
        executor.finish()
        XCTAssertTrue(waitUntil { self.atPrompt })
        XCTAssertEqual(executor.started, [["ssh", "host"], ["next"]])
        XCTAssertEqual(executor.interrupts, 0)
    }
}

final class QuestionInputTests: XCTestCase {
    private func feed(_ text: String) -> [UInt8] {
        var question = QuestionInput()
        return question.feed(Array(text.utf8))
    }

    func testOnlyWhatAnAnswerIsMadeOfGetsThrough() {
        XCTAssertEqual(feed("yes\r"), Array("yes\n".utf8))
        XCTAssertEqual(feed("a\u{1b}[Db\tc\u{1b}\r"), Array("abc\n".utf8), "arrow, tab and escape are not text")
        XCTAssertEqual(feed("no\u{3}"), Array("no".utf8) + [0x03])
        XCTAssertEqual(feed("\u{4}"), [0x04])
        XCTAssertEqual(feed("\u{1b}[200~pass word\n\u{1b}[201~"), Array("pass word\n".utf8))
    }

    func testDeletingStopsWhereTheAnswerStarts() {
        XCTAssertEqual(feed("\u{7f}\u{7f}"), [], "that would wipe the question off the screen")
        XCTAssertEqual(feed("n\u{7f}\u{7f}\u{7f}y"), [0x6e, 0x7f, 0x79])
        XCTAssertEqual(feed("no\r\u{7f}"), Array("no\n".utf8), "a sent answer is out of reach")
    }

    func testDeletingTakesWholeCharacters() {
        XCTAssertEqual(feed("aé\u{7f}"), Array("aé".utf8) + [0x7f, 0x7f])
        XCTAssertEqual(feed("ab cd \u{17}"), Array("ab cd ".utf8) + [0x7f, 0x7f, 0x7f])
        XCTAssertEqual(feed("ab cd\u{15}"), Array("ab cd".utf8) + [0x7f, 0x7f, 0x7f, 0x7f, 0x7f])
    }
}
#endif
