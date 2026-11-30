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
        terminateRunningApp()
        // Keep the directory on failure: the fake server's file is the first
        // place to look when a relaunch test loses its data.
        if testRun?.failureCount == 0 {
            try? FileManager.default.removeItem(at: tempDirectory)
        } else {
            print("UITEST TEMP DIR KEPT: \(tempDirectory.path)")
        }
    }

    /// A leftover instance would be adopted by the next
    /// XCUIApplication(bundleIdentifier:) with the wrong temp directory and
    /// server, so nothing may be alive.
    private func terminateRunningApp() {
        #if os(macOS)
            for running in NSWorkspace.shared.runningApplications
            where running.bundleIdentifier == Self.bundleID {
                running.terminate()
            }
        #endif
    }

    /// macOS exec's the binary directly: the XCUITest launch never attaches
    /// a window scene on this machine, and NSWorkspace openApplication drops
    /// configuration.arguments (measured 2026-11-25).
    ///
    /// The app pulls itself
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
        private func spawnProcess() {
            terminateRunningApp()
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
    /// always visible.
    ///
    /// Returns to the list where a list assertion can run.
    private func showList(_ app: XCUIApplication) {
        let back = app.buttons["BackButton"]
        if back.exists {
            back.tap()
        }
        XCTAssertTrue(isListShown(app, timeout: 10), "list did not reappear")
    }

    private func waitForEditor(_ app: XCUIApplication) -> XCUIElement {
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10), "editor did not appear")
        return editor
    }

    private func createNote(_ app: XCUIApplication, text: String) {
        tapNewNote(app)
        let editor = waitForEditor(app)
        click(editor)
        editor.typeText(text)
    }

    private var serverStateFileURL: URL {
        tempDirectory.appendingPathComponent("fake-server.json")
    }

    private func readServerState() throws -> [String: Any]? {
        let data = try Data(contentsOf: serverStateFileURL)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func writeServerState(_ state: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: state).write(to: serverStateFileURL, options: .atomic)
    }

    /// Polls the fake server's state file until `check` holds: the debounced
    /// push has landed, so the store's rows have server versions.
    private func waitForServerState(_ check: @escaping ([String: Any]) -> Bool) {
        let timeout: TimeInterval = 10
        let fileURL = serverStateFileURL
        let predicate = NSPredicate { _, _ in
            guard
                let data = try? Data(contentsOf: fileURL),
                let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                state["notes"] is [String: Any]
            else { return false }
            return check(state)
        }
        let matched = XCTNSPredicateExpectation(predicate: predicate, object: nil)
        XCTAssertEqual(
            XCTWaiter.wait(for: [matched], timeout: timeout), .completed,
            "the fake server state never matched within \(timeout)s"
        )
    }

    private func waitForServerPush() {
        waitForServerState { ($0["notes"] as? [String: Any])?.isEmpty == false }
    }

    private func swipeToDelete(_ app: XCUIApplication, row: XCUIElement) {
        row.swipeLeft()
        let swipeDelete = app.buttons["Delete"]
        XCTAssertTrue(swipeDelete.waitForExistence(timeout: 5), "swipe Delete action did not appear")
        swipeDelete.tap()
    }

    /// Deletes the note and waits for the tombstone push: it returns only
    /// after the debounced push has reached the fake server (up to 10 s), so
    /// a later readServerState() sees the deletion.
    private func deleteNoteAndWaitForTheTombstonePush(_ app: XCUIApplication, row: XCUIElement) {
        swipeToDelete(app, row: row)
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

        createNote(app, text: "Bananas")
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
        swipeToDelete(app, row: editedRow)
        XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 5), "delete did not offer Undo")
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
        createNote(app, text: "Ephemeral")
        showList(app)
        waitForServerPush()
        deleteNoteAndWaitForTheTombstonePush(app, row: app.staticTexts["Ephemeral"])
        let undoGone = expectation(
            for: NSPredicate(format: "exists == 0"), evaluatedWith: app.buttons["Undo"]
        )
        wait(for: [undoGone], timeout: 8)
    }

    func testUndoRestoresTheDeletedNote() throws {
        let app = setUpThroughSetupFlow()
        createNote(app, text: "Undone")
        showList(app)
        waitForServerPush()
        deleteNoteAndWaitForTheTombstonePush(app, row: app.staticTexts["Undone"])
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
        _ = waitForEditor(app)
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

        // Re-serve the pushed row with a blob the master key cannot open, at
        // a seq past the local cursor, so the next pull hits it.
        var state = try XCTUnwrap(readServerState())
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
        try writeServerState(state)

        app.terminate()
        let relaunched = launchApp()
        // The launch sync fails on the undecryptable row.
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
        let captured = try readServerState()
        let capturedNotes = try XCTUnwrap(
            captured?["notes"] as? [String: [String: Any]], "no server notes after the push"
        )

        deleteNoteAndWaitForTheTombstonePush(app, row: app.staticTexts["Resurrected"])
        app.terminate()

        // Rewind the server to the note's live blob, at a version and seq
        // past what the local cursor has seen: the relaunch's pull must
        // resurrect the note into the list.
        var state = try XCTUnwrap(readServerState(), "server state unreadable at rewrite time")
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
        try writeServerState(state)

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

        // Preview persists across a note switch: the mode belongs to the
        // session's reading, not to the note it was switched on for.
        // Creating a note is writing, so New Note still opens the editor.
        createNote(app, text: "# Second note\n\nplain second body")
        previewButton.tap()
        showList(app)
        let secondRow = app.staticTexts["# Second note"]
        XCTAssertTrue(secondRow.waitForExistence(timeout: 10), "second row did not appear\n\(app.debugDescription)")
        secondRow.tap()
        let renderedSecond = app.staticTexts.containing(
            NSPredicate(format: "label CONTAINS 'plain second body'")
        ).firstMatch
        XCTAssertTrue(renderedSecond.waitForExistence(timeout: 10), "preview did not carry across the note switch")
        XCTAssertFalse(app.textViews.firstMatch.exists, "the editor replaced the preview after a note switch")

        tapNewNote(app)
        XCTAssertTrue(
            app.textViews.firstMatch.waitForExistence(timeout: 10),
            "a new note did not open the editor out of the session's preview"
        )
    }

    /// Waits until the editor's text is exactly `expected`, so no step races
    /// the one before it.
    ///
    /// The wait failing is a test failure: an unasserted
    /// wait would let every toolbar action no-op unnoticed.
    private func waitEditorText(_ editor: XCUIElement, expected: String) {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", expected),
            object: editor
        )
        XCTAssertTrue(
            XCTWaiter.wait(for: [expectation], timeout: 5) == .completed,
            "editor text never became \(expected); got \(editor.value as? String ?? "")"
        )
    }

    #if os(iOS)
        func testMarkdownToolbar() throws {
            let app = setUpThroughSetupFlow()
            tapNewNote(app)
            let editor = waitForEditor(app)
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

    /// The lock sheet's own Lock button: it shares the toolbar item's "Lock"
    /// label, and only the toolbar item carries an identifier.
    private func lockSheetButton(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(
            NSPredicate(format: "label == %@ AND identifier == %@", "Lock", "")
        ).firstMatch
    }

    /// Creates a note, locks it through the password sheet, and returns with
    /// the list showing its locked row.
    ///
    /// Call it on a fresh process: setup or unlock cached the typed password
    /// for the session, and the lock sheet skips its field while the cache
    /// holds; a fresh process clears the cache, so the lock still exercises
    /// the password path — a typo must not seal the note under a password
    /// nobody can recover.
    private func createAndLockNote(_ app: XCUIApplication, text: String) -> XCUIElement {
        createNote(app, text: text)
        let lockToolbarButton = app.buttons["LockToolbar"]
        XCTAssertTrue(
            lockToolbarButton.waitForExistence(timeout: 10), "Lock did not appear in the detail toolbar\n\(app.debugDescription)")
        lockToolbarButton.tap()
        let sheetPassword = app.secureTextFields["Password"]
        XCTAssertTrue(
            sheetPassword.waitForExistence(timeout: 10),
            "lock password sheet did not appear\n\(app.debugDescription)")
        click(sheetPassword)
        sheetPassword.typeText(Self.password)
        // Locking runs the KDF twice (verify, then seal); the sheet stays up
        // while it works. The sheet's button shares the toolbar item's "Lock"
        // label: the toolbar's identifier narrows the query to the sheet's
        // own button, which carries no identifier. The locked detail's own
        // Password field would keep sheetPassword's query alive, so the
        // dismiss is waited on through that button instead.
        let sheetLockButton = lockSheetButton(app)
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
        // A fresh process for the lock: the setup session cached the password.
        app.terminate()
        let fresh = launchApp()
        _ = createAndLockNote(fresh, text: "Secret stash")

        // The seal cached the password for the session; only a fresh process
        // (no cache) meets the prompt the swipe must open.
        let relaunched = launchApp()
        let row = relaunched.staticTexts["Locked Note"]
        XCTAssertTrue(
            row.waitForExistence(timeout: 30),
            "the locked note did not survive the relaunch\n\(relaunched.debugDescription)"
        )

        swipeToDelete(relaunched, row: row)
        XCTAssertTrue(
            relaunched.secureTextFields["Password"].waitForExistence(timeout: 10),
            "the locked row's swipe did not open the unlock flow\n\(relaunched.debugDescription)"
        )
        showList(relaunched)
        XCTAssertTrue(
            row.waitForExistence(timeout: 10),
            "the locked note was deleted by its swipe\n\(relaunched.debugDescription)"
        )
    }

    /// The locked swipe's notice appears on the line, and a later delete
    /// takes the line back.
    ///
    /// The other precedence — the undo offer holding
    /// the line against a pending notice — is stated at the safeAreaInset
    /// in ContentView, not pinned here: on iPhone the detail covers the
    /// list while both are pending, and by the time showList brings the
    /// line back the offer's five seconds have usually run out (measured).
    func testLockedSwipeNoticeYieldsToTheUndoOffer() throws {
        let app = setUpThroughSetupFlow()
        // A fresh process for the lock: the setup session cached the password.
        app.terminate()
        let fresh = launchApp()
        _ = createAndLockNote(fresh, text: "Secret stash")
        let relaunched = launchApp()
        let row = relaunched.staticTexts["Locked Note"]
        XCTAssertTrue(
            row.waitForExistence(timeout: 30),
            "the locked note did not survive the relaunch\n\(relaunched.debugDescription)"
        )

        swipeToDelete(relaunched, row: row)
        XCTAssertTrue(
            relaunched.secureTextFields["Password"].waitForExistence(timeout: 10),
            "the locked row's swipe did not open the unlock flow\n\(relaunched.debugDescription)"
        )
        showList(relaunched)
        XCTAssertTrue(
            relaunched.staticTexts["This note is locked. Unlock it to delete it."].waitForExistence(timeout: 3),
            "the locked swipe posted no notice\n\(relaunched.debugDescription)"
        )

        createNote(relaunched, text: "Scratch")
        showList(relaunched)
        let scratchRow = relaunched.staticTexts["Scratch"]
        XCTAssertTrue(scratchRow.waitForExistence(timeout: 10), "scratch row did not appear\n\(relaunched.debugDescription)")
        swipeToDelete(relaunched, row: scratchRow)
        XCTAssertTrue(
            relaunched.staticTexts["Note deleted."].waitForExistence(timeout: 5),
            "the delete did not take the line back\n\(relaunched.debugDescription)"
        )
    }

    /// A locked row's title is the generic "Locked Note", so the relative
    /// date under it is what tells one locked row from another: the row
    /// must carry that second line.
    func testLockedRowCarriesARelativeDate() throws {
        let app = setUpThroughSetupFlow()
        // A fresh process for the lock: the setup session cached the password.
        app.terminate()
        let fresh = launchApp()
        _ = createAndLockNote(fresh, text: "Secret stash")
        let relaunched = launchApp()
        let lockedTexts = relaunched.staticTexts.matching(
            NSPredicate(format: "label == %@", "Locked Note"))
        XCTAssertEqual(
            lockedTexts.count, 1, "one locked row expected\n\(relaunched.debugDescription)")
        let dateTexts = relaunched.staticTexts.matching(
            NSPredicate(format: "label MATCHES %@", ".*(now|second|minute).*"))
        XCTAssertEqual(
            dateTexts.count, 1,
            "the locked row lost its relative-date line\n\(relaunched.debugDescription)"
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
        // A fresh process for the lock: the setup session cached the password.
        app.terminate()
        let fresh = launchApp()
        _ = createAndLockNote(fresh, text: "Secret stash")
        // The seal cached the password for that session: the detail would
        // open on its own. A fresh process meets the prompt this test
        // unlocks through.
        let relaunched = launchApp()
        let row = relaunched.staticTexts["Locked Note"]
        XCTAssertTrue(
            row.waitForExistence(timeout: 30),
            "the locked note did not survive the relaunch\n\(relaunched.debugDescription)"
        )
        row.tap()
        let editor = unlockThroughDetail(relaunched)
        click(editor)
        editor.typeText("\nedit after unlock")
        waitForServerPush()
        relaunched.terminate()

        let second = launchApp()
        let reopenedRow = second.staticTexts["Locked Note"]
        XCTAssertTrue(
            reopenedRow.waitForExistence(timeout: 30),
            "the locked note did not survive the relaunch\n\(second.debugDescription)"
        )
        reopenedRow.tap()
        let reopened = unlockThroughDetail(second)
        let value = reopened.value as? String ?? ""
        XCTAssertTrue(
            value.contains("edit after unlock"),
            "the edit did not survive the relaunch; editor value: \(value)"
        )
    }

    func testLockAndUnlockNote() throws {
        let app = setUpThroughSetupFlow()
        // A fresh process for the lock: the setup session cached the password.
        app.terminate()
        let fresh = launchApp()
        let lockedRow = createAndLockNote(fresh, text: "Secret stash")

        // The seal verified the password into the session cache: the locked
        // detail opens on its own, with no password field.
        lockedRow.tap()
        let editor = waitForEditor(fresh)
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
        let lockToolbarButton = fresh.buttons["LockToolbar"]
        let sheetLockButton = lockSheetButton(fresh)
        lockToolbarButton.tap()
        let noSheet = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: sheetLockButton)
        wait(for: [noSheet], timeout: 3)
        showList(fresh)
        XCTAssertTrue(
            lockedRow.waitForExistence(timeout: 10), "row did not show the locked state after relock\n\(fresh.debugDescription)")

        // A fresh process has no cached password: the locked detail prompts,
        // and a typo is reported there while the note stays shut.
        let relaunched = launchApp()
        let row = relaunched.staticTexts["Locked Note"]
        XCTAssertTrue(
            row.waitForExistence(timeout: 30),
            "the locked note did not survive the relaunch\n\(relaunched.debugDescription)"
        )
        row.tap()
        let wrongAttempt = relaunched.secureTextFields["Password"]
        XCTAssertTrue(wrongAttempt.waitForExistence(timeout: 10), "locked detail did not appear\n\(relaunched.debugDescription)")
        click(wrongAttempt)
        wrongAttempt.typeText("wrong password")
        click(relaunched.buttons["Unlock"])
        let typo = relaunched.staticTexts["That password is incorrect."]
        XCTAssertTrue(
            typo.waitForExistence(timeout: 10),
            "the wrong password was never reported\n\(relaunched.debugDescription)"
        )
        wrongAttempt.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 20))
        let reopenedEditor = unlockThroughDetail(relaunched)
        let resealedValue = reopenedEditor.value as? String ?? ""
        XCTAssertTrue(
            resealedValue.contains("edit after unlock"),
            "the edit did not survive the relock; editor value: \(resealedValue)"
        )
    }
}
