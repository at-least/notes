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

        let passwordField = app.secureTextFields.element(boundBy: 0)
        XCTAssertTrue(passwordField.waitForExistence(timeout: 30), "setup screen did not appear\n\(app.debugDescription)")
        click(passwordField)
        passwordField.typeText(Self.password)
        click(app.buttons["Set Password"])

        XCTAssertTrue(
            isListShown(app, timeout: 30),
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

    /// The list is shown when New Note exists — directly, or behind the
    /// toolbar overflow popup: a narrow window hides it there (measured on a
    /// 900 pt window, macOS 27.2).
    private func isListShown(_ app: XCUIApplication, timeout: TimeInterval) -> Bool {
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
        XCTAssertTrue(isListShown(app, timeout: 10), "list did not reappear")
    }

    private func createNote(_ app: XCUIApplication, text: String) -> XCUIElement {
        tapNewNote(app)
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10), "editor did not appear")
        click(editor)
        editor.typeText(text)
        return editor
    }

    /// Polls the fake server's state file until `check` holds: the debounced
    /// push has landed, so the store's rows have server versions.
    private func waitForServerState(
        _ check: @escaping ([String: Any]) -> Bool, timeout: TimeInterval = 10
    ) {
        let fileURL = tempDirectory.appendingPathComponent("fake-server.json")
        let predicate = NSPredicate { _, _ in
            guard
                let data = try? Data(contentsOf: fileURL),
                let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let notes = state["notes"] as? [String: Any]
            else { return false }
            return check(state)
        }
        let matched = XCTNSPredicateExpectation(predicate: predicate, object: nil)
        XCTAssertEqual(
            XCTWaiter.wait(for: [matched], timeout: timeout), .completed,
            "the fake server state never matched within \(timeout)s"
        )
    }

    private func waitForServerPush(timeout: TimeInterval = 10) {
        waitForServerState({ ($0["notes"] as? [String: Any])?.isEmpty == false }, timeout: timeout)
    }

    private func deleteNote(_ app: XCUIApplication, row: XCUIElement) throws {
        row.swipeLeft()
        let swipeDelete = app.buttons["Delete"]
        XCTAssertTrue(swipeDelete.waitForExistence(timeout: 5), "swipe Delete action did not appear")
        swipeDelete.tap()
        // The delete lands at once; the undo offer is the visible trace that
        // the tap did.
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "delete did not offer Undo")
        waitForServerState { state in
            let notes = state["notes"] as? [String: [String: Any]] ?? [:]
            return !notes.isEmpty && notes.values.allSatisfy { ($0["deleted"] as? Bool) == true }
        }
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

    /// A brand-new note is dirty and empty, so its editor takes focus on its
    /// own: the keyboard comes up with no tap on the editor.
    func testNewNoteFocusesTheEditor() throws {
        let app = setUpThroughSetupFlow()
        tapNewNote(app)
        XCTAssertTrue(
            app.keyboards.firstMatch.waitForExistence(timeout: 10),
            "the keyboard did not appear after New Note\n\(app.debugDescription)")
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

        // The delete below must hit a pushed note: an unpushed one is hard
        // deleted, and no tombstone exists to keep it out of a broken list.
        waitForServerPush()
        editedRow.swipeLeft()
        let swipeDelete = app.buttons["Delete"]
        XCTAssertTrue(swipeDelete.waitForExistence(timeout: 5), "swipe Delete action did not appear")
        swipeDelete.tap()
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "delete did not offer Undo")
        // The row must vanish at once, before the debounced sync (2s) can
        // clean a tombstone out of the store: a longer wait would also pass
        // on a notes() that lists deleted rows, once the sync removes the
        // tombstone for real.
        let rowGone = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: editedRow)
        wait(for: [rowGone], timeout: 1.5)
    }

    /// The Undo offer is the delete's only trace, and it must not sit
    /// forever: five seconds after the delete the note is gone for good.
    func testUndoOfferExpiresAfterFiveSeconds() throws {
        let app = setUpThroughSetupFlow()
        _ = createNote(app, text: "Ephemeral")
        showList(app)
        waitForServerPush()
        try deleteNote(app, row: app.staticTexts["Ephemeral"])
        let undoGone = expectation(
            for: NSPredicate(format: "exists == 0"), evaluatedWith: app.buttons["Undo"]
        )
        wait(for: [undoGone], timeout: 8)
    }

    /// Tapping the Undo offer brings the deleted note back to the list.
    func testUndoRestoresTheDeletedNote() throws {
        let app = setUpThroughSetupFlow()
        _ = createNote(app, text: "Undone")
        showList(app)
        waitForServerPush()
        try deleteNote(app, row: app.staticTexts["Undone"])
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "delete did not offer Undo")
        undo.tap()
        XCTAssertTrue(
            app.staticTexts["Undone"].waitForExistence(timeout: 10),
            "the deleted note did not come back after Undo\n\(app.debugDescription)"
        )
    }

    func testNewNoteReusesTheEmptyNote() throws {
        let app = setUpThroughSetupFlow()
        tapNewNote(app)
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10), "editor did not appear")
        showList(app)
        tapNewNote(app)
        showList(app)
        XCTAssertEqual(
            app.staticTexts.matching(NSPredicate(format: "label == %@", "New Note")).count, 1,
            "New Note created another note instead of reopening the empty one"
        )
    }

    func testSearchFiltersNotes() throws {
        let app = setUpThroughSetupFlow()
        createNote(app, text: "apple pie recipe")
        showList(app)
        createNote(app, text: "banana bread recipe")
        showList(app)

        let searchField = app.searchFields.firstMatch
        XCTAssertTrue(searchField.waitForExistence(timeout: 10), "search field did not appear\n\(app.debugDescription)")
        click(searchField)
        searchField.typeText("apple")

        XCTAssertTrue(
            app.staticTexts["apple pie recipe"].waitForExistence(timeout: 10),
            "the matching note left the list"
        )
        let bananaGone = expectation(
            for: NSPredicate(format: "exists == 0"), evaluatedWith: app.staticTexts["banana bread recipe"]
        )
        wait(for: [bananaGone], timeout: 10)
    }

    func testFailedSyncShowsTheAttentionLine() throws {
        let app = setUpThroughSetupFlow()
        createNote(app, text: "Plain note")
        showList(app)
        waitForServerPush()
        let fileURL = tempDirectory.appendingPathComponent("fake-server.json")

        // Re-serve the pushed row with a blob the master key cannot open, at
        // a seq past the local cursor, so the next pull hits it.
        var state = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any]
        )
        var notes = try XCTUnwrap(state["notes"] as? [String: [String: Any]], "server holds no notes")
        let id = try XCTUnwrap(notes.keys.first, "no note id on the server")
        var row = try XCTUnwrap(notes[id], "the server state lost the note row")
        let nextSeq = (state["nextSeq"] as? Int ?? 0) + 1
        row["blob"] = "AAAA"
        row["seq"] = nextSeq
        row["version"] = (row["version"] as? Int ?? 0) + 1
        notes[id] = row
        state["notes"] = notes
        state["nextSeq"] = nextSeq
        try JSONSerialization.data(withJSONObject: state).write(to: fileURL, options: .atomic)

        app.terminate()
        let relaunched = launchApp()
        // The launch sync fails on the undecryptable row. The restored
        // selection may hold the editor over the list, so return to the list
        // to read the attention line.
        showList(relaunched)
        let attention = relaunched.staticTexts.containing(
            NSPredicate(format: "label CONTAINS %@", "couldn't be decrypted")
        ).firstMatch
        XCTAssertTrue(
            attention.waitForExistence(timeout: 10),
            "the failed sync never showed the attention line\n\(relaunched.debugDescription)"
        )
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

    /// The relaunch is the only observation window: the list would otherwise
    /// be rebuilt by a user action.
    func testPulledNoteAppearsInTheList() throws {
        let app = setUpThroughSetupFlow()
        createNote(app, text: "Resurrected")
        showList(app)
        waitForServerPush()
        let fileURL = tempDirectory.appendingPathComponent("fake-server.json")
        let captured = try JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any]
        let capturedNotes = try XCTUnwrap(
            captured?["notes"] as? [String: [String: Any]], "no server notes after the push"
        )

        try deleteNote(app, row: app.staticTexts["Resurrected"])
        app.terminate()

        // Rewind the server to the note's live blob, at a version and seq
        // past what the local cursor has seen: the relaunch's pull must
        // resurrect the note into the list.
        var state = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any],
            "server state unreadable at rewrite time"
        )
        var notes = try XCTUnwrap(state["notes"] as? [String: [String: Any]], "server holds no notes")
        let id = try XCTUnwrap(notes.keys.first, "no note id on the server")
        var liveRow = try XCTUnwrap(capturedNotes[id], "the captured state lost the note row")
        liveRow["deleted"] = false
        liveRow["version"] = (liveRow["version"] as? Int ?? 0) + 2
        let nextSeq = (state["nextSeq"] as? Int ?? 0) + 1
        liveRow["seq"] = nextSeq
        state["nextSeq"] = nextSeq
        notes[id] = liveRow
        state["notes"] = notes
        try JSONSerialization.data(withJSONObject: state).write(to: fileURL, options: .atomic)

        let relaunched = launchApp()
        XCTAssertTrue(
            relaunched.staticTexts["Resurrected"].waitForExistence(timeout: 30),
            "the pulled note never appeared in the list\n\(relaunched.debugDescription)"
        )
    }

    func testPreviewRendersMarkdown() throws {
        let app = setUpThroughSetupFlow()
        createNote(app, text: "# Heading one\n\n**bold** move")

        let previewButton = app.buttons["Preview"]
        XCTAssertTrue(previewButton.waitForExistence(timeout: 10), "Preview did not appear in the toolbar")
        previewButton.tap()
        let rendered = app.staticTexts.containing(
            NSPredicate(format: "label CONTAINS 'bold move'")
        ).firstMatch
        XCTAssertTrue(rendered.waitForExistence(timeout: 10), "the rendered text never appeared")
        let value = rendered.label
        XCTAssertFalse(value.contains("**"), "bold markers leaked into the preview: \(value)")
        XCTAssertFalse(value.contains("#"), "heading markers leaked into the preview: \(value)")

        app.buttons["Edit"].tap()
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10), "editor did not come back")
        waitEditorText(editor, expected: "# Heading one\n\n**bold** move")
    }

    /// Waits until the editor's text is exactly `expected`, so no step races
    /// the one before it. The wait failing is a test failure: an unasserted
    /// wait would let every toolbar action no-op unnoticed.
    private func waitEditorText(_ editor: XCUIElement, expected: String, timeout: TimeInterval = 5) {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", expected),
            object: editor
        )
        XCTAssertTrue(
            XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed,
            "editor text never became \(expected); got \(editor.value as? String ?? "")"
        )
    }

    #if os(iOS)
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
            waitEditorText(editor, expected: "****")
            // The caret sits between the pairs: "\n" and every later action
            // land inside the bold markers, not after them.
            editor.typeText("hi")
            waitEditorText(editor, expected: "**hi**")
            editor.typeText("\n")
            waitEditorText(editor, expected: "**hi\n**")
            app.buttons["Markdown Italic"].tap()
            waitEditorText(editor, expected: "**hi\n****")
            editor.typeText("yo")
            waitEditorText(editor, expected: "**hi\n*yo***")
            app.buttons["Markdown Heading"].tap()
            // GitHub's heading default: ###, not #.
            waitEditorText(editor, expected: "**hi\n### *yo***")
            app.buttons["Markdown Heading"].tap()
            waitEditorText(editor, expected: "**hi\n*yo***")
            app.buttons["Markdown Heading"].tap()
            waitEditorText(editor, expected: "**hi\n### *yo***")
            app.buttons["Markdown Link"].tap()
            waitEditorText(editor, expected: "**hi\n### *yo[text](url)***")
            editor.typeText("example.com")
            waitEditorText(editor, expected: "**hi\n### *yo[example.com](url)***")
            app.buttons["Markdown List"].tap()
            waitEditorText(editor, expected: "**hi\n- ### *yo[example.com](url)***")
        }
    #endif

    /// Creates a note, locks it through the password sheet, and returns with
    /// the list showing its locked row.
    private func createAndLockNote(_ app: XCUIApplication, text: String) -> XCUIElement {
        _ = createNote(app, text: text)
        // A note never locked has no session key, so the password sheet still
        // appears: a typo must not seal the note under a password nobody can
        // recover.
        let lockToolbarButton = app.buttons["LockToolbar"]
        XCTAssertTrue(
            lockToolbarButton.waitForExistence(timeout: 10), "Lock did not appear in the detail toolbar\n\(app.debugDescription)")
        lockToolbarButton.tap()
        let sheetPassword = app.secureTextFields["Password"]
        XCTAssertTrue(sheetPassword.waitForExistence(timeout: 10), "lock password sheet did not appear\n\(app.debugDescription)")
        click(sheetPassword)
        sheetPassword.typeText(Self.password)
        // Locking runs the KDF twice (verify, then seal); the sheet stays up
        // while it works. The sheet's button shares the toolbar item's "Lock"
        // label: the toolbar's identifier narrows the query to the sheet's
        // own button, which carries no identifier. The locked detail's own
        // Password field would keep sheetPassword's query alive, so the
        // dismiss is waited on through that button instead.
        let sheetLockButton = app.buttons.matching(
            NSPredicate(format: "label == %@ AND identifier == %@", "Lock", "")
        ).firstMatch
        XCTAssertTrue(sheetLockButton.waitForExistence(timeout: 5), "Lock sheet button did not appear")
        click(sheetLockButton)
        let sheetGone = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: sheetLockButton)
        wait(for: [sheetGone], timeout: 30)

        showList(app)
        let lockedRow = app.staticTexts["Locked Note"]
        XCTAssertTrue(lockedRow.waitForExistence(timeout: 10), "row did not show the locked state\n\(app.debugDescription)")
        return lockedRow
    }

    /// A locked note's plaintext lives nowhere on the device, so one missed
    /// undo would lose it for good: its swipe must route to the unlock flow,
    /// never delete.
    func testLockedNoteSwipeOpensUnlockInsteadOfDeleting() throws {
        let app = setUpThroughSetupFlow()
        let lockedRow = createAndLockNote(app, text: "Secret stash")

        lockedRow.swipeLeft()
        let swipeDelete = app.buttons["Delete"]
        XCTAssertTrue(swipeDelete.waitForExistence(timeout: 5), "swipe Delete action did not appear")
        swipeDelete.tap()
        XCTAssertTrue(
            app.secureTextFields["Password"].waitForExistence(timeout: 10),
            "the locked row's swipe did not open the unlock flow\n\(app.debugDescription)"
        )
        showList(app)
        XCTAssertTrue(
            lockedRow.waitForExistence(timeout: 10),
            "the locked note was deleted by its swipe\n\(app.debugDescription)"
        )
    }

    /// Unlocks the locked detail in front (its row was tapped): types the
    /// password, taps Unlock, and returns the editor that opens.
    private func unlockThroughDetail(_ app: XCUIApplication) -> XCUIElement {
        let detailPassword = app.secureTextFields["Password"]
        XCTAssertTrue(detailPassword.waitForExistence(timeout: 10), "locked detail did not appear\n\(app.debugDescription)")
        click(detailPassword)
        detailPassword.typeText(Self.password)
        click(app.buttons["Unlock"])
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 30), "editor did not open after unlock")
        return editor
    }

    /// A locked note survives the relaunch with an edit made while it was
    /// unlocked: the migration path must not rebuild the store, and the
    /// reseal must reach it.
    func testRelaunchKeepsAnUnlockedNoteEdit() throws {
        let app = setUpThroughSetupFlow()
        let lockedRow = createAndLockNote(app, text: "Secret stash")
        lockedRow.tap()
        let editor = unlockThroughDetail(app)
        click(editor)
        editor.typeText("\nedit after unlock")
        waitForServerPush()
        app.terminate()

        let relaunched = launchApp()
        // The restored selection pushes the locked detail over the list;
        // return to the list where the row can be tapped again.
        showList(relaunched)
        let row = relaunched.staticTexts["Locked Note"]
        XCTAssertTrue(
            row.waitForExistence(timeout: 30),
            "the locked note did not survive the relaunch\n\(relaunched.debugDescription)"
        )
        row.tap()
        let reopened = unlockThroughDetail(relaunched)
        let value = reopened.value as? String ?? ""
        XCTAssertTrue(
            value.contains("edit after unlock"),
            "the edit did not survive the relaunch; editor value: \(value)"
        )
    }

    func testLockAndUnlockNote() throws {
        let app = setUpThroughSetupFlow()
        let lockedRow = createAndLockNote(app, text: "Secret stash")

        lockedRow.tap()
        // A typo says so: the locked detail reports the wrong password and
        // keeps the note shut.
        let wrongAttempt = app.secureTextFields["Password"]
        XCTAssertTrue(wrongAttempt.waitForExistence(timeout: 10), "locked detail did not appear\n\(app.debugDescription)")
        click(wrongAttempt)
        wrongAttempt.typeText("wrong password")
        click(app.buttons["Unlock"])
        let typo = app.staticTexts["That password is incorrect."]
        XCTAssertTrue(
            typo.waitForExistence(timeout: 10),
            "the wrong password was never reported\n\(app.debugDescription)"
        )
        wrongAttempt.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 20))
        let editor = unlockThroughDetail(app)
        let value = editor.value as? String ?? ""
        XCTAssertTrue(
            value.contains("Secret stash"),
            "unlocked text not visible; editor value: \(value)"
        )

        // The edit reseals into the store under the session key, so it must
        // survive the next unlock.
        click(editor)
        editor.typeText("\nedit after unlock")

        // The session holds the key: no sheet appears and no KDF runs.
        let lockToolbarButton = app.buttons["LockToolbar"]
        let sheetLockButton = app.buttons.matching(
            NSPredicate(format: "label == %@ AND identifier == %@", "Lock", "")
        ).firstMatch
        lockToolbarButton.tap()
        let noSheet = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: sheetLockButton)
        wait(for: [noSheet], timeout: 3)
        showList(app)
        XCTAssertTrue(
            lockedRow.waitForExistence(timeout: 10), "row did not show the locked state after relock\n\(app.debugDescription)")

        lockedRow.tap()
        let reopenedEditor = unlockThroughDetail(app)
        let resealedValue = reopenedEditor.value as? String ?? ""
        XCTAssertTrue(
            resealedValue.contains("edit after unlock"),
            "the edit did not survive the relock; editor value: \(resealedValue)"
        )
    }
}
