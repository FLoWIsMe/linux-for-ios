import TernCore
import XCTest
@testable import Tern

/// Real commands in a session without a view.
final class IOSSystemExecutorTests: XCTestCase {
    private final class Screen: TerminalOutputSink {
        private let lock = NSLock()
        private var bytes: [UInt8] = []
        var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: bytes, as: UTF8.self) }
        func terminalWrite(_ new: [UInt8]) { lock.lock(); bytes += new; lock.unlock() }
    }

    private var home = ""
    private var directoryBefore = ""
    private let screen = Screen()
    private var executor: IOSSystemExecutor!
    private var session: ShellSession!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directoryBefore = FileManager.default.currentDirectoryPath
        home = NSTemporaryDirectory() + "executor-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        executor = IOSSystemExecutor(sessionName: "test-" + UUID().uuidString)
        let configuration = ShellSessionConfiguration(
            homeDirectory: home, environment: SystemEnvironment.shellEnvironment(), historyFileURL: nil, promptStyle: .minimal,
            autosuggestions: false, syntaxHighlighting: false, terminalSize: TerminalSize(columns: 80, rows: 24)
        )
        session = ShellSession(configuration: configuration, executor: executor, output: screen)
        executor.session = session
        session.start()
    }

    override func tearDownWithError() throws {
        session.terminate()
        FileManager.default.changeCurrentDirectoryPath(directoryBefore)
        try? FileManager.default.removeItem(atPath: home)
        try super.tearDownWithError()
    }

    private func waitUntil(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func type(_ text: String) { session.handleInput(Array(text.utf8)) }

    /// The app has one directory, and it belongs to the command that is running. Vim leaves its own for
    /// a moment while it loads its scripts, and a key typed right then must not move the app.
    func testTypingAtACommandDoesNotMoveTheApp() {
        let manager = FileManager.default
        type("mkdir inner; cd inner; cat\r")
        XCTAssertTrue(waitUntil { self.session.runningCommand?.first == "cat" }, screen.text)
        XCTAssertTrue(waitUntil { manager.currentDirectoryPath.hasSuffix("/inner") }, manager.currentDirectoryPath)
        XCTAssertTrue(manager.changeCurrentDirectoryPath("/usr"))
        type("typed\r")
        XCTAssertTrue(waitUntil { self.screen.text.contains("typed\r\ntyped") }, screen.text)
        XCTAssertEqual(manager.currentDirectoryPath, "/usr")
        type("\u{4}")
        XCTAssertTrue(waitUntil { self.session.runningCommand == nil }, screen.text)
    }
}
