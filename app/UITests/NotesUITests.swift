import XCTest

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

    /// macOS exec's the binary directly: the XCUITest launch never attaches
    /// a window scene on this machine, and NSWorkspace openApplication drops
    /// configuration.arguments (measured 2026-11-25). The app pulls itself
    /// to the front on launch (NotesApp's -uitest hook).
    private func launchApp() -> XCUIApplication {
        #if os(macOS)
            spawnProcess()
            let app = XCUIApplication(bundleIdentifier: Self.bundleID)
            XCTAssertTrue(app.waitForExistence(timeout: 30), "spawned app did not appear")
            // The test runner holds the frontmost slot between tests; the app's
            // own retrying activation races it. activate() is the authoritative
            // handover the synthesized events require.
            app.activate()
            sleep(2)  // the app's own activation and first paint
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
            for _ in 0..<50
            where NSWorkspace.shared.runningApplications.contains(where: {
                $0.bundleIdentifier == Self.bundleID
            }) {
                usleep(100_000)
            }
            let runner = Bundle(for: NotesUITests.self).bundleURL
            let products =
                runner
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            let binary =
                products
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
        XCTAssertTrue(app.staticTexts["Bananas"].exists, "new note did not appear in the list")

        let editor = openNote(app, titled: "Bananas")
        editor.typeText("\nwhole milk")
        showList(app)
        // Where the caret sat decides which line holds the typed text:
        // match the row loosely.
        let editedRow = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "whole milk")).firstMatch
        XCTAssertTrue(editedRow.waitForExistence(timeout: 10), "edited text did not appear in the list")

        editedRow.tap()
        let reopened = app.textViews.firstMatch
        XCTAssertTrue(reopened.waitForExistence(timeout: 10), "editor did not reopen")
        // The dialog's Delete shares its label with the toolbar's: the last
        // match is the dialog's.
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

    #if os(iOS)
        /// Waits until the editor's text is exactly `expected`, so no step races
        /// the one before it.
        @discardableResult
        private func waitEditorText(_ editor: XCUIElement, _ expected: String, timeout: TimeInterval = 5) -> Bool {
            let expectation = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", expected),
                object: editor
            )
            return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
        }

        func testMarkdownToolbar() throws {
            let app = setUpThroughSetupFlow()
            tapNewNote(app)
            let editor = app.textViews.firstMatch
            XCTAssertTrue(editor.waitForExistence(timeout: 10), "editor did not appear")
            click(editor)
            let bold = app.buttons["Markdown Bold"]
            XCTAssertTrue(
                bold.waitForExistence(timeout: 10), "markdown toolbar did not appear above the keyboard\n\(app.debugDescription)")

            bold.tap()
            waitEditorText(editor, "****")
            editor.typeText("hi")
            waitEditorText(editor, "**hi**")
            editor.typeText("\n")
            app.buttons["Markdown Italic"].tap()
            waitEditorText(editor, "**hi**\n****")
            editor.typeText("yo")
            waitEditorText(editor, "**hi**\n**yo**")
            app.buttons["Markdown Heading"].tap()
            waitEditorText(editor, "**hi**\n# **yo**")
            app.buttons["Markdown Link"].tap()
            waitEditorText(editor, "**hi**\n# [text](url)**yo**")
            editor.typeText("example.com")
            waitEditorText(editor, "**hi**\n# [example.com](url)**yo**")
            app.buttons["Markdown List"].tap()
            waitEditorText(editor, "**hi**\n- # [example.com](url)**yo**")
        }
    #endif

    func testLockAndUnlockNote() throws {
        let app = setUpThroughSetupFlow()
        createNote(app, text: "Secret stash")

        // Lock from the detail toolbar. A note that was never locked has no
        // session key, so the password sheet still appears: a typo must not
        // seal the note under a password nobody can recover.
        let lockToolbarButton = app.buttons["Lock"]
        XCTAssertTrue(
            lockToolbarButton.waitForExistence(timeout: 10), "Lock did not appear in the detail toolbar\n\(app.debugDescription)")
        lockToolbarButton.tap()
        let sheetPassword = app.secureTextFields["Password"]
        XCTAssertTrue(sheetPassword.waitForExistence(timeout: 10), "lock password sheet did not appear\n\(app.debugDescription)")
        click(sheetPassword)
        sheetPassword.typeText(Self.password)
        // Locking runs the KDF twice (verify, then seal); the sheet stays up
        // while it works. The locked detail's own Password field would keep
        // sheetPassword's query alive, so the dismiss is waited on through
        // the sheet's button instead.
        let lockNoteButton = app.buttons["Lock Note"]
        XCTAssertTrue(lockNoteButton.waitForExistence(timeout: 5), "Lock Note button did not appear")
        click(lockNoteButton)
        let sheetGone = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: lockNoteButton)
        wait(for: [sheetGone], timeout: 30)

        // The row shows the locked state.
        showList(app)
        let lockedRow = app.staticTexts["Locked Note"]
        XCTAssertTrue(lockedRow.waitForExistence(timeout: 10), "row did not show the locked state\n\(app.debugDescription)")

        // Unlock from the detail with the same password.
        lockedRow.tap()
        let detailPassword = app.secureTextFields["Password"]
        XCTAssertTrue(detailPassword.waitForExistence(timeout: 10), "locked detail did not appear\n\(app.debugDescription)")
        click(detailPassword)
        detailPassword.typeText(Self.password)
        click(app.buttons["Unlock"])
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 30), "editor did not open after unlock")
        let value = editor.value as? String ?? ""
        XCTAssertTrue(
            value.contains("Secret stash"),
            "unlocked text not visible; editor value: \(value)"
        )

        // Relock the open note: the session holds its key, so no sheet
        // appears and no KDF runs.
        lockToolbarButton.tap()
        let noSheet = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: lockNoteButton)
        wait(for: [noSheet], timeout: 3)
        showList(app)
        XCTAssertTrue(
            lockedRow.waitForExistence(timeout: 10), "row did not show the locked state after relock\n\(app.debugDescription)")
    }
}
