import XCTest

/// PLAN.md stage 5 UI tests: first-device setup, create, edit, delete.
/// Hermetic: launch arguments swap the server for the app's in-process
/// FakeServerAPI and point the store and Keychain at a per-test temp
/// directory, so nothing touches notes.example.com or the real master key.
final class NotesUITests: XCTestCase {
    private static let password = "bridge lantern cactus"
    private static let bundleID = "com.newlix.notesapp"

    private var tempDirectory: URL!

    override func setUpWithError() throws {
        continueAfterFailure = false
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notes-uitest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        super.tearDown()
        #if os(macOS)
        // Never leave an app instance behind: the next launch would adopt it
        // (see spawnApp).
        for running in NSWorkspace.shared.runningApplications
        where running.bundleIdentifier == Self.bundleID {
            running.terminate()
        }
        #endif
        // Keep the directory on failure: the fake server's file is the first
        // place to look when a relaunch test loses its data.
        if testRun?.failureCount == 0 {
            try? FileManager.default.removeItem(at: tempDirectory)
        } else {
            print("UITEST TEMP DIR KEPT: \(tempDirectory.path)")
        }
    }

    /// Launches the app hermetically and returns it for querying. macOS
    /// exec's the binary directly: the XCUITest launch never attaches a
    /// window scene on this machine, and NSWorkspace openApplication drops
    /// configuration.arguments — measured 2026-11-25, which once pointed a
    /// test at the real server. The app pulls itself to the front on launch
    /// (NotesApp's -uitest hook).
    private func launchApp() -> XCUIApplication {
        #if os(macOS)
        spawnProcess()
        let app = XCUIApplication(bundleIdentifier: Self.bundleID)
        XCTAssertTrue(app.waitForExistence(timeout: 30), "spawned app did not appear")
        // The test runner holds the frontmost slot between tests; the app's
        // own retrying activation races it. activate() is the authoritative
        // handover the synthesized events require.
        app.activate()
        sleep(2) // the app's own activation and first paint
        return app
        #else
        let app = XCUIApplication()
        app.launchArguments = [
            "-uitest-fake-api",
            "-uitest-temp-store", tempDirectory.path,
        ]
        app.launch()
        return app
        #endif
    }

    #if os(macOS)
    /// A leftover instance would be adopted by XCUIApplication(bundleIdentifier:),
    /// with the wrong temp directory and server, so nothing may be alive.
    private func spawnProcess() {
        for running in NSWorkspace.shared.runningApplications
        where running.bundleIdentifier == Self.bundleID {
            running.terminate()
        }
        for _ in 0..<50 where NSWorkspace.shared.runningApplications.contains(where: {
            $0.bundleIdentifier == Self.bundleID
        }) {
            usleep(100_000)
        }
        let runner = Bundle(for: NotesUITests.self).bundleURL // PlugIns/NotesUITests_macOS.xctest
        let products = runner
            .deletingLastPathComponent() // Contents/PlugIns
            .deletingLastPathComponent() // Runner.app/Contents
            .deletingLastPathComponent() // Runner.app
            .deletingLastPathComponent() // Products/Debug
        let binary = products
            .appendingPathComponent("Notes.app")
            .appendingPathComponent("Contents/MacOS/Notes")
        let process = Process()
        process.executableURL = binary
        process.arguments = ["-uitest-fake-api", "-uitest-temp-store", tempDirectory.path]
        do {
            try process.run()
        } catch {
            XCTFail("could not launch \(binary.path): \(error)")
        }
    }
    #endif

    /// Password twice, then the list (no recovery code: the password is the
    /// only way in, user 2026-11-25). Every test starts here because the app
    /// has no data without the setup flow.
    private func setUpThroughSetupFlow() -> XCUIApplication {
        let app = launchApp()

        let firstPassword = app.secureTextFields.element(boundBy: 0)
        XCTAssertTrue(firstPassword.waitForExistence(timeout: 30), "setup screen did not appear\n\(app.debugDescription)")
        click(firstPassword)
        firstPassword.typeText(Self.password)
        let secondPassword = app.secureTextFields.element(boundBy: 1)
        click(secondPassword)
        secondPassword.typeText(Self.password)
        click(app.buttons["Set Password"])

        XCTAssertTrue(
            listAppeared(app, timeout: 30),
            "note list did not appear after setup"
        )
        return app
    }

