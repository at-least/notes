import XCTest

final class NotesUITests: XCTestCase {
    private static let password = "bridge lantern cactus"
    private static let bundleID = "com.newlix.notesapp"

    private var tempDirectory: URL?

    override func setUpWithError() throws {
        continueAfterFailure = false
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notes-uitest-\(UUID().uuidString)", isDirectory: true)
        tempDirectory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        super.tearDown()
        terminateRunningApp()
        let directory = try XCTUnwrap(tempDirectory, "the test never created its temp directory")
        // Keep the directory on failure: the fake server's file is the first
        // place to look when a relaunch test loses its data.
        if testRun?.failureCount == 0 {
            try? FileManager.default.removeItem(at: directory)
        } else {
            print("UITEST TEMP DIR KEPT: \(directory.path)")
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
    /// to the front on launch (NotesApp's -uitest hook). The waits stay
    /// here; the caller asserts the app appeared.
    private func launchApp() throws -> XCUIApplication {
        try launchApp(storeDirectory: XCTUnwrap(tempDirectory, "the test has no temp directory"))
    }

    /// Launches with `-uitest-temp-store <storeDirectory>`: the default is
    /// the test's temp directory; a store that will not open (its folder
    /// under a regular file) is reached through another path.
    private func launchApp(storeDirectory: URL) throws -> XCUIApplication {
        #if os(macOS)
            try spawnProcess(storeDirectory: storeDirectory)
            let app = XCUIApplication(bundleIdentifier: Self.bundleID)
            // A wait that found nothing skips the activation below, as the
            // caller's failing assert ends the test instead.
            guard app.waitForExistence(timeout: 30) else { return app }
            // The test runner holds the frontmost slot between tests; the app's
            // own retrying activation races it. activate() is the authoritative
            // handover the synthesized events require.
            app.activate()
            sleep(2)  // the app's own activation and first paint
            return app
        #else
            let app = XCUIApplication()
            app.launchArguments = ["-uitest-temp-store", storeDirectory.path]
            app.launch()
            return app
        #endif
    }

    #if os(macOS)
        private func spawnProcess(storeDirectory: URL) throws {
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
            let appProcess = Process()
            appProcess.executableURL = binary
            appProcess.arguments = ["-uitest-temp-store", storeDirectory.path]
            do {
                try appProcess.run()
            } catch {
                throw NSError(
                    domain: "NotesUITests", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "could not launch \(binary.path): \(error)"]
                )
            }
        }
    #endif

    /// Launches and drives setup: type the password, tap Set Password.
    ///
    /// The wait for the setup screen stays here; the caller asserts the
    /// screen appeared and the list followed.
    private func setUpThroughSetupFlow() throws -> (app: XCUIApplication, setupScreenShown: Bool) {
        let app = try launchApp()
        XCTAssertTrue(app.exists, "spawned app did not appear")
        let passwordField = app.secureTextFields.element(boundBy: 0)
        let setupScreenShown = passwordField.waitForExistence(timeout: 30)
        if setupScreenShown {
            click(passwordField)
            passwordField.typeText(Self.password)
            click(app.buttons["Set Password"])
        }
        return (app, setupScreenShown)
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

    /// Taps New Note — directly, or behind the toolbar overflow popup.
    ///
    /// Returns false when New Note is offered by neither the toolbar nor its
    /// overflow.
    private func tapNewNote(_ app: XCUIApplication) -> Bool {
        let newNote = app.buttons["New Note"]
        if newNote.waitForExistence(timeout: 5) {
            click(newNote)
            return true
        }
        let more = app.popUpButtons["more toolbar items"]
        let overflowShown = more.waitForExistence(timeout: 5)
        if overflowShown {
            click(more)
            let item = app.menuItems["New Note"]
            let itemShown = item.waitForExistence(timeout: 5)
            if itemShown {
                click(item)
            }
            return itemShown
        }
        return false
    }

    /// On iPhone the editor pushes over the list; on macOS both panes are
    /// always visible.
    ///
    /// Returns to the list where a list assertion can run, and reports
    /// whether it reappeared; the caller asserts.
    private func showList(_ app: XCUIApplication) -> Bool {
        // The push's back button is the navigation bar's "Notes"; a caller
        // already on the list, and every macOS caller, finds none at once.
        let back = app.navigationBars.buttons["Notes"]
        if back.exists {
            back.tap()
        }
        return isListShown(app, timeout: 10)
    }

    /// Waits for the editor to appear and returns it; the caller asserts it
    /// did.
    private func waitForEditor(_ app: XCUIApplication) -> XCUIElement {
        let editor = app.textViews.firstMatch
        _ = editor.waitForExistence(timeout: 10)
        return editor
    }

    private func createNote(_ app: XCUIApplication, text: String) {
        XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
        let editor = waitForEditor(app)
        XCTAssertTrue(editor.exists, "editor did not appear")
        click(editor)
        editor.typeText(text)
    }

    private var serverStateFileURL: URL {
        get throws {
            try XCTUnwrap(tempDirectory, "the test has no temp directory").appendingPathComponent("fake-server.json")
        }
    }

    private func readServerState() throws -> [String: Any]? {
        let data = try Data(contentsOf: serverStateFileURL)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func writeServerState(_ state: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: state).write(to: serverStateFileURL, options: .atomic)
    }

    /// The fake server's keyring, rewritten by the test: garbage (an
    /// unreadable record) or another key's.
    private enum ServerKeyring {
        static let unreadable = "AAAA"

        /// A keyring of another device's key.
        ///
        /// Readable (format 1; the reader takes the work factor from the
        /// blob, so 100 iterations), a key id that is not this device's, and
        /// a wrap no password opens. The stale-key route is reached through
        /// it alone: an unreadable keyring stops the sync and keeps the
        /// Keychain item.
        static var anotherKey: String {
            let json =
                "{\"format\":1,\"keyID\":\"0123456789abcdef\",\"kdf\":\"pbkdf2-sha256\",\"iterations\":100,"
                + "\"wraps\":{\"password\":{\"salt\":\"AAAAAAAAAAAAAAAAAAAAAA==\","
                + "\"sealed\":\"\(Data(repeating: 0, count: 60).base64EncodedString())\"}}}"
            return Data(json.utf8).base64EncodedString()
        }
    }

    /// A locked note the format writer sealed under another password (the
    /// acceptance suite's golden): the row a test makes the server gain,
    /// as a device with another password would publish one.
    private static let arrivingLockedNoteID = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
    private static let arrivingLockedNoteBlob =
        "AqMW6iHldj5pgGqMexvGGiMACSfA7K8iMv6T81BheYXjTVg8sn/McsZIY5E84jsmEp4RriaXZuptR5hKt4iWFSxjomOXcjrqhnZZ02PfIvt1t78P37Nrm2ZnQNSvyqvYiamZ+XncXjGQo9WhwhlovlyvH9PuT6TBiwqlU7LBs6A=="

    private var keyringPutHeldMarkerURL: URL {
        get throws {
            try XCTUnwrap(tempDirectory, "the test has no temp directory")
                .appendingPathComponent("fake-server-keyring-put-held")
        }
    }

    /// Waits for the fake server to hold the keyring PUT (the marker file
    /// it writes there) and returns whether it did.
    private func waitForKeyringPutHeld(timeout: TimeInterval) -> Bool {
        guard let marker = try? keyringPutHeldMarkerURL else { return false }
        let held = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: marker.path) }, object: nil)
        return XCTWaiter.wait(for: [held], timeout: timeout) == .completed
    }

    /// Rewrites the server state while the PUT is held: applies `change`
    /// and releases the hold.
    private func releaseKeyringPut(_ change: (inout [String: Any]) -> Void) throws {
        var state = try XCTUnwrap(readServerState(), "server state unreadable at the release")
        change(&state)
        state["holdKeyringPut"] = false
        try writeServerState(state)
    }

    /// Opens Change Password from the list's toolbar — its one entry
    /// point, so a caller inside a note goes back to the list first — types
    /// the current and the new password, and submits: the form asks for
    /// both whatever the session holds.
    private func submitChangePassword(_ app: XCUIApplication, current: String, new: String) throws {
        let settings = app.buttons["Change Password"]
        XCTAssertTrue(
            settings.waitForExistence(timeout: 10),
            "Change Password did not appear in the list's toolbar\n\(app.debugDescription)")
        settings.tap()
        let currentField = app.secureTextFields["Current password"]
        XCTAssertTrue(
            currentField.waitForExistence(timeout: 10),
            "the change form did not ask for the current password\n\(app.debugDescription)")
        click(currentField)
        currentField.typeText(current)
        let newField = app.secureTextFields["New password"]
        XCTAssertTrue(newField.waitForExistence(timeout: 5), "the change form has no new-password field")
        click(newField)
        newField.typeText(new)
        click(app.buttons["ChangePasswordSubmit"])
    }

    /// Polls the fake server's state file until `met` holds.
    ///
    /// `met` holding is the debounced push landing; the notes last read are
    /// returned whether or not they met it, so the test can assert got vs
    /// want.
    private func pollServerNotes(until met: @escaping ([String: [String: Any]]) -> Bool)
        -> [String: [String: Any]]?
    {
        let timeout: TimeInterval = 10
        guard let fileURL = try? serverStateFileURL else { return nil }
        var notes: [String: [String: Any]]?
        let fileMet = NSPredicate { _, _ in
            guard
                let data = try? Data(contentsOf: fileURL),
                let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let read = state["notes"] as? [String: [String: Any]]
            else { return false }
            notes = read
            return met(read)
        }
        let matched = XCTNSPredicateExpectation(predicate: fileMet, object: nil)
        _ = XCTWaiter.wait(for: [matched], timeout: timeout)
        return notes
    }

    /// Waits for the debounced push to reach the fake server and returns
    /// the notes it holds; the test asserts they are there.
    private func waitForServerPush() -> [String: [String: Any]]? {
        pollServerNotes(until: { !$0.isEmpty })
    }

    /// Swipes the row and taps Delete; returns whether the swipe surfaced
    /// the Delete action, and the caller asserts it did.
    private func swipeToDelete(_ app: XCUIApplication, row: XCUIElement) -> Bool {
        row.swipeLeft()
        let swipeDelete = app.buttons["Delete"]
        let shown = swipeDelete.waitForExistence(timeout: 5)
        if shown {
            swipeDelete.tap()
        }
        return shown
    }

    /// Deletes the note and waits for the debounced push to reach the fake
    /// server.
    ///
    /// It returns only after the push has landed, so the notes it returns
    /// are the tombstone's. The test asserts the Undo offer appeared and the
    /// server's notes all carry deleted.
    private func deleteNoteAndWaitForTheTombstonePush(_ app: XCUIApplication, row: XCUIElement)
        -> (undoOffered: Bool, serverNotes: [String: [String: Any]]?)
    {
        XCTAssertTrue(swipeToDelete(app, row: row), "swipe Delete action did not appear")
        // The delete lands at once; the undo offer is the visible trace that
        // the tap did.
        let undo = app.buttons["Undo"]
        let undoOffered = undo.waitForExistence(timeout: 5)
        let serverNotes = pollServerNotes(until: { notes in
            !notes.isEmpty && notes.values.allSatisfy { ($0["deleted"] as? Bool) == true }
        })
        return (undoOffered, serverNotes)
    }

    /// Opens the note's row and waits for its editor; the caller asserts the
    /// row was in the list and the editor opened.
    private func openNote(_ app: XCUIApplication, titled title: String) -> (editor: XCUIElement, rowShown: Bool) {
        let row = app.staticTexts[title]
        let rowShown = row.waitForExistence(timeout: 10)
        if rowShown {
            row.tap()
            let editor = app.textViews.firstMatch
            _ = editor.waitForExistence(timeout: 10)
            click(editor)
            return (editor, rowShown)
        }
        return (app.textViews.firstMatch, rowShown)
    }

    func testNewNoteFocusesTheEditor() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
        XCTAssertTrue(
            app.keyboards.firstMatch.waitForExistence(timeout: 10),
            "the keyboard did not appear after New Note\n\(app.debugDescription)")
    }

    func testCreateEditDeleteNote() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")

        createNote(app, text: "Bananas")
        XCTAssertTrue(showList(app), "list did not reappear")
        XCTAssertTrue(app.staticTexts["Bananas"].exists, "new note did not appear in the list")

        let (editor, rowShown) = openNote(app, titled: "Bananas")
        XCTAssertTrue(rowShown, "row Bananas not in list\n\(app.debugDescription)")
        XCTAssertTrue(editor.exists, "editor did not open")
        editor.typeText("\nwhole milk")
        XCTAssertTrue(showList(app), "list did not reappear")
        // Where the caret sat decides which line holds the typed text:
        // match the row loosely.
        let editedRow = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "whole milk")).firstMatch
        XCTAssertTrue(editedRow.waitForExistence(timeout: 10), "edited text did not appear in the list")

        // The delete below must hit a pushed note: an unpushed one is hard
        // deleted, and no tombstone exists to keep it out of a broken list.
        let pushedNotes = try XCTUnwrap(waitForServerPush(), "the pushed note never reached the fake server")
        XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
        XCTAssertTrue(swipeToDelete(app, row: editedRow), "swipe Delete action did not appear")
        XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 5), "delete did not offer Undo")
        // The row must vanish at once, before the debounced sync (2s) can
        // clean a tombstone out of the store: a longer wait would also pass
        // on a notes() that lists deleted rows, once the sync removes the
        // tombstone for real.
        let rowGone = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: editedRow)
        wait(for: [rowGone], timeout: 1.5)
    }

    /// The edit's sync trigger waits for the last keystroke: a second after
    /// the typing ended the server holds nothing, and the note is there
    /// within the ten seconds every push wait in this file allows.
    func testAnEditIsPushedAboutTwoSecondsAfterTheLastKeystroke() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
        let editor = waitForEditor(app)
        XCTAssertTrue(editor.exists, "editor did not appear")
        click(editor)
        editor.typeText("Debounced")

        // The file is read from here, with no automation round trip: the
        // first sample is a few milliseconds after the last keystroke went
        // out, and the push that waited nothing lands inside the first few.
        let quiet: TimeInterval = 1
        let typingEnded = Date()
        var pushedAfter: TimeInterval?
        while Date().timeIntervalSince(typingEnded) < quiet {
            let notes = try readServerState()?["notes"] as? [String: Any]
            if let notes, !notes.isEmpty {
                pushedAfter = Date().timeIntervalSince(typingEnded)
                break
            }
            usleep(50_000)
        }
        XCTAssertNil(
            pushedAfter,
            "the note reached the server \(pushedAfter.map { String(format: "%.2f", $0) } ?? "") s after the last keystroke: "
                + "the push did not wait for the typing to end")
        let pushedNotes = try XCTUnwrap(waitForServerPush(), "the pushed note never reached the fake server")
        XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
    }

    /// The Undo offer is the delete's only trace, and it must not sit
    /// forever: five seconds after the delete the note is gone for good.
    func testUndoOfferExpiresAfterFiveSeconds() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        createNote(app, text: "Ephemeral")
        XCTAssertTrue(showList(app), "list did not reappear")
        let pushedNotes = try XCTUnwrap(waitForServerPush(), "the pushed note never reached the fake server")
        XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
        let deleted = deleteNoteAndWaitForTheTombstonePush(app, row: app.staticTexts["Ephemeral"])
        XCTAssertTrue(deleted.undoOffered, "delete did not offer Undo")
        let serverNotes = try XCTUnwrap(deleted.serverNotes, "the tombstone never reached the fake server")
        XCTAssertTrue(
            serverNotes.values.allSatisfy { ($0["deleted"] as? Bool) == true },
            "the fake server notes are not all deleted")
        let undoGone = expectation(
            for: NSPredicate(format: "exists == 0"), evaluatedWith: app.buttons["Undo"]
        )
        wait(for: [undoGone], timeout: 8)
    }

    func testUndoRestoresTheDeletedNote() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        createNote(app, text: "Undone")
        XCTAssertTrue(showList(app), "list did not reappear")
        let pushedNotes = try XCTUnwrap(waitForServerPush(), "the pushed note never reached the fake server")
        XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
        let deleted = deleteNoteAndWaitForTheTombstonePush(app, row: app.staticTexts["Undone"])
        XCTAssertTrue(deleted.undoOffered, "delete did not offer Undo")
        let serverNotes = try XCTUnwrap(deleted.serverNotes, "the tombstone never reached the fake server")
        XCTAssertTrue(
            serverNotes.values.allSatisfy { ($0["deleted"] as? Bool) == true },
            "the fake server notes are not all deleted")
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "delete did not offer Undo")
        undo.tap()
        XCTAssertTrue(
            app.staticTexts["Undone"].waitForExistence(timeout: 10),
            "the deleted note did not come back after Undo\n\(app.debugDescription)"
        )
    }

    /// An empty note is discarded as it is left: back on the list after a
    /// New Note that was never typed into, no row is left behind.
    func testAnAbandonedNewNoteLeavesNoRow() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
        XCTAssertTrue(waitForEditor(app).exists, "editor did not appear")
        #if os(iOS)
            // Change Password has one entry point, the list's toolbar.
            XCTAssertFalse(app.buttons["Change Password"].exists, "the note's toolbar offers Change Password")
        #endif
        XCTAssertTrue(showList(app), "list did not reappear")
        XCTAssertTrue(
            app.staticTexts["No Notes"].waitForExistence(timeout: 10),
            "the abandoned new note left a row\(app.debugDescription)")
    }

    /// The press after an abandoned one opens a fresh note on the editor,
    /// keyboard up; the abandoned one is neither reopened nor left in the
    /// list.
    func testANewNotePressAfterAnAbandonedOneFocusesTheEditor() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
        XCTAssertTrue(waitForEditor(app).exists, "editor did not appear")
        XCTAssertTrue(showList(app), "list did not reappear")
        XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
        XCTAssertTrue(
            app.keyboards.firstMatch.waitForExistence(timeout: 10),
            "the keyboard did not appear after the second New Note\(app.debugDescription)")
        XCTAssertTrue(showList(app), "list did not reappear")
        let emptyRows = app.staticTexts.matching(NSPredicate(format: "label == %@", "New Note"))
        let rowsGone = expectation(for: NSPredicate(format: "count == 0"), evaluatedWith: emptyRows)
        XCTAssertEqual(
            XCTWaiter.wait(for: [rowsGone], timeout: 10), .completed,
            "an abandoned empty note left a row\(app.debugDescription)")
    }

    func testSearchFiltersNotes() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        createNote(app, text: "apple pie recipe")
        XCTAssertTrue(showList(app), "list did not reappear")
        createNote(app, text: "banana bread recipe")
        XCTAssertTrue(showList(app), "list did not reappear")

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

    /// The line is shown, and in the error voice: a sync that stopped is
    /// red, where a row's own title is not.
    func testAFailedSyncShowsTheAttentionLineInRed() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        createNote(app, text: "Plain note")
        XCTAssertTrue(showList(app), "list did not reappear")
        let pushedNotes = try XCTUnwrap(waitForServerPush(), "the pushed note never reached the fake server")
        XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
        let (relaunched, attention) = try relaunchOntoAFailedSync(app)
        XCTAssertTrue(attention.exists, "the failed sync never showed the attention line\n\(relaunched.debugDescription)")
        #if os(iOS)
            let row = relaunched.staticTexts["Plain note"]
            XCTAssertTrue(row.waitForExistence(timeout: 10), "the note is not in the list\n\(relaunched.debugDescription)")
            XCTAssertFalse(
                speaksInRed(row), "the row's title reads red: the color check cannot tell the voices apart")
            XCTAssertTrue(
                speaksInRed(attention),
                "the failed sync's line is not red: only the error voice says the user must act")
        #endif
    }

    /// Whether the element's picture holds a red pixel.
    ///
    /// The voice is a color,
    /// and the screen is the only place it shows: the error voice's red
    /// (system red, 255/59/48) keeps its channel distances wherever
    /// antialiasing blends it halfway into either background; the primary
    /// and secondary grays never do.
    private func speaksInRed(_ element: XCUIElement) -> Bool {
        guard let picture = element.screenshot().image.cgImage else { return false }
        let width = picture.width
        let height = picture.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard
                let context = CGContext(
                    data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return false }
        for pixel in stride(from: 0, to: pixels.count, by: 4) {
            let red = Int(pixels[pixel])
            let green = Int(pixels[pixel + 1])
            let blue = Int(pixels[pixel + 2])
            if red >= 200 && green <= 140 && blue <= 140 { return true }
        }
        return false
    }

    /// Makes a sync fail and keep failing: the pushed row is re-served with
    /// a blob the master key cannot open, at a seq past the local cursor, so
    /// the relaunch's pull stops on it — and so does every sync after, the
    /// resume point never passing the row.
    ///
    /// The wait for the attention line stays here; the caller asserts it
    /// appeared.
    private func relaunchOntoAFailedSync(_ app: XCUIApplication) throws
        -> (relaunched: XCUIApplication, attention: XCUIElement)
    {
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
        let relaunched = try launchApp()
        XCTAssertTrue(relaunched.exists, "spawned app did not appear")
        let attention = relaunched.staticTexts.containing(
            NSPredicate(format: "label CONTAINS %@", "couldn't be decrypted")
        ).firstMatch
        _ = attention.waitForExistence(timeout: 10)
        return (relaunched, attention)
    }

    /// A sync message that stands takes the bottom row's words, never its
    /// Undo: a delete made under it still offers the button, and the button
    /// takes the delete back.
    func testAStandingSyncMessageKeepsTheUndoOffer() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        createNote(app, text: "Plain note")
        XCTAssertTrue(showList(app), "list did not reappear")
        let pushedNotes = try XCTUnwrap(waitForServerPush(), "the pushed note never reached the fake server")
        XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
        let (relaunched, attention) = try relaunchOntoAFailedSync(app)
        XCTAssertTrue(attention.exists, "the failed sync never showed the attention line\n\(relaunched.debugDescription)")

        let row = relaunched.staticTexts["Plain note"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the note is not in the list\n\(relaunched.debugDescription)")
        XCTAssertTrue(swipeToDelete(relaunched, row: row), "swipe Delete action did not appear")
        XCTAssertTrue(attention.waitForExistence(timeout: 5), "the delete's offer replaced the sync's message")
        let undo = relaunched.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "no Undo offer beside the standing sync message")
        undo.tap()
        XCTAssertTrue(
            row.waitForExistence(timeout: 10),
            "the Undo beside the sync message did not bring the note back\n\(relaunched.debugDescription)")
    }

    func testRelaunchKeepsNotes() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        createNote(app, text: "Persisted note")
        XCTAssertTrue(showList(app), "list did not reappear")
        XCTAssertTrue(app.staticTexts["Persisted note"].exists, "the persisted note did not appear in the list")

        app.terminate()
        let relaunched = try launchApp()
        XCTAssertTrue(relaunched.exists, "spawned app did not appear")
        XCTAssertTrue(
            relaunched.staticTexts["Persisted note"].waitForExistence(timeout: 30),
            "the note did not survive a relaunch\n\(relaunched.debugDescription)"
        )
    }

    /// The relaunch is the only observation window: the list would otherwise
    /// be rebuilt by a user action.
    func testPulledNoteAppearsInTheList() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        createNote(app, text: "Resurrected")
        XCTAssertTrue(showList(app), "list did not reappear")
        let pushedNotes = try XCTUnwrap(waitForServerPush(), "the pushed note never reached the fake server")
        XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
        let captured = try readServerState()
        let capturedNotes = try XCTUnwrap(
            captured?["notes"] as? [String: [String: Any]], "no server notes after the push"
        )

        let deleted = deleteNoteAndWaitForTheTombstonePush(app, row: app.staticTexts["Resurrected"])
        XCTAssertTrue(deleted.undoOffered, "delete did not offer Undo")
        let serverNotes = try XCTUnwrap(deleted.serverNotes, "the tombstone never reached the fake server")
        XCTAssertTrue(
            serverNotes.values.allSatisfy { ($0["deleted"] as? Bool) == true },
            "the fake server notes are not all deleted")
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

        let relaunched = try launchApp()
        XCTAssertTrue(relaunched.exists, "spawned app did not appear")
        XCTAssertTrue(
            relaunched.staticTexts["Resurrected"].waitForExistence(timeout: 30),
            "the pulled note never appeared in the list\n\(relaunched.debugDescription)"
        )
    }

    func testPreviewRendersMarkdown() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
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
        XCTAssertEqual(
            settledEditorText(editor, expected: "# Heading one\n\n**bold** move"),
            "# Heading one\n\n**bold** move",
            "the editor does not show the note's markdown after leaving the preview")

        // Preview persists across a note switch: the mode belongs to the
        // session's reading, not to the note it was switched on for.
        // Creating a note is writing, so New Note still opens the editor.
        createNote(app, text: "# Second note\n\nplain second body")
        previewButton.tap()
        XCTAssertTrue(showList(app), "list did not reappear")
        // The row reads as the preview does: no heading markers.
        let secondRow = app.staticTexts["Second note"]
        XCTAssertTrue(secondRow.waitForExistence(timeout: 10), "second row did not appear\n\(app.debugDescription)")
        secondRow.tap()
        let renderedSecond = app.staticTexts.containing(
            NSPredicate(format: "label CONTAINS 'plain second body'")
        ).firstMatch
        XCTAssertTrue(renderedSecond.waitForExistence(timeout: 10), "preview did not carry across the note switch")
        XCTAssertFalse(app.textViews.firstMatch.exists, "the editor replaced the preview after a note switch")

        XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
        XCTAssertTrue(
            app.textViews.firstMatch.waitForExistence(timeout: 10),
            "a new note did not open the editor out of the session's preview"
        )
    }

    /// Waits until the editor's text is `expected` and returns the text
    /// last read, so no step races the one before it.
    ///
    /// The test asserts got vs want: an unasserted wait would let every
    /// toolbar action no-op unnoticed.
    private func settledEditorText(_ editor: XCUIElement, expected: String) -> String {
        let matched = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", expected),
            object: editor
        )
        _ = XCTWaiter.wait(for: [matched], timeout: 5)
        return editor.value as? String ?? ""
    }

    #if os(iOS)
        func testMarkdownToolbar() throws {
            let (app, setupScreenShown) = try setUpThroughSetupFlow()
            XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
            XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
            XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
            let editor = waitForEditor(app)
            XCTAssertTrue(editor.exists, "editor did not appear")
            click(editor)
            let bold = app.buttons["Markdown Bold"]
            XCTAssertTrue(
                bold.waitForExistence(timeout: 10), "markdown toolbar did not appear above the keyboard\n\(app.debugDescription)")

            bold.tap()
            XCTAssertEqual(
                settledEditorText(editor, expected: "****"),
                "****",
                "the editor does not show the expected text")
            // The caret sits between the pairs: "\n" and every later action
            // land inside the bold markers, not after them.
            editor.typeText("hi")
            XCTAssertEqual(
                settledEditorText(editor, expected: "**hi**"),
                "**hi**",
                "the editor does not show the expected text")
            editor.typeText("\n")
            XCTAssertEqual(
                settledEditorText(editor, expected: "**hi\n**"),
                "**hi\n**",
                "the editor does not show the expected text")
            app.buttons["Markdown Italic"].tap()
            XCTAssertEqual(
                settledEditorText(editor, expected: "**hi\n****"),
                "**hi\n****",
                "the editor does not show the expected text")
            editor.typeText("yo")
            XCTAssertEqual(
                settledEditorText(editor, expected: "**hi\n*yo***"),
                "**hi\n*yo***",
                "the editor does not show the expected text")
            app.buttons["Markdown Heading"].tap()
            // The heading action has one level, ###.
            XCTAssertEqual(
                settledEditorText(editor, expected: "**hi\n### *yo***"),
                "**hi\n### *yo***",
                "the editor does not show the expected text")
            app.buttons["Markdown Heading"].tap()
            XCTAssertEqual(
                settledEditorText(editor, expected: "**hi\n*yo***"),
                "**hi\n*yo***",
                "the editor does not show the expected text")
            app.buttons["Markdown Heading"].tap()
            XCTAssertEqual(
                settledEditorText(editor, expected: "**hi\n### *yo***"),
                "**hi\n### *yo***",
                "the editor does not show the expected text")
            app.buttons["Markdown Link"].tap()
            XCTAssertEqual(
                settledEditorText(editor, expected: "**hi\n### *yo[text](url)***"),
                "**hi\n### *yo[text](url)***",
                "the editor does not show the expected text")
            editor.typeText("example.com")
            XCTAssertEqual(
                settledEditorText(editor, expected: "**hi\n### *yo[example.com](url)***"),
                "**hi\n### *yo[example.com](url)***",
                "the editor does not show the expected text")
            app.buttons["Markdown List"].tap()
            XCTAssertEqual(
                settledEditorText(editor, expected: "**hi\n- ### *yo[example.com](url)***"),
                "**hi\n- ### *yo[example.com](url)***",
                "the editor does not show the expected text")
            // The caret sits before the link's closing bracket; the code
            // markers land there, the caret between them.
            app.buttons["Markdown Code"].tap()
            XCTAssertEqual(
                settledEditorText(editor, expected: "**hi\n- ### *yo[example.com``](url)***"),
                "**hi\n- ### *yo[example.com``](url)***",
                "the editor does not show the expected text")
            editor.typeText("x")
            XCTAssertEqual(
                settledEditorText(editor, expected: "**hi\n- ### *yo[example.com`x`](url)***"),
                "**hi\n- ### *yo[example.com`x`](url)***",
                "the editor does not show the expected text")
        }
    #endif

    /// The lock sheet's own Lock button.
    ///
    /// The toolbar's is "Lock Note" with an identifier, so the sheet's label
    /// is the sheet's alone.
    private func lockSheetButton(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(
            NSPredicate(format: "label == %@", "Lock")
        ).firstMatch
    }

    /// Creates a note, locks it through the lock sheet, and returns with
    /// the list showing its locked row.
    ///
    /// The waits stay here; the caller asserts each screen appeared and the
    /// row shows locked.
    ///
    /// Call it on a fresh process: setup or unlock cached the typed password
    /// for the session, and the lock sheet skips its field while the cache
    /// holds; a fresh process clears the cache, so the lock still exercises
    /// the password path — a typo must not seal the note under a password
    /// nobody can recover.
    private func createAndLockNote(_ app: XCUIApplication, text: String)
        -> (lockedRow: XCUIElement, lockToolbarShown: Bool, lockSheetShown: Bool, lockSheetButtonShown: Bool)
    {
        createNote(app, text: text)
        let lockToolbarButton = app.buttons["LockToolbar"]
        let lockToolbarShown = lockToolbarButton.waitForExistence(timeout: 10)
        if lockToolbarShown {
            lockToolbarButton.tap()
        }
        let sheetPassword = app.secureTextFields["Password"]
        let lockSheetShown = sheetPassword.waitForExistence(timeout: 10)
        if lockSheetShown {
            click(sheetPassword)
            sheetPassword.typeText(Self.password)
        }
        // Locking runs the KDF twice (verify, then seal); the sheet stays up
        // while it works. The locked detail's own Password field would keep
        // sheetPassword's query alive, so the dismiss is waited on through
        // that button instead.
        let sheetLockButton = lockSheetButton(app)
        let lockSheetButtonShown = sheetLockButton.waitForExistence(timeout: 5)
        if lockSheetButtonShown {
            click(sheetLockButton)
            let sheetGone = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: sheetLockButton)
            wait(for: [sheetGone], timeout: 30)
        }

        XCTAssertTrue(showList(app), "list did not reappear")
        let lockedRow = app.staticTexts["Locked Note"]
        _ = lockedRow.waitForExistence(timeout: 10)
        return (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown)
    }

    func testLockedNoteSwipeOpensUnlockInsteadOfDeleting() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()
        let fresh = try launchApp()
        XCTAssertTrue(fresh.exists, "spawned app did not appear")
        let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
            createAndLockNote(fresh, text: "Secret stash")
        XCTAssertTrue(lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
        XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")

        // The seal cached the password for the session; only a fresh process
        // (no cache) meets the prompt the swipe must open.
        let relaunched = try launchApp()
        XCTAssertTrue(relaunched.exists, "spawned app did not appear")
        let row = relaunched.staticTexts["Locked Note"]
        XCTAssertTrue(
            row.waitForExistence(timeout: 30),
            "the locked note did not survive the relaunch\n\(relaunched.debugDescription)"
        )

        XCTAssertTrue(swipeToDelete(relaunched, row: row), "swipe Delete action did not appear")
        XCTAssertTrue(
            relaunched.secureTextFields["Password"].waitForExistence(timeout: 10),
            "the locked row's swipe did not open the unlock flow\n\(relaunched.debugDescription)"
        )
        XCTAssertTrue(showList(relaunched), "list did not reappear")
        XCTAssertTrue(
            row.waitForExistence(timeout: 10),
            "the locked note was deleted by its swipe\n\(relaunched.debugDescription)"
        )
    }

    /// A locked note the session holds open deletes like any other: its
    /// swipe is a delete, and the Undo offer brings the row back, blob and
    /// all — it reads locked again, not as its plaintext.
    func testAnOpenedLockedNoteDeletesBySwipeAndUndoBringsItBack() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()
        let fresh = try launchApp()
        XCTAssertTrue(fresh.exists, "spawned app did not appear")
        let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
            createAndLockNote(fresh, text: "Secret stash")
        XCTAssertTrue(lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetButtonShown, "lock sheet button did not appear")
        XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")

        // A fresh process holds no verified password: the row's detail
        // prompts, and this unlock opens the note for the session.
        let relaunched = try launchApp()
        XCTAssertTrue(relaunched.exists, "spawned app did not appear")
        let row = relaunched.staticTexts["Locked Note"]
        XCTAssertTrue(
            row.waitForExistence(timeout: 30),
            "the locked note did not survive the relaunch\n\(relaunched.debugDescription)"
        )
        row.tap()
        let (editor, detailShown) = unlockThroughDetail(relaunched)
        XCTAssertTrue(detailShown, "locked detail did not appear\n\(relaunched.debugDescription)")
        XCTAssertTrue(editor.exists, "editor did not open after unlock")
        XCTAssertTrue(showList(relaunched), "list did not reappear")

        XCTAssertTrue(swipeToDelete(relaunched, row: row), "swipe Delete action did not appear")
        let gone = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: row)
        XCTAssertEqual(
            XCTWaiter.wait(for: [gone], timeout: 5), .completed,
            "the swipe did not delete the locked note the session holds open\n\(relaunched.debugDescription)")
        let undo = relaunched.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "delete did not offer Undo")
        undo.tap()
        XCTAssertTrue(
            row.waitForExistence(timeout: 10),
            "the deleted locked note did not come back after Undo\n\(relaunched.debugDescription)")
        XCTAssertFalse(
            relaunched.staticTexts["Secret stash"].exists,
            "the restored note lost its lock: its plaintext is in the row\n\(relaunched.debugDescription)")
    }

    /// The locked swipe posts no notice — the unlock prompt it opened is
    /// the whole answer — and a later delete still shows its undo offer.
    func testLockedSwipeOpensNoNoticeAndDeleteStillOffersUndo() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()
        let fresh = try launchApp()
        XCTAssertTrue(fresh.exists, "spawned app did not appear")
        let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
            createAndLockNote(fresh, text: "Secret stash")
        XCTAssertTrue(lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
        XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")
        let relaunched = try launchApp()
        XCTAssertTrue(relaunched.exists, "spawned app did not appear")
        let row = relaunched.staticTexts["Locked Note"]
        XCTAssertTrue(
            row.waitForExistence(timeout: 30),
            "the locked note did not survive the relaunch\n\(relaunched.debugDescription)"
        )

        XCTAssertTrue(swipeToDelete(relaunched, row: row), "swipe Delete action did not appear")
        XCTAssertTrue(
            relaunched.secureTextFields["Password"].waitForExistence(timeout: 10),
            "the locked row's swipe did not open the unlock flow\n\(relaunched.debugDescription)"
        )
        XCTAssertTrue(showList(relaunched), "list did not reappear")
        XCTAssertFalse(
            relaunched.staticTexts["This note is locked. Unlock it to delete it."].exists,
            "the locked swipe posted a notice\n\(relaunched.debugDescription)"
        )

        createNote(relaunched, text: "Scratch")
        XCTAssertTrue(showList(relaunched), "list did not reappear")
        let scratchRow = relaunched.staticTexts["Scratch"]
        XCTAssertTrue(scratchRow.waitForExistence(timeout: 10), "scratch row did not appear\n\(relaunched.debugDescription)")
        XCTAssertTrue(swipeToDelete(relaunched, row: scratchRow), "swipe Delete action did not appear")
        XCTAssertTrue(
            relaunched.staticTexts["Note deleted."].waitForExistence(timeout: 5),
            "the delete posted no undo offer\n\(relaunched.debugDescription)"
        )
    }

    func testLockedRowCarriesARelativeDate() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()
        let fresh = try launchApp()
        XCTAssertTrue(fresh.exists, "spawned app did not appear")
        let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
            createAndLockNote(fresh, text: "Secret stash")
        XCTAssertTrue(lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
        XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")
        let relaunched = try launchApp()
        XCTAssertTrue(relaunched.exists, "spawned app did not appear")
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
    ///
    /// The waits stay here; the caller asserts the detail appeared and the
    /// editor opened.
    private func unlockThroughDetail(_ app: XCUIApplication) -> (editor: XCUIElement, detailShown: Bool) {
        let detailPassword = app.secureTextFields["Password"]
        let detailShown = detailPassword.waitForExistence(timeout: 10)
        if detailShown {
            click(detailPassword)
            detailPassword.typeText(Self.password)
            click(app.buttons["Unlock"])
            let editor = app.textViews.firstMatch
            _ = editor.waitForExistence(timeout: 30)
            return (editor, detailShown)
        }
        return (app.textViews.firstMatch, detailShown)
    }

    /// A locked note survives the relaunch with an edit made while it was
    /// unlocked: the migration path must not rebuild the store, and the
    /// reseal must reach it.
    func testRelaunchKeepsAnUnlockedNoteEdit() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()
        let fresh = try launchApp()
        XCTAssertTrue(fresh.exists, "spawned app did not appear")
        let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
            createAndLockNote(fresh, text: "Secret stash")
        XCTAssertTrue(lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
        XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")
        // The seal cached the password for that session: the detail would
        // open on its own. A fresh process meets the prompt this test
        // unlocks through.
        let relaunched = try launchApp()
        XCTAssertTrue(relaunched.exists, "spawned app did not appear")
        let row = relaunched.staticTexts["Locked Note"]
        XCTAssertTrue(
            row.waitForExistence(timeout: 30),
            "the locked note did not survive the relaunch\n\(relaunched.debugDescription)"
        )
        row.tap()
        let (editor, detailShown) = unlockThroughDetail(relaunched)
        XCTAssertTrue(detailShown, "locked detail did not appear\n\(relaunched.debugDescription)")
        XCTAssertTrue(editor.exists, "editor did not open after unlock")
        click(editor)
        editor.typeText("\nedit after unlock")
        let pushedNotes = try XCTUnwrap(waitForServerPush(), "the pushed note never reached the fake server")
        XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
        relaunched.terminate()

        let second = try launchApp()
        XCTAssertTrue(second.exists, "spawned app did not appear")
        let reopenedRow = second.staticTexts["Locked Note"]
        XCTAssertTrue(
            reopenedRow.waitForExistence(timeout: 30),
            "the locked note did not survive the relaunch\n\(second.debugDescription)"
        )
        reopenedRow.tap()
        let (reopened, reopenedDetailShown) = unlockThroughDetail(second)
        XCTAssertTrue(reopenedDetailShown, "locked detail did not appear\n\(second.debugDescription)")
        XCTAssertTrue(reopened.exists, "editor did not open after unlock")
        let value = reopened.value as? String ?? ""
        XCTAssertTrue(
            value.contains("edit after unlock"),
            "the edit did not survive the relaunch; editor value: \(value)"
        )
    }

    func testLockAndUnlockNote() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()
        let fresh = try launchApp()
        XCTAssertTrue(fresh.exists, "spawned app did not appear")
        let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
            createAndLockNote(fresh, text: "Secret stash")
        XCTAssertTrue(lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
        XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")

        // The seal verified the password into the session cache: the locked
        // detail opens on its own, with no password field.
        lockedRow.tap()
        let editor = waitForEditor(fresh)
        XCTAssertTrue(editor.exists, "editor did not appear")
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
        XCTAssertTrue(showList(fresh), "list did not reappear")
        XCTAssertTrue(
            lockedRow.waitForExistence(timeout: 10), "row did not show the locked state after relock\n\(fresh.debugDescription)")

        // A fresh process has no cached password: the locked detail prompts,
        // and a typo is reported there while the note stays shut.
        let relaunched = try launchApp()
        XCTAssertTrue(relaunched.exists, "spawned app did not appear")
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
        let typo = relaunched.staticTexts["That password is incorrect. Try again."]
        XCTAssertTrue(
            typo.waitForExistence(timeout: 10),
            "the wrong password was never reported\n\(relaunched.debugDescription)"
        )
        // The app cleared and refocused the field after the typo, so the
        // retry types straight into it.
        let (reopenedEditor, reopenedDetailShown) = unlockThroughDetail(relaunched)
        XCTAssertTrue(reopenedDetailShown, "locked detail did not appear\n\(relaunched.debugDescription)")
        XCTAssertTrue(reopenedEditor.exists, "editor did not open after unlock")
        let resealedValue = reopenedEditor.value as? String ?? ""
        XCTAssertTrue(
            resealedValue.contains("edit after unlock"),
            "the edit did not survive the relock; editor value: \(resealedValue)"
        )
    }

    /// The server lost its keyring row (a restored database): no password
    /// opens a keyring that is not there, so the next sync tears the session
    /// down and setup returns — the only screen that can create a keyring.
    func testWipedServerKeyringReturnsToSetup() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()

        var state = try XCTUnwrap(readServerState(), "server state unreadable at wipe time")
        state["keyringBlob"] = nil
        state["keyringVersion"] = 0
        try writeServerState(state)

        let relaunched = try launchApp()
        XCTAssertTrue(relaunched.exists, "spawned app did not appear")
        let setupField = relaunched.secureTextFields["Password"]
        XCTAssertTrue(
            setupField.waitForExistence(timeout: 30),
            "the app did not return to setup after the server lost its keyring\n\(relaunched.debugDescription)"
        )
        XCTAssertTrue(
            relaunched.buttons["Set Password"].exists,
            "the screen is not setup (no Set Password button)\n\(relaunched.debugDescription)"
        )
    }

    /// The unlock screen verifies the typed password before the session
    /// starts: a wrong password is refused with the error line, and the app
    /// never enters the notes.
    ///
    /// The screen is reached the way the app reaches it: the device's key
    /// stops matching the server keyring (the password changed on another
    /// device), the sync tears the session down, and the keyring check
    /// routes to unlock. The keyring is another key's, so no password opens
    /// it — but a wrong password must still be refused, not waved through.
    func testUnlockScreenRefusesAWrongPassword() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()

        var state = try XCTUnwrap(readServerState(), "server state unreadable at the keyring swap")
        state["keyringBlob"] = ServerKeyring.anotherKey
        try writeServerState(state)

        let relaunched = try launchApp()
        XCTAssertTrue(relaunched.exists, "spawned app did not appear")
        let passwordField = relaunched.secureTextFields["Password"]
        XCTAssertTrue(
            passwordField.waitForExistence(timeout: 30),
            "the app did not reach the unlock screen\n\(relaunched.debugDescription)")
        click(passwordField)
        passwordField.typeText("wrong password")
        click(relaunched.buttons["Unlock"])
        let refused = relaunched.staticTexts["That password is incorrect. Try again."]
        XCTAssertTrue(
            refused.waitForExistence(timeout: 30),
            "the wrong password was never refused on the unlock screen\n\(relaunched.debugDescription)")
    }

    /// A second device holds no key and meets the server's keyring: the
    /// unlock screen asks for the password the first device set.
    ///
    /// A wrong one
    /// is refused there, the right one reaches the list with the first
    /// device's notes, and the relaunch needs no password again: the key was
    /// saved.
    func testASecondDeviceUnlocksWithTheFirstOnesPasswordAndKeepsTheKey() throws {
        let (first, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(first.debugDescription)")
        XCTAssertTrue(isListShown(first, timeout: 30), "note list did not appear after setup")
        createNote(first, text: "Shared note")
        XCTAssertTrue(showList(first), "list did not reappear")
        let pushedNotes = try XCTUnwrap(waitForServerPush(), "the pushed note never reached the fake server")
        XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
        first.terminate()

        // The fake keeps its state per store directory; one server stands
        // behind both devices, so the second device's directory gets the
        // first's server state. The directory's name is the Keychain
        // service's suffix, so it is this test's alone.
        let secondDirectory = try XCTUnwrap(tempDirectory, "the test has no temp directory")
            .appendingPathComponent("second-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: secondDirectory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: try serverStateFileURL, to: secondDirectory.appendingPathComponent("fake-server.json"))

        let second = try launchApp(storeDirectory: secondDirectory)
        XCTAssertTrue(second.exists, "the second device did not appear")
        XCTAssertTrue(
            second.staticTexts["Enter the password you created on your other device."].waitForExistence(timeout: 30),
            "the second device did not reach the unlock screen\n\(second.debugDescription)")
        let passwordField = second.secureTextFields["Password"]
        XCTAssertTrue(passwordField.waitForExistence(timeout: 10), "the unlock screen has no password field")
        click(passwordField)
        passwordField.typeText("wrong password")
        click(second.buttons["Unlock"])
        let refused = second.staticTexts["That password is incorrect. Try again."]
        XCTAssertTrue(
            refused.waitForExistence(timeout: 30),
            "the wrong password was never refused on the unlock screen\n\(second.debugDescription)")
        // The refusal cleared the field and took the focus back.
        click(passwordField)
        passwordField.typeText(Self.password)
        click(second.buttons["Unlock"])
        XCTAssertTrue(
            second.staticTexts["Shared note"].waitForExistence(timeout: 30),
            "the right password did not reach the first device's notes\n\(second.debugDescription)")

        second.terminate()
        let relaunched = try launchApp(storeDirectory: secondDirectory)
        XCTAssertTrue(relaunched.exists, "the second device did not appear")
        XCTAssertTrue(
            relaunched.staticTexts["Shared note"].waitForExistence(timeout: 30),
            "the relaunch asked for the password again: the unlock saved no key\n\(relaunched.debugDescription)")
        XCTAssertFalse(
            relaunched.secureTextFields["Password"].exists,
            "the relaunch is on the unlock screen\n\(relaunched.debugDescription)")
    }

    /// The stale-key flow deletes the Keychain item, and the relaunch is
    /// what shows it.
    ///
    /// Reached the way the app reaches it (the other key's keyring above),
    /// the flow tears the session down once the unlock screen is up — then
    /// the app is terminated and relaunched. With the item deleted the launch
    /// routes to the unlock screen; with the old key still in the Keychain
    /// the launch would show the list first, and only the sync's keyring
    /// check would tear it back down, with the stale-key prompt the
    /// relaunch must never show.
    func testStaleKeyDeletesTheKeychainItem() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()

        var state = try XCTUnwrap(readServerState(), "server state unreadable at the keyring swap")
        state["keyringBlob"] = ServerKeyring.anotherKey
        try writeServerState(state)

        let stale = try launchApp()
        XCTAssertTrue(stale.exists, "spawned app did not appear")
        let stalePrompt = stale.staticTexts["Your password was changed on another device. Enter that password to continue."]
        XCTAssertTrue(
            stalePrompt.waitForExistence(timeout: 30),
            "the stale key never reached the unlock screen\n\(stale.debugDescription)")
        stale.terminate()

        // The relaunch polls, and the list and the stale-key prompt are
        // watched for the whole wait. The prompt is what tells the two
        // launches apart: without the deletion the list lives only the
        // milliseconds before the sync tears it down, less than the ~3 s the
        // automation session takes to its first snapshot (measured
        // 2026-12-02), and it comes back with the stale-key prompt; the
        // list is watched anyway, for a slower teardown.
        let relaunched = try launchApp()
        XCTAssertTrue(relaunched.exists, "spawned app did not appear")
        let passwordField = relaunched.secureTextFields["Password"]
        let newNote = relaunched.buttons["New Note"]
        let promptAgain = relaunched.staticTexts[
            "Your password was changed on another device. Enter that password to continue."
        ]
        var listShown = false
        var promptShown = false
        let unlockShown = NSPredicate { _, _ in
            if newNote.exists { listShown = true }
            if promptAgain.exists { promptShown = true }
            return passwordField.exists
        }
        let unlockWait = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: unlockShown, object: nil)], timeout: 10)
        XCTAssertEqual(unlockWait, .completed, "the relaunch never reached the unlock screen\n\(relaunched.debugDescription)")
        XCTAssertFalse(
            listShown,
            "the relaunch showed the list before unlock: the stale-key flow left the old key in the Keychain"
        )
        XCTAssertFalse(
            promptShown,
            "the relaunch tore its own session down again with the stale-key prompt: the old key was still in the Keychain"
        )
    }

    /// Becoming active syncs: a note another device deleted while the app
    /// sat in the background leaves the list on return, with no edit of its
    /// own to trigger the debounced push. The server changes under a live
    /// app here — the fake rereads its file — and the only sync trigger left
    /// is the scene coming back active.
    #if os(iOS)
        func testBecomingActiveSyncs() throws {
            let (app, setupScreenShown) = try setUpThroughSetupFlow()
            XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
            XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
            createNote(app, text: "Deleted elsewhere")
            XCTAssertTrue(showList(app), "list did not reappear")
            let pushedNotes = try XCTUnwrap(waitForServerPush(), "the pushed note never reached the fake server")
            XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
            let row = app.staticTexts["Deleted elsewhere"]
            XCTAssertTrue(row.waitForExistence(timeout: 10), "the pushed note is not in the list")

            XCUIDevice.shared.press(.home)
            let backgrounded = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in app.state == .runningBackground },
                object: nil
            )
            XCTAssertEqual(XCTWaiter.wait(for: [backgrounded], timeout: 10), .completed, "the home press left the app in front")

            // Another device's delete: the row becomes a tombstone at a
            // version and seq past the local cursor.
            var state = try XCTUnwrap(readServerState(), "server state unreadable at the rewrite")
            var notes = try XCTUnwrap(state["notes"] as? [String: [String: Any]], "server holds no notes")
            let id = try XCTUnwrap(notes.keys.first, "no note id on the server")
            var serverRow = try XCTUnwrap(notes[id], "the server state lost the note row")
            let nextSeq = (state["nextSeq"] as? Int ?? 0) + 1
            serverRow["deleted"] = true
            serverRow["blob"] = NSNull()
            serverRow["seq"] = nextSeq
            serverRow["version"] = (serverRow["version"] as? Int ?? 0) + 1
            notes[id] = serverRow
            state["notes"] = notes
            state["nextSeq"] = nextSeq
            try writeServerState(state)

            app.activate()
            // The list is waited back first: a negative wait evaluated on a
            // snapshot taken before the list reappeared would pass with no
            // sync at all.
            XCTAssertTrue(isListShown(app, timeout: 10), "the list did not come back on return")
            let rowGone = expectation(
                for: NSPredicate(format: "exists == 0"), evaluatedWith: row)
            XCTAssertEqual(
                XCTWaiter.wait(for: [rowGone], timeout: 10), .completed,
                "the note another device deleted stayed in the list: becoming active did not sync")
        }
    #endif

    /// Another device's edit of the open note arrives through a sync: the
    /// editor shows the store's new text, and the next keystroke lands on it
    /// — never the old text written over the pulled one.
    #if os(iOS)
        func testAPulledEditReplacesTheOpenEditorsText() throws {
            let (app, setupScreenShown) = try setUpThroughSetupFlow()
            XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
            XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
            createNote(app, text: "Typed here")
            let editor = app.textViews.firstMatch
            XCTAssertEqual(
                settledEditorText(editor, expected: "Typed here"), "Typed here", "the editor does not show the typed text")
            let pushedNotes = try XCTUnwrap(waitForServerPush(), "the pushed note never reached the fake server")
            XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")

            XCUIDevice.shared.press(.home)
            let backgrounded = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in app.state == .runningBackground },
                object: nil
            )
            XCTAssertEqual(XCTWaiter.wait(for: [backgrounded], timeout: 10), .completed, "the home press left the app in front")
            // The server re-serves the pushed note with another text at its
            // next read, past the local cursor; becoming active pulls it.
            var state = try XCTUnwrap(readServerState(), "server state unreadable at the edit")
            state["edits"] = [try XCTUnwrap(pushedNotes.keys.first, "no note id on the server"): "Edited elsewhere"]
            try writeServerState(state)

            app.activate()
            XCTAssertEqual(
                settledEditorText(editor, expected: "Edited elsewhere"), "Edited elsewhere",
                "the editor kept its old text after the pull replaced the open note's\n\(app.debugDescription)")
            click(editor)
            editor.typeText("!")
            XCTAssertEqual(
                settledEditorText(editor, expected: "Edited elsewhere!"), "Edited elsewhere!",
                "the keystroke did not land on the pulled text")
        }
    #endif

    /// Another device's delete of the open note arrives through a sync: the
    /// editor leaves with the note and the list no longer shows its row.
    #if os(iOS)
        func testAPulledDeleteClosesTheOpenNote() throws {
            let (app, setupScreenShown) = try setUpThroughSetupFlow()
            XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
            XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
            createNote(app, text: "Gone elsewhere")
            let pushedNotes = try XCTUnwrap(waitForServerPush(), "the pushed note never reached the fake server")
            XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")

            XCUIDevice.shared.press(.home)
            let backgrounded = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in app.state == .runningBackground },
                object: nil
            )
            XCTAssertEqual(XCTWaiter.wait(for: [backgrounded], timeout: 10), .completed, "the home press left the app in front")
            var state = try XCTUnwrap(readServerState(), "server state unreadable at the delete")
            var notes = try XCTUnwrap(state["notes"] as? [String: [String: Any]], "server holds no notes")
            let id = try XCTUnwrap(notes.keys.first, "no note id on the server")
            var serverRow = try XCTUnwrap(notes[id], "the server state lost the note row")
            let nextSeq = (state["nextSeq"] as? Int ?? 0) + 1
            serverRow["deleted"] = true
            serverRow["blob"] = NSNull()
            serverRow["seq"] = nextSeq
            serverRow["version"] = (serverRow["version"] as? Int ?? 0) + 1
            notes[id] = serverRow
            state["notes"] = notes
            state["nextSeq"] = nextSeq
            try writeServerState(state)

            app.activate()
            let editorGone = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: app.textViews.firstMatch)
            XCTAssertEqual(
                XCTWaiter.wait(for: [editorGone], timeout: 10), .completed,
                "the editor stayed up for a note the pull removed\n\(app.debugDescription)")
            XCTAssertTrue(showList(app), "the list did not come back")
            let rowGone = expectation(
                for: NSPredicate(format: "exists == 0"), evaluatedWith: app.staticTexts["Gone elsewhere"])
            XCTAssertEqual(
                XCTWaiter.wait(for: [rowGone], timeout: 10), .completed,
                "the row of the note another device deleted stayed in the list")
        }
    #endif

    /// A local store that will not open is said in one screen, with a Try
    /// Again that opens the model afresh once the store can: the store's folder under a regular file, the file gone,
    /// then the button.
    func testAStoreThatWillNotOpenSaysSo() throws {
        let directory = try XCTUnwrap(tempDirectory, "the test has no temp directory")
        let blocker = directory.appendingPathComponent("blocker")
        try Data("a file where the store's folder would be".utf8).write(to: blocker)
        let blocked = try launchApp(storeDirectory: blocker.appendingPathComponent("store", isDirectory: true))
        XCTAssertTrue(
            blocked.staticTexts["Can't Open Notes"].waitForExistence(timeout: 30),
            "a store that will not open showed no screen saying so\n\(blocked.debugDescription)")
        let retry = blocked.buttons["Try Again"]
        XCTAssertTrue(retry.exists, "the screen has no Try Again")

        try FileManager.default.removeItem(at: blocker)
        click(retry)
        XCTAssertTrue(
            blocked.secureTextFields["Password"].waitForExistence(timeout: 30),
            "Try Again did not open the model once the store could: setup did not appear\n\(blocked.debugDescription)")
    }

    /// The lock sheet verifies the typed password against the keyring before
    /// anything seals: a typo must be refused with nothing sealed, because a
    /// note sealed under a typo can never be opened again.
    func testLockWithATypoSealsNothing() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()
        // A fresh process holds no verified password, so the lock goes
        // through the sheet this test types the typo into.
        let fresh = try launchApp()
        XCTAssertTrue(fresh.exists, "spawned app did not appear")
        createNote(fresh, text: "Precious")
        let lockToolbar = fresh.buttons["LockToolbar"]
        XCTAssertTrue(
            lockToolbar.waitForExistence(timeout: 10),
            "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)"
        )
        lockToolbar.tap()
        let sheetPassword = fresh.secureTextFields["Password"]
        XCTAssertTrue(sheetPassword.waitForExistence(timeout: 10), "lock sheet did not appear\n\(fresh.debugDescription)")
        click(sheetPassword)
        sheetPassword.typeText("wrong password")
        click(lockSheetButton(fresh))
        let refused = fresh.staticTexts["That password is incorrect. Try again."]
        XCTAssertTrue(refused.waitForExistence(timeout: 10), "the typo was never refused\n\(fresh.debugDescription)")
        // Nothing was sealed: canceling the sheet brings back the plain row.
        click(fresh.buttons["Cancel"])
        XCTAssertTrue(showList(fresh), "list did not reappear")
        XCTAssertTrue(
            fresh.staticTexts["Precious"].waitForExistence(timeout: 10),
            "the note lost its title: a typo sealed it\n\(fresh.debugDescription)"
        )
        XCTAssertEqual(
            fresh.staticTexts.matching(NSPredicate(format: "label == %@", "Locked Note")).count, 0,
            "a typo sealed the note\n\(fresh.debugDescription)"
        )
    }

    /// The sheet's verified password joins the session cache: the next lock
    /// seals straight away, with no sheet and no retyped password.
    func testSecondLockUsesTheSessionPassword() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()
        // A fresh process seals the first note through the sheet; the sheet's
        // verified password joins the session cache.
        let fresh = try launchApp()
        XCTAssertTrue(fresh.exists, "spawned app did not appear")
        let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
            createAndLockNote(fresh, text: "First stash")
        XCTAssertTrue(lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
        XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")

        createNote(fresh, text: "Second stash")
        let secondToolbar = fresh.buttons["LockToolbar"]
        XCTAssertTrue(
            secondToolbar.waitForExistence(timeout: 10),
            "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)"
        )
        secondToolbar.tap()
        let sheetField = fresh.secureTextFields["Password"]
        XCTAssertFalse(
            sheetField.waitForExistence(timeout: 3),
            "the second lock asked for the password again\n\(fresh.debugDescription)"
        )
        XCTAssertTrue(showList(fresh), "list did not reappear")
        XCTAssertEqual(
            fresh.staticTexts.matching(NSPredicate(format: "label == %@", "Locked Note")).count, 2,
            "the second note did not seal under the session password\n\(fresh.debugDescription)"
        )
    }

    /// The lock sheet's Cancel is disabled while the seal runs: the sheet
    /// closes by itself when the seal ends, and a Cancel in that window would
    /// leave a note still locking behind a sheet already gone.
    func testTheLockSheetsCancelIsDisabledWhileTheSealRuns() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        // A fresh process holds no verified password: the lock goes through
        // the sheet, whose Cancel is the button under test.
        app.terminate()
        let fresh = try launchApp()
        XCTAssertTrue(fresh.exists, "the app did not appear")
        // Every keyring read now takes a while, so the seal stays in flight
        // long enough to read its sheet.
        var state = try XCTUnwrap(readServerState(), "server state unreadable at the slow read")
        state["keyringReadDelayMs"] = 8000
        try writeServerState(state)
        createNote(fresh, text: "Slow seal")
        let lock = fresh.buttons["LockToolbar"]
        XCTAssertTrue(lock.waitForExistence(timeout: 10), "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
        lock.tap()
        let sheetPassword = fresh.secureTextFields["Password"]
        XCTAssertTrue(sheetPassword.waitForExistence(timeout: 10), "lock sheet did not appear\n\(fresh.debugDescription)")
        let cancel = fresh.buttons["Cancel"]
        XCTAssertTrue(cancel.isEnabled, "the sheet's Cancel is disabled before any seal runs")
        click(sheetPassword)
        sheetPassword.typeText(Self.password)
        click(lockSheetButton(fresh))
        // Cancel must still be up to count: a sheet that left reads the same
        // as a disabled button.
        let disabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == false"), object: cancel)
        XCTAssertEqual(
            XCTWaiter.wait(for: [disabled], timeout: 10), .completed,
            "the sheet's Cancel stayed enabled while the seal ran\n\(fresh.debugDescription)")
        // The seal lands and the sheet leaves by itself.
        let sheetGone = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: lockSheetButton(fresh))
        XCTAssertEqual(
            XCTWaiter.wait(for: [sheetGone], timeout: 60), .completed,
            "the sheet did not leave after the seal\n\(fresh.debugDescription)")
        XCTAssertTrue(showList(fresh), "list did not reappear")
        XCTAssertEqual(
            fresh.staticTexts.matching(NSPredicate(format: "label == %@", "Locked Note")).count, 1,
            "the note was not sealed\n\(fresh.debugDescription)")
    }

    /// Change Password rewraps every locked note under the new password and
    /// retires the old one: the locked note opens under the new password, and
    /// the old one is refused.
    func testChangePasswordRewrapsLockedNotesAndRetiresTheOldPassword() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()
        // A fresh process seals through the sheet, and the seal caches the
        // password for the session: the change form asks for the current
        // one all the same.
        let changed = try launchApp()
        XCTAssertTrue(changed.exists, "spawned app did not appear")
        let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
            createAndLockNote(changed, text: "Secret stash")
        XCTAssertTrue(lockToolbarShown, "Lock did not appear in the detail toolbar\(changed.debugDescription)")
        XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\(changed.debugDescription)")
        XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
        XCTAssertTrue(lockedRow.exists, "row did not show the locked state\(changed.debugDescription)")

        let settings = changed.buttons["Change Password"]
        XCTAssertTrue(
            settings.waitForExistence(timeout: 10),
            "Change Password did not appear in the list's toolbar\n\(changed.debugDescription)")
        settings.tap()
        let currentField = changed.secureTextFields["Current password"]
        XCTAssertTrue(
            currentField.waitForExistence(timeout: 10),
            "the change form did not ask for the current password on a session holding a verified one\n\(changed.debugDescription)"
        )
        click(currentField)
        currentField.typeText(Self.password)
        let newField = changed.secureTextFields["New password"]
        XCTAssertTrue(newField.waitForExistence(timeout: 5), "the change form has no new-password field")
        click(newField)
        newField.typeText("harbor window lamp")
        click(changed.buttons["ChangePasswordSubmit"])
        // Success dismisses the sheet; the KDFs (verify, rewrap, seal) keep
        // it up a while first.
        let changeGone = expectation(
            for: NSPredicate(format: "exists == 0"), evaluatedWith: changed.buttons["ChangePasswordSubmit"]
        )
        wait(for: [changeGone], timeout: 60)

        // The detail opens on its own: the change cached the new password,
        // and the store's blob only opens under it — the rewrap reached the
        // store.
        XCTAssertTrue(showList(changed), "list did not reappear")
        XCTAssertTrue(lockedRow.waitForExistence(timeout: 10), "row lost the locked state\n\(changed.debugDescription)")
        lockedRow.tap()
        let editor = waitForEditor(changed)
        XCTAssertTrue(
            editor.exists,
            "the note did not open under the new password: the rewrap never reached the store\n\(changed.debugDescription)"
        )

        // A fresh process holds no cached password: the old password must be
        // refused there.
        changed.terminate()
        let second = try launchApp()
        XCTAssertTrue(second.exists, "spawned app did not appear")
        let row = second.staticTexts["Locked Note"]
        XCTAssertTrue(
            row.waitForExistence(timeout: 30),
            "the locked note did not survive the relaunch\n\(second.debugDescription)"
        )
        row.tap()
        let prompt = second.secureTextFields["Password"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 10), "locked detail did not appear\n\(second.debugDescription)")
        click(prompt)
        prompt.typeText(Self.password)
        click(second.buttons["Unlock"])
        let refused = second.staticTexts["That password is incorrect. Try again."]
        XCTAssertTrue(
            refused.waitForExistence(timeout: 10),
            "the old password still opened the note\n\(second.debugDescription)"
        )

        // The server's keyring is on the new password as well: a seal typed
        // with the old one is refused there, and the new one seals. (This
        // process holds no verified password, so the seal asks.)
        XCTAssertTrue(showList(second), "list did not reappear")
        createNote(second, text: "Late stash")
        let lock = second.buttons["LockToolbar"]
        XCTAssertTrue(lock.waitForExistence(timeout: 10), "Lock did not appear in the detail toolbar\n\(second.debugDescription)")
        lock.tap()
        let sheetPassword = second.secureTextFields["Password"]
        XCTAssertTrue(sheetPassword.waitForExistence(timeout: 10), "lock sheet did not appear\n\(second.debugDescription)")
        click(sheetPassword)
        sheetPassword.typeText(Self.password)
        click(lockSheetButton(second))
        XCTAssertTrue(
            refused.waitForExistence(timeout: 30),
            "the old password still verifies against the server's keyring: the change left it there\n\(second.debugDescription)"
        )
        // The refusal cleared the field and took the focus back: the new
        // password types straight into it.
        click(sheetPassword)
        sheetPassword.typeText("harbor window lamp")
        click(lockSheetButton(second))
        let sealed = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: lockSheetButton(second))
        XCTAssertEqual(
            XCTWaiter.wait(for: [sealed], timeout: 60), .completed,
            "the new password did not seal the note: it was refused too\n\(second.debugDescription)")
        XCTAssertTrue(showList(second), "list did not reappear")
        XCTAssertEqual(
            second.staticTexts.matching(NSPredicate(format: "label == %@", "Locked Note")).count, 2,
            "the note sealed under the new password is not locked\n\(second.debugDescription)")
    }

    /// A keyring that does not parse stops the sync with its own sentence
    /// and keeps the Keychain item: the notes stay, the stale-key prompt
    /// never shows, and a relaunch finds the list again.
    func testAnUnreadableKeyringStopsSyncAndKeepsTheKeychainItem() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()

        var state = try XCTUnwrap(readServerState(), "server state unreadable at the keyring swap")
        state["keyringBlob"] = ServerKeyring.unreadable
        try writeServerState(state)

        let stopped = try launchApp()
        XCTAssertTrue(stopped.exists, "spawned app did not appear")
        let line = stopped.staticTexts.containing(
            NSPredicate(format: "label CONTAINS %@", "The server's password record is damaged.")
        ).firstMatch
        XCTAssertTrue(
            line.waitForExistence(timeout: 30),
            "the sync's sentence for an unreadable keyring never showed\n\(stopped.debugDescription)")
        XCTAssertFalse(
            stopped.staticTexts["Your password was changed on another device. Enter that password to continue."].exists,
            "an unreadable keyring was reported as a stale key\n\(stopped.debugDescription)")
        stopped.terminate()

        // With the item kept, the relaunch shows the notes; a deletion would
        // have routed it to the unlock screen.
        let relaunched = try launchApp()
        XCTAssertTrue(relaunched.exists, "spawned app did not appear")
        XCTAssertTrue(
            isListShown(relaunched, timeout: 30),
            "the relaunch did not show the list: the item was deleted for an unreadable keyring\n\(relaunched.debugDescription)")
        XCTAssertFalse(
            relaunched.secureTextFields["Password"].waitForExistence(timeout: 3),
            "the relaunch asked for a password\n\(relaunched.debugDescription)")
    }

    /// The keyring PUT refused (another device changed the password first,
    /// 409): the form says so, stays up, and the note is still locked.
    func testAChangePasswordAnotherDeviceBeatSaysSo() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()
        let fresh = try launchApp()
        XCTAssertTrue(fresh.exists, "spawned app did not appear")
        let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
            createAndLockNote(fresh, text: "Secret stash")
        XCTAssertTrue(lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
        XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")
        fresh.terminate()

        // The PUT is held once the change reaches it; meanwhile another
        // device's change moves the keyring's version, so the held PUT is
        // refused with 409 when it goes through.
        var state = try XCTUnwrap(readServerState(), "server state unreadable at the hold")
        state["holdKeyringPut"] = true
        try writeServerState(state)
        let changed = try launchApp()
        XCTAssertTrue(changed.exists, "spawned app did not appear")
        try submitChangePassword(changed, current: Self.password, new: "harbor window lamp")
        XCTAssertTrue(waitForKeyringPutHeld(timeout: 30), "the keyring PUT was never held")
        try releaseKeyringPut { state in
            state["keyringVersion"] = (state["keyringVersion"] as? Int ?? 0) + 1
        }

        let refused = changed.staticTexts[
            "Your password was changed on another device. Enter that password to continue."
        ]
        XCTAssertTrue(
            refused.waitForExistence(timeout: 30),
            "the refused PUT never said another device changed the password\n\(changed.debugDescription)")
        XCTAssertTrue(
            changed.buttons["ChangePasswordSubmit"].exists,
            "the form left after the refusal\n\(changed.debugDescription)")
        changed.terminate()
        let second = try launchApp()
        XCTAssertTrue(second.exists, "spawned app did not appear")
        XCTAssertTrue(
            second.staticTexts["Locked Note"].waitForExistence(timeout: 30),
            "the note did not stay locked after the refused change\n\(second.debugDescription)")
    }

    /// A locked note another device published while Change Password ran
    /// arrives through a sync before the commit: it is not lost, it is left
    /// on the password it was sealed with, and the form names it.
    func testALockedNoteArrivingDuringAChangeIsLeftAndNamed() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()
        let fresh = try launchApp()
        XCTAssertTrue(fresh.exists, "spawned app did not appear")
        let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
            createAndLockNote(fresh, text: "Secret stash")
        XCTAssertTrue(lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
        XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")
        let pushed = try XCTUnwrap(waitForServerPush(), "the locked note never reached the fake server")
        XCTAssertFalse(pushed.isEmpty, "the fake server holds no notes after the push")
        fresh.terminate()

        let changed = try launchApp()
        XCTAssertTrue(changed.exists, "spawned app did not appear")
        // The launch's sync runs first; a row added to the server before it
        // would arrive before the change, not during it.
        XCTAssertTrue(isListShown(changed, timeout: 30), "note list did not appear after the relaunch")
        sleep(2)

        // The server gains a locked note under another password, at a seq
        // past the cursor, and the PUT of the change will be held.
        var state = try XCTUnwrap(readServerState(), "server state unreadable at the hold")
        var notes = try XCTUnwrap(state["notes"] as? [String: [String: Any]], "server holds no notes")
        let nextSeq = (state["nextSeq"] as? Int ?? 0) + 1
        notes[Self.arrivingLockedNoteID] = [
            "version": 1, "seq": nextSeq, "deleted": false, "blob": Self.arrivingLockedNoteBlob,
            "updatedAt": Int(Date.now.timeIntervalSince1970 * 1000),
        ]
        state["notes"] = notes
        state["nextSeq"] = nextSeq
        state["holdKeyringPut"] = true
        try writeServerState(state)

        try submitChangePassword(changed, current: Self.password, new: "harbor window lamp")
        XCTAssertTrue(waitForKeyringPutHeld(timeout: 30), "the keyring PUT was never held")

        // Becoming active syncs: the pull lands the arriving row while the
        // PUT is held, after the change read its locked rows.
        XCUIDevice.shared.press(.home)
        let backgrounded = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in changed.state == .runningBackground }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [backgrounded], timeout: 10), .completed, "the home press left the app in front")
        changed.activate()
        sleep(3)
        try releaseKeyringPut { _ in }

        let named = changed.staticTexts.containing(
            NSPredicate(format: "label CONTAINS %@", "still opens with your old password")
        ).firstMatch
        XCTAssertTrue(
            named.waitForExistence(timeout: 30),
            "the arriving note was never named as left on the old password\n\(changed.debugDescription)")
        XCTAssertTrue(
            changed.buttons["ChangePasswordSubmit"].exists,
            "the form left as if nothing had been left\n\(changed.debugDescription)")
    }

    /// A second Lock press while the first seal runs does nothing: the
    /// button is disabled meanwhile, and no failure shows for a seal that
    /// succeeded.
    func testASecondLockPressDuringTheFirstIsIgnored() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()
        let fresh = try launchApp()
        XCTAssertTrue(fresh.exists, "spawned app did not appear")
        let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
            createAndLockNote(fresh, text: "First stash")
        XCTAssertTrue(lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
        XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")

        // Every keyring read now takes a while, so the next seal stays in
        // flight long enough for a second press.
        var state = try XCTUnwrap(readServerState(), "server state unreadable at the slow read")
        state["keyringReadDelayMs"] = 6000
        try writeServerState(state)
        createNote(fresh, text: "Second stash")
        let lock = fresh.buttons["LockToolbar"]
        XCTAssertTrue(lock.waitForExistence(timeout: 10), "Lock did not appear for the second note")
        lock.tap()

        let disabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == false"), object: lock)
        XCTAssertEqual(
            XCTWaiter.wait(for: [disabled], timeout: 10), .completed,
            "the Lock button stayed enabled while the press ran\n\(fresh.debugDescription)")
        // A press on the disabled button: nothing starts.
        if lock.isHittable {
            lock.tap()
        }
        // The seal lands: the toolbar's Lock leaves with the locked row, and
        // no failure line shows for it.
        let sealed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == 0"), object: lock)
        XCTAssertEqual(
            XCTWaiter.wait(for: [sealed], timeout: 60), .completed,
            "the second note did not seal under the session password\n\(fresh.debugDescription)")
        XCTAssertFalse(
            fresh.staticTexts["Notes couldn't lock the note. Try again."].exists,
            "a second press reported a failure for a seal that succeeded\n\(fresh.debugDescription)")
        XCTAssertTrue(showList(fresh), "list did not reappear")
        XCTAssertEqual(
            fresh.staticTexts.matching(NSPredicate(format: "label == %@", "Locked Note")).count, 2,
            "the second note did not seal under the session password\n\(fresh.debugDescription)")
    }

    /// A change of password made while the sealed note's prompt stood puts
    /// the verified password into the session: the row opens the note on its
    /// own afterwards, no prompt and not a blank pane.
    func testAChangeFromThePromptOpensTheSealedNoteAfterwards() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()
        let fresh = try launchApp()
        XCTAssertTrue(fresh.exists, "spawned app did not appear")
        let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
            createAndLockNote(fresh, text: "Secret stash")
        XCTAssertTrue(lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
        XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")
        fresh.terminate()

        // No verified password in this process: the sealed note's detail is
        // the prompt.
        let changed = try launchApp()
        XCTAssertTrue(changed.exists, "spawned app did not appear")
        let row = changed.staticTexts["Locked Note"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "the locked row did not survive the relaunch")
        row.tap()
        XCTAssertTrue(
            changed.secureTextFields["Password"].waitForExistence(timeout: 10),
            "the sealed note's detail did not prompt\n\(changed.debugDescription)")
        // Change Password has one entry point, the list's toolbar: back to
        // the list for it.
        XCTAssertTrue(showList(changed), "list did not reappear")
        try submitChangePassword(changed, current: Self.password, new: "harbor window lamp")
        let changeGone = expectation(
            for: NSPredicate(format: "exists == 0"), evaluatedWith: changed.buttons["ChangePasswordSubmit"])
        wait(for: [changeGone], timeout: 60)

        // The sheet left; the session holds the verified password, so the
        // row opens the note with no second prompt.
        row.tap()
        let editor = changed.textViews.firstMatch
        XCTAssertTrue(
            editor.waitForExistence(timeout: 30),
            "the sealed note did not open after the change made from its prompt\n\(changed.debugDescription)")
        XCTAssertFalse(
            changed.secureTextFields["Password"].exists,
            "the note still asked for the password after the change cached it\n\(changed.debugDescription)")
        let value = editor.value as? String ?? ""
        XCTAssertTrue(value.contains("Secret stash"), "the opened note is not the sealed one; editor value: \(value)")
    }
}