    /// click on macOS (press(forDuration:) has a stricter foreground gate),
    /// tap on iOS.
    private func click(_ element: XCUIElement) {
        #if os(macOS)
        element.click()
        #else
        element.tap()
        #endif
    }

    /// The list is up when New Note exists — directly, or behind the toolbar
    /// overflow popup: a narrow window hides it there (measured on a 900 pt
    /// window, macOS 27.2).
    private func listAppeared(_ app: XCUIApplication, timeout: TimeInterval) -> Bool {
        if app.buttons["New Note"].waitForExistence(timeout: timeout) { return true }
        return app.popUpButtons["more toolbar items"].waitForExistence(timeout: 5)
    }

    /// Clicks New Note, opening the toolbar overflow popup when the button
    /// is hidden in it.
    private func tapNewNote(_ app: XCUIApplication) {
        let newNote = app.buttons["New Note"]
        if newNote.waitForExistence(timeout: 5) {
            click(newNote)
            return
        }
        let more = app.popUpButtons["more toolbar items"]
        XCTAssertTrue(more.waitForExistence(timeout: 5), "New Note is nowhere: neither the toolbar nor its overflow")
        click(more)
        let item = app.menuItems["New Note"]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "New Note not in the toolbar overflow menu")
        click(item)
    }

    /// On iPhone the editor pushes over the list; on macOS both panes are
    /// always visible. Returns to the list where a list assertion can run.
    private func showList(_ app: XCUIApplication) {
        let back = app.buttons["BackButton"]
        if back.exists {
            back.tap()
        }
        XCTAssertTrue(listAppeared(app, timeout: 10), "list did not reappear")
    }

    private func createNote(_ app: XCUIApplication, text: String) -> XCUIElement {
        tapNewNote(app)
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10), "editor did not appear")
        click(editor)
        editor.typeText(text)
        return editor
    }

    private func openNote(_ app: XCUIApplication, titled title: String) -> XCUIElement {
        let row = app.staticTexts[title]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "row \(title) not in list\n\(app.debugDescription)")
        row.tap()
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10), "editor did not open")
        click(editor)
        return editor
    }

    func testSetupFlowShowsList() throws {
        setUpThroughSetupFlow()
    }

    func testCreateEditDeleteNote() throws {
        let app = setUpThroughSetupFlow()

        _ = createNote(app, text: "Bananas")
        showList(app)
        // The row title is the note's first non-empty line.
        XCTAssertTrue(app.staticTexts["Bananas"].exists, "new note did not appear in the list")

        let editor = openNote(app, titled: "Bananas")
        editor.typeText("\nwhole milk")
        showList(app)
        // The typed text landed in the note; where the caret sat decides
        // which line holds it, so match the row loosely.
        let editedRow = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "whole milk")).firstMatch
        XCTAssertTrue(editedRow.waitForExistence(timeout: 10), "edited text did not appear in the list")

        // Reopen and delete from the editor's toolbar; the list drops the row.
        editedRow.tap()
        let reopened = app.textViews.firstMatch
        XCTAssertTrue(reopened.waitForExistence(timeout: 10), "editor did not reopen")
        // The confirmation dialog's destructive button shares the "Delete"
        // label with the toolbar button; the last match is the dialog's.
        let deleteButtons = app.buttons.matching(NSPredicate(format: "label == %@", "Delete"))
        let deleteButton = deleteButtons.firstMatch
        XCTAssertTrue(deleteButton.waitForExistence(timeout: 5), "Delete button did not appear")
        deleteButton.tap()
        let dialogCount = deleteButtons.count
        XCTAssertTrue(dialogCount > 1, "delete confirmation dialog did not appear")
        deleteButtons.element(boundBy: dialogCount - 1).tap()
        let rowGone = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: editedRow)
        wait(for: [rowGone], timeout: 10)
    }

    func testRelaunchKeepsNotes() throws {
        let app = setUpThroughSetupFlow()
        createNote(app, text: "Persisted note")
        showList(app)
        XCTAssertTrue(app.staticTexts["Persisted note"].exists)

        app.terminate()
        let relaunched = launchApp()
        XCTAssertTrue(
            relaunched.staticTexts["Persisted note"].waitForExistence(timeout: 30),
            "the note did not survive a relaunch\n\(relaunched.debugDescription)"
        )
    }
}
