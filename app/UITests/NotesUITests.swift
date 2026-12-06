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
        // Kept on failure: the fake server's file shows what a relaunch test lost.
        if testRun?.failureCount == 0 {
            try? FileManager.default.removeItem(at: directory)
        } else {
            print("UITEST TEMP DIR KEPT: \(directory.path)")
        }
    }

    /// A leftover instance is adopted by the next XCUIApplication(bundleIdentifier:), with the wrong temp directory and server.
    private func terminateRunningApp() {
        #if os(macOS)
            for running in NSWorkspace.shared.runningApplications
            where running.bundleIdentifier == Self.bundleID {
                running.terminate()
            }
        #endif
    }

    private func launchApp() throws -> XCUIApplication {
        try launchApp(storeDirectory: XCTUnwrap(tempDirectory, "the test has no temp directory"))
    }

    private func launchApp(storeDirectory: URL, contentSize: String? = nil) throws -> XCUIApplication {
        #if os(macOS)
            try spawnProcess(storeDirectory: storeDirectory)
            let app = XCUIApplication(bundleIdentifier: Self.bundleID)
            guard app.waitForExistence(timeout: 30) else { return app }
            // The test runner holds the frontmost slot between tests, and synthesized events need activate() to take it.
            app.activate()
            sleep(2)  // the app's own activation and first paint
            return app
        #else
            let app = XCUIApplication()
            app.launchArguments = ["-uitest-temp-store", storeDirectory.path]
            if let contentSize {
                app.launchArguments += ["-UIPreferredContentSizeCategoryName", contentSize]
            }
            app.launch()
            return app
        #endif
    }

    #if os(macOS)
        /// The binary is exec'd: the XCUITest launch never attaches a window scene on this machine, and NSWorkspace
        /// openApplication drops configuration.arguments (measured 2026-11-25).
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

    /// macOS clicks: press(forDuration:) has a stricter foreground gate.
    private func click(_ element: XCUIElement) {
        #if os(macOS)
            element.click()
        #else
            element.tap()
        #endif
    }

    /// A narrow window hides New Note behind the toolbar's overflow popup (measured on a 900 pt window, macOS 27.2).
    private func isListShown(_ app: XCUIApplication, timeout: TimeInterval) -> Bool {
        if app.buttons["New Note"].waitForExistence(timeout: timeout) { return true }
        return app.popUpButtons["more toolbar items"].waitForExistence(timeout: 5)
    }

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

    private func showList(_ app: XCUIApplication) -> Bool {
        let back = app.navigationBars.buttons["Notes"]
        if back.exists {
            back.tap()
        }
        return isListShown(app, timeout: 10)
    }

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

    private enum ServerKeyring {
        static let unreadable = "AAAA"

        /// A readable keyring of another key, the only way to the stale-key route: an unreadable one stops the sync and
        /// keeps the Keychain item.
        static var anotherKey: String {
            let json =
                "{\"format\":1,\"keyID\":\"0123456789abcdef\",\"kdf\":\"pbkdf2-sha256\",\"iterations\":100,"
                + "\"wraps\":{\"password\":{\"salt\":\"AAAAAAAAAAAAAAAAAAAAAA==\","
                + "\"sealed\":\"\(Data(repeating: 0, count: 60).base64EncodedString())\"}}}"
            return Data(json.utf8).base64EncodedString()
        }
    }

    /// The acceptance suite's golden: a locked note sealed under another password.
    private static let arrivingLockedNoteID = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
    private static let arrivingLockedNoteBlob =
        "AqMW6iHldj5pgGqMexvGGiMACSfA7K8iMv6T81BheYXjTVg8sn/McsZIY5E84jsmEp4RriaXZuptR5hKt4iWFSxjomOXcjrqhnZZ02PfIvt1t78P37Nrm2ZnQNSvyqvYiamZ+XncXjGQo9WhwhlovlyvH9PuT6TBiwqlU7LBs6A=="

    private var keyringPutHeldMarkerURL: URL {
        get throws {
            try XCTUnwrap(tempDirectory, "the test has no temp directory")
                .appendingPathComponent("fake-server-keyring-put-held")
        }
    }

    private func waitForKeyringPutHeld(timeout: TimeInterval) -> Bool {
        guard let marker = try? keyringPutHeldMarkerURL else { return false }
        let held = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: marker.path) }, object: nil)
        return XCTWaiter.wait(for: [held], timeout: timeout) == .completed
    }

    private func releaseKeyringPut(_ change: (inout [String: Any]) -> Void) throws {
        var state = try XCTUnwrap(readServerState(), "server state unreadable at the release")
        change(&state)
        state["holdKeyringPut"] = false
        try writeServerState(state)
    }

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

    private func waitForServerPush() -> [String: [String: Any]]? {
        pollServerNotes(until: { !$0.isEmpty })
    }

    private func swipeToDelete(_ app: XCUIApplication, row: XCUIElement) -> Bool {
        row.swipeLeft()
        let swipeDelete = app.buttons["Delete"]
        let shown = swipeDelete.waitForExistence(timeout: 5)
        if shown {
            swipeDelete.tap()
        }
        return shown
    }

    private func deleteNoteAndWaitForTheTombstonePush(_ app: XCUIApplication, row: XCUIElement)
        -> (undoOffered: Bool, serverNotes: [String: [String: Any]]?)
    {
        XCTAssertTrue(swipeToDelete(app, row: row), "swipe Delete action did not appear")
        let undo = app.buttons["Undo"]
        let undoOffered = undo.waitForExistence(timeout: 5)
        let serverNotes = pollServerNotes(until: { notes in
            !notes.isEmpty && notes.values.allSatisfy { ($0["deleted"] as? Bool) == true }
        })
        return (undoOffered, serverNotes)
    }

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
        // The caret's place decides which line holds the typed text, so the row is matched by CONTAINS.
        let editedRow = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "whole milk")).firstMatch
        XCTAssertTrue(editedRow.waitForExistence(timeout: 10), "edited text did not appear in the list")

        // Pushed first: an unpushed note is hard deleted and leaves no tombstone for a broken list to show.
        let pushedNotes = try XCTUnwrap(waitForServerPush(), "the pushed note never reached the fake server")
        XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
        XCTAssertTrue(swipeToDelete(app, row: editedRow), "swipe Delete action did not appear")
        XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 5), "delete did not offer Undo")
        // 1.5 s is under the debounced sync's 2 s: once the sync removes the tombstone, a list that shows deleted
        // rows passes too.
        let rowGone = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: editedRow)
        wait(for: [rowGone], timeout: 1.5)
    }

    func testAnEditIsPushedAboutTwoSecondsAfterTheLastKeystroke() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
        let editor = waitForEditor(app)
        XCTAssertTrue(editor.exists, "editor did not appear")
        click(editor)
        editor.typeText("Debounced")

        // Read in process: an automation round trip would take the first sample too late to catch a push that did
        // not wait.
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
        #if os(iOS)
            XCTAssertGreaterThanOrEqual(undo.frame.height, 44, "Undo is too short a target to press in five seconds")
            XCTAssertGreaterThanOrEqual(undo.frame.width, 44, "Undo is too narrow a target to press in five seconds")
        #endif
        undo.tap()
        XCTAssertTrue(
            app.staticTexts["Undone"].waitForExistence(timeout: 10),
            "the deleted note did not come back after Undo\n\(app.debugDescription)"
        )
    }

    func testAnAbandonedNewNoteLeavesNoRow() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
        XCTAssertTrue(waitForEditor(app).exists, "editor did not appear")
        #if os(iOS)
            XCTAssertFalse(app.buttons["Change Password"].exists, "the note's toolbar offers Change Password")
        #endif
        XCTAssertTrue(showList(app), "list did not reappear")
        XCTAssertTrue(
            app.staticTexts["No Notes"].waitForExistence(timeout: 10),
            "the abandoned new note left a row\(app.debugDescription)")
        XCTAssertFalse(app.cells.firstMatch.exists, "the empty list is a row of itself\(app.debugDescription)")
    }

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

    /// The voice is a color only the screen shows: system red (255/59/48) keeps its channel distances where
    /// antialiasing blends it into either background, and the grays never do.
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

    #if os(iOS)
        func testAStandingSyncLineShowsUnderTheOpenNoteOnACompactWidth() throws {
            let (app, setupScreenShown) = try setUpThroughSetupFlow()
            XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
            XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
            createNote(app, text: "Plain note")
            XCTAssertTrue(showList(app), "list did not reappear")
            let pushedNotes = try XCTUnwrap(waitForServerPush(), "the pushed note never reached the fake server")
            XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
            let (relaunched, listLine) = try relaunchOntoAFailedSync(app)
            XCTAssertTrue(
                listLine.waitForExistence(timeout: 10),
                "the failed sync never showed the attention line\n\(relaunched.debugDescription)")
            let row = relaunched.staticTexts["Plain note"]
            XCTAssertTrue(row.waitForExistence(timeout: 10), "the note is not in the list\n\(relaunched.debugDescription)")
            row.tap()
            XCTAssertTrue(
                waitForEditor(relaunched).waitForExistence(timeout: 10),
                "the note did not open\n\(relaunched.debugDescription)")

            let line = relaunched.staticTexts["DetailAttentionLine"]
            XCTAssertTrue(
                line.waitForExistence(timeout: 10),
                "the failed sync's line does not stand under the open note\n\(relaunched.debugDescription)")
            XCTAssertTrue(line.isHittable, "the line under the open note is covered\n\(relaunched.debugDescription)")
            XCTAssertTrue(
                line.label.contains("couldn't be decrypted"), "the line under the open note says: \(line.label)")
            XCTAssertTrue(
                speaksInRed(line),
                "the failed sync's line under the open note is not red: only the error voice says the user must act")
        }
    #endif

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

    /// The relaunch is the only window: a user action would rebuild the list itself.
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

        createNote(app, text: "# Second note\n\nplain second body")
        previewButton.tap()
        XCTAssertTrue(showList(app), "list did not reappear")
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

    /// The toolbar's button is labelled "Lock Note", so the label "Lock" is the sheet's alone.
    private func lockSheetButton(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(
            NSPredicate(format: "label == %@", "Lock")
        ).firstMatch
    }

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
        // The dismiss is waited on through the sheet's button: the locked detail's own Password field keeps
        // sheetPassword's query alive.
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

    func testASealedLockedNoteDeletesBySwipeAsksForNoPasswordAndUndoBringsItsLockBack() throws {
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
        let gone = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: row)
        XCTAssertEqual(
            XCTWaiter.wait(for: [gone], timeout: 5), .completed,
            "the swipe did not delete the locked note the session has not open\n\(relaunched.debugDescription)")
        XCTAssertFalse(
            relaunched.secureTextFields["Password"].exists,
            "deleting a locked note asked for its password\n\(relaunched.debugDescription)")
        XCTAssertTrue(
            relaunched.staticTexts["Note deleted."].waitForExistence(timeout: 5),
            "the locked note's delete posted no undo offer\n\(relaunched.debugDescription)")
        let undo = relaunched.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "delete offered no Undo")
        undo.tap()
        XCTAssertTrue(
            row.waitForExistence(timeout: 10),
            "the deleted locked note did not come back after Undo\n\(relaunched.debugDescription)")
        XCTAssertFalse(
            relaunched.staticTexts["Secret stash"].exists,
            "the restored note lost its lock: its plaintext is in the row\n\(relaunched.debugDescription)")
    }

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

        // This session sealed the note, so selecting it again shows the just-sealed look: Unlock opens it.
        lockedRow.tap()
        click(fresh.buttons["Unlock"])
        let editor = waitForEditor(fresh)
        XCTAssertTrue(editor.exists, "editor did not appear")
        let value = editor.value as? String ?? ""
        XCTAssertTrue(
            value.contains("Secret stash"),
            "unlocked text not visible; editor value: \(value)"
        )

        click(editor)
        editor.typeText("\nedit after unlock")

        let lockToolbarButton = fresh.buttons["LockToolbar"]
        let sheetLockButton = lockSheetButton(fresh)
        lockToolbarButton.tap()
        let noSheet = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: sheetLockButton)
        wait(for: [noSheet], timeout: 3)
        XCTAssertTrue(showList(fresh), "list did not reappear")
        XCTAssertTrue(
            lockedRow.waitForExistence(timeout: 10), "row did not show the locked state after relock\n\(fresh.debugDescription)")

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
        let (reopenedEditor, reopenedDetailShown) = unlockThroughDetail(relaunched)
        XCTAssertTrue(reopenedDetailShown, "locked detail did not appear\n\(relaunched.debugDescription)")
        XCTAssertTrue(reopenedEditor.exists, "editor did not open after unlock")
        let resealedValue = reopenedEditor.value as? String ?? ""
        XCTAssertTrue(
            resealedValue.contains("edit after unlock"),
            "the edit did not survive the relock; editor value: \(resealedValue)"
        )
    }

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

    func testUnlockScreenRefusesAWrongPassword() throws {
        let refused = try unlockScreenRefusingAWrongPassword()
        XCTAssertEqual(
            refused.field.frame.minY, refused.fieldTop, accuracy: 1,
            "the refusal moved the field the typing goes back to")
    }

    #if os(iOS)
        /// UIKit reads the size from the launch argument.
        func testAnAccessibilitySizeKeepsTheUnlockFormsLinesWhenTheRefusalAppears() throws {
            let refused = try unlockScreenRefusingAWrongPassword(
                contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
            XCTAssertEqual(
                refused.prompt.frame.height, refused.promptHeight, accuracy: 1,
                "the refusal squeezed lines out of the prompt")
            XCTAssertTrue(refused.field.isHittable, "the field is not on screen above the keyboard after the refusal")
        }
    #endif

    /// The form is taller than the room over the keyboard at an accessibility size, so the screen scrolls it.
    private func unlockScreenRefusingAWrongPassword(contentSize: String? = nil) throws
        -> (field: XCUIElement, fieldTop: CGFloat, prompt: XCUIElement, promptHeight: CGFloat)
    {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()

        var state = try XCTUnwrap(readServerState(), "server state unreadable at the keyring swap")
        state["keyringBlob"] = ServerKeyring.anotherKey
        try writeServerState(state)

        let relaunched = try launchApp(storeDirectory: try XCTUnwrap(tempDirectory), contentSize: contentSize)
        XCTAssertTrue(relaunched.exists, "spawned app did not appear")
        let passwordField = relaunched.secureTextFields["Password"]
        XCTAssertTrue(
            passwordField.waitForExistence(timeout: 30),
            "the app did not reach the unlock screen\(relaunched.debugDescription)")
        let prompt = relaunched.staticTexts["Your password was changed on another device. Enter that password to continue."]
        let promptHeight = prompt.frame.height
        click(passwordField)
        passwordField.typeText("wrong password")
        let fieldTop = passwordField.frame.minY
        click(relaunched.buttons["Unlock"])
        let refused = relaunched.staticTexts["That password is incorrect. Try again."]
        XCTAssertTrue(
            refused.waitForExistence(timeout: 30),
            "the wrong password was never refused on the unlock screen\(relaunched.debugDescription)")
        return (passwordField, fieldTop, prompt, promptHeight)
    }

    func testASecondDeviceUnlocksWithTheFirstOnesPasswordAndKeepsTheKey() throws {
        let (first, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(first.debugDescription)")
        XCTAssertTrue(isListShown(first, timeout: 30), "note list did not appear after setup")
        createNote(first, text: "Shared note")
        XCTAssertTrue(showList(first), "list did not reappear")
        let pushedNotes = try XCTUnwrap(waitForServerPush(), "the pushed note never reached the fake server")
        XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
        first.terminate()

        // The directory's name is the Keychain service's suffix: the UUID keeps the second device's item this test's alone.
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

        // Without the deletion the list lives only until the sync tears it down, less than the ~3 s the automation
        // session takes to its first snapshot (measured 2026-12-02): the stale-key prompt tells the two launches apart.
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
            // The list is waited back first: a negative wait on a snapshot taken before it reappeared passes with no sync.
            XCTAssertTrue(isListShown(app, timeout: 10), "the list did not come back on return")
            let rowGone = expectation(
                for: NSPredicate(format: "exists == 0"), evaluatedWith: row)
            XCTAssertEqual(
                XCTWaiter.wait(for: [rowGone], timeout: 10), .completed,
                "the note another device deleted stayed in the list: becoming active did not sync")
        }
    #endif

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

    func testLockWithATypoSealsNothing() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()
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

    func testSecondLockUsesTheSessionPassword() throws {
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

    func testTheLockSheetsCancelIsDisabledWhileTheSealRuns() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()
        let fresh = try launchApp()
        XCTAssertTrue(fresh.exists, "the app did not appear")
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
        // exists is checked too: a sheet that left reads the same as a disabled button.
        let disabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == false"), object: cancel)
        XCTAssertEqual(
            XCTWaiter.wait(for: [disabled], timeout: 10), .completed,
            "the sheet's Cancel stayed enabled while the seal ran\n\(fresh.debugDescription)")
        let sheetGone = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: lockSheetButton(fresh))
        XCTAssertEqual(
            XCTWaiter.wait(for: [sheetGone], timeout: 60), .completed,
            "the sheet did not leave after the seal\n\(fresh.debugDescription)")
        XCTAssertTrue(showList(fresh), "list did not reappear")
        XCTAssertEqual(
            fresh.staticTexts.matching(NSPredicate(format: "label == %@", "Locked Note")).count, 1,
            "the note was not sealed\n\(fresh.debugDescription)")
    }

    #if os(iOS)
        func testTheLockSheetsSwipeDownIsDisabledWhileTheSealRuns() throws {
            let (app, setupScreenShown) = try setUpThroughSetupFlow()
            XCTAssertTrue(setupScreenShown, "setup screen did not appear\(app.debugDescription)")
            XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
            app.terminate()
            let fresh = try launchApp()
            XCTAssertTrue(fresh.exists, "the app did not appear")
            var state = try XCTUnwrap(readServerState(), "server state unreadable at the slow read")
            state["keyringReadDelayMs"] = 8000
            try writeServerState(state)
            createNote(fresh, text: "Slow seal")
            let lock = fresh.buttons["LockToolbar"]
            XCTAssertTrue(
                lock.waitForExistence(timeout: 10), "Lock did not appear in the detail toolbar\(fresh.debugDescription)")
            lock.tap()
            let sheetPassword = fresh.secureTextFields["Password"]
            XCTAssertTrue(sheetPassword.waitForExistence(timeout: 10), "lock sheet did not appear\(fresh.debugDescription)")
            click(sheetPassword)
            sheetPassword.typeText(Self.password)
            click(lockSheetButton(fresh))
            let cancel = fresh.buttons["Cancel"]
            // The seal's start is read off the sheet's own state, not off a wait after the press.
            let running = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == true AND enabled == false"), object: cancel)
            XCTAssertEqual(
                XCTWaiter.wait(for: [running], timeout: 10), .completed,
                "the sheet never showed the seal running\(fresh.debugDescription)")

            // The drag starts on the sheet's bar, above the form: a swipe inside the form is the form's own scroll.
            let onTheBar = cancel.coordinate(withNormalizedOffset: CGVector(dx: 2, dy: 0.5))
            let below = fresh.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9))
            onTheBar.press(forDuration: 0.1, thenDragTo: below)
            // The dismissal animates for about half a second: the sheet is read back once it would have left.
            sleep(2)
            XCTAssertTrue(sheetPassword.exists, "the swipe-down closed the sheet while the seal ran\(fresh.debugDescription)")
            XCTAssertTrue(cancel.exists && !cancel.isEnabled, "the sheet was read back after the seal, not during it")
            let sheetGone = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: lockSheetButton(fresh))
            XCTAssertEqual(
                XCTWaiter.wait(for: [sheetGone], timeout: 60), .completed,
                "the sheet did not leave after the seal\(fresh.debugDescription)")
            XCTAssertTrue(showList(fresh), "list did not reappear")
            XCTAssertEqual(
                fresh.staticTexts.matching(NSPredicate(format: "label == %@", "Locked Note")).count, 1,
                "the note was not sealed\(fresh.debugDescription)")
        }
    #endif

    func testChangePasswordRewrapsLockedNotesAndRetiresTheOldPassword() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()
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
        // Three KDFs (verify, rewrap, seal) keep the sheet up a while.
        let changeGone = expectation(
            for: NSPredicate(format: "exists == 0"), evaluatedWith: changed.buttons["ChangePasswordSubmit"]
        )
        wait(for: [changeGone], timeout: 60)

        XCTAssertTrue(showList(changed), "list did not reappear")
        XCTAssertTrue(lockedRow.waitForExistence(timeout: 10), "row lost the locked state\n\(changed.debugDescription)")
        // This session sealed the note, so selecting it again shows the just-sealed look: Unlock opens it.
        lockedRow.tap()
        click(changed.buttons["Unlock"])
        let editor = waitForEditor(changed)
        XCTAssertTrue(
            editor.exists,
            "the note did not open under the new password: the rewrap never reached the store\n\(changed.debugDescription)"
        )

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

        let relaunched = try launchApp()
        XCTAssertTrue(relaunched.exists, "spawned app did not appear")
        XCTAssertTrue(
            isListShown(relaunched, timeout: 30),
            "the relaunch did not show the list: the item was deleted for an unreadable keyring\n\(relaunched.debugDescription)")
        XCTAssertFalse(
            relaunched.secureTextFields["Password"].waitForExistence(timeout: 3),
            "the relaunch asked for a password\n\(relaunched.debugDescription)")
    }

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
        // The launch's sync is waited out: a row added before it would arrive before the change, not during it.
        XCTAssertTrue(isListShown(changed, timeout: 30), "note list did not appear after the relaunch")
        sleep(2)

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

        // Becoming active is the sync that lands the row while the PUT is held.
        XCUIDevice.shared.press(.home)
        let backgrounded = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in changed.state == .runningBackground }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [backgrounded], timeout: 10), .completed, "the home press left the app in front")
        changed.activate()
        sleep(3)
        try releaseKeyringPut { _ in }

        let named = changed.staticTexts.containing(
            NSPredicate(format: "label CONTAINS %@", "still has the password it was locked with")
        ).firstMatch
        XCTAssertTrue(
            named.waitForExistence(timeout: 30),
            "the arriving note was never named as left on the password it was locked with\n\(changed.debugDescription)")
        let formGone = expectation(
            for: NSPredicate(format: "exists == 0"), evaluatedWith: changed.buttons["ChangePasswordSubmit"]
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [formGone], timeout: 10), .completed,
            "the form stayed up over a change that finished\n\(changed.debugDescription)")
        #if os(iOS)
            // The sheet's dismissal animates over the row.
            sleep(1)
            XCTAssertTrue(named.isHittable, "the left note's sentence is not on screen\n\(changed.debugDescription)")
            XCTAssertTrue(
                speaksInRed(named),
                "the left note's sentence is not red: it waits for the user to move the note\n\(changed.debugDescription)")
        #endif
    }

    #if os(iOS)
        func testALeftLockedNoteAsksForThePasswordItWasLockedWithAndTheSessionKeepsItsOwn() throws {
            let (first, setupScreenShown) = try setUpThroughSetupFlow()
            XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(first.debugDescription)")
            XCTAssertTrue(isListShown(first, timeout: 30), "note list did not appear after setup")
            first.terminate()

            // One device locks a note under the setup password; its row is read back for the other device's server.
            let locker = try launchApp()
            XCTAssertTrue(locker.exists, "spawned app did not appear")
            let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
                createAndLockNote(locker, text: "Secret stash")
            XCTAssertTrue(lockToolbarShown, "Lock did not appear in the detail toolbar\n\(locker.debugDescription)")
            XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(locker.debugDescription)")
            XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
            XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(locker.debugDescription)")
            let lockerNotes = try XCTUnwrap(waitForServerPush(), "the locked note never reached the fake server")
            let locked = try XCTUnwrap(
                lockerNotes.first { $0.value["deleted"] as? Bool == false }, "the server holds no living note")
            locker.terminate()

            // The directory's name is the Keychain service's suffix, so the second device holds a key of its own. Its
            // server starts without the locked note, which reaches it after that device changed the password.
            let secondDirectory = try XCTUnwrap(tempDirectory, "the test has no temp directory")
                .appendingPathComponent("second-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: secondDirectory, withIntermediateDirectories: true)
            let secondStateURL = secondDirectory.appendingPathComponent("fake-server.json")
            var secondState = try XCTUnwrap(readServerState(), "server state unreadable at the copy")
            secondState["notes"] = [String: [String: Any]]()
            try JSONSerialization.data(withJSONObject: secondState).write(to: secondStateURL, options: .atomic)

            let second = try launchApp(storeDirectory: secondDirectory)
            XCTAssertTrue(second.exists, "the second device did not appear")
            let unlockField = second.secureTextFields["Password"]
            XCTAssertTrue(
                unlockField.waitForExistence(timeout: 30),
                "the second device did not reach the unlock screen\n\(second.debugDescription)")
            click(unlockField)
            unlockField.typeText(Self.password)
            click(second.buttons["Unlock"])
            XCTAssertTrue(
                isListShown(second, timeout: 30),
                "the second device did not reach its notes\n\(second.debugDescription)")
            try submitChangePassword(second, current: Self.password, new: "harbor window lamp")
            let formGone = expectation(
                for: NSPredicate(format: "exists == 0"), evaluatedWith: second.buttons["ChangePasswordSubmit"]
            )
            XCTAssertEqual(XCTWaiter.wait(for: [formGone], timeout: 60), .completed, "the form stayed up")

            // Becoming active is the sync that pulls the note, now locked with a password that is neither the current
            // one nor the last. The state is read again: the change moved the server's keyring on.
            secondState = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(contentsOf: secondStateURL)) as? [String: Any],
                "the second device's server state is unreadable after the change")
            var notes = try XCTUnwrap(secondState["notes"] as? [String: [String: Any]], "the second server holds no notes")
            let nextSeq = (secondState["nextSeq"] as? Int ?? 0) + 1
            var row = locked.value
            row["seq"] = nextSeq
            notes[locked.key] = row
            secondState["notes"] = notes
            secondState["nextSeq"] = nextSeq
            try JSONSerialization.data(withJSONObject: secondState).write(to: secondStateURL, options: .atomic)
            XCUIDevice.shared.press(.home)
            let backgrounded = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in second.state == .runningBackground }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [backgrounded], timeout: 10), .completed, "the home press left the app in front")
            second.activate()

            let leftRow = second.staticTexts["Locked Note"].firstMatch
            XCTAssertTrue(
                leftRow.waitForExistence(timeout: 30),
                "the note locked under the old password never reached the second device\n\(second.debugDescription)")
            leftRow.tap()
            let asked = second.staticTexts[
                "This note wasn't locked with your current password. Enter the password it was locked with."
            ]
            XCTAssertTrue(
                asked.waitForExistence(timeout: 30),
                "the note did not say it was locked with another password\n\(second.debugDescription)")
            let prompt = second.secureTextFields["Password"]
            XCTAssertTrue(prompt.waitForExistence(timeout: 10), "the sentence asked for a password and no field took it")
            click(prompt)
            prompt.typeText(Self.password)
            click(second.buttons["Unlock"])
            let editor = second.textViews.firstMatch
            XCTAssertTrue(
                editor.waitForExistence(timeout: 30),
                "the password the note was locked with did not open it\n\(second.debugDescription)")
            let value = editor.value as? String ?? ""
            XCTAssertTrue(value.contains("Secret stash"), "the opened note is not the left one; editor value: \(value)")

            // The password that opened one note did not become the session's: the next lock seals with no sheet.
            XCTAssertTrue(showList(second), "list did not reappear")
            createNote(second, text: "Late stash")
            let lock = second.buttons["LockToolbar"]
            XCTAssertTrue(lock.waitForExistence(timeout: 10), "Lock did not appear over the new note")
            lock.tap()
            let sealed = expectation(for: NSPredicate(format: "exists == 0"), evaluatedWith: lock)
            XCTAssertEqual(
                XCTWaiter.wait(for: [sealed], timeout: 30), .completed,
                "the press did not seal the note with the session's password\n\(second.debugDescription)")
            XCTAssertFalse(
                prompt.exists,
                "the press asked for a password: the note's own stood in for the session's\n\(second.debugDescription)")
        }

    #endif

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

        var state = try XCTUnwrap(readServerState(), "server state unreadable at the slow read")
        state["keyringReadDelayMs"] = 6000
        try writeServerState(state)
        createNote(fresh, text: "Second stash")
        let lock = fresh.buttons["LockToolbar"]
        XCTAssertTrue(lock.waitForExistence(timeout: 10), "Lock did not appear for the second note")
        lock.tap()

        // exists is read too: the button leaves when the seal ends, and gone reads like disabled.
        let disabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == false"), object: lock)
        XCTAssertEqual(
            XCTWaiter.wait(for: [disabled], timeout: 10), .completed,
            "the Lock button stayed enabled while the press ran\n\(fresh.debugDescription)")
        if lock.isHittable {
            lock.tap()
        }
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

    /// New Note takes a press during a seal, and the note it opens takes no keystroke until the seal ends.
    func testASealInFlightHoldsTheEditorOfANoteOpenedDuringIt() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
        app.terminate()
        let fresh = try launchApp()
        XCTAssertTrue(fresh.exists, "the app did not appear")
        // The typed password of one seal is the session's: a press on a later note then runs with no sheet.
        let (_, lockToolbarShown, lockSheetShown, lockSheetButtonShown) = createAndLockNote(fresh, text: "First stash")
        XCTAssertTrue(lockToolbarShown, "Lock did not appear in the detail toolbar\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\(fresh.debugDescription)")
        XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")

        var state = try XCTUnwrap(readServerState(), "server state unreadable at the slow read")
        state["keyringReadDelayMs"] = 12000
        try writeServerState(state)
        createNote(fresh, text: "Pressed now")
        let lock = fresh.buttons["LockToolbar"]
        XCTAssertTrue(lock.waitForExistence(timeout: 10), "Lock did not appear for the note\(fresh.debugDescription)")
        lock.tap()
        let pressed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == false"), object: lock)
        XCTAssertEqual(
            XCTWaiter.wait(for: [pressed], timeout: 10), .completed,
            "the Lock button stayed enabled while the press ran\(fresh.debugDescription)")
        XCTAssertFalse(
            fresh.secureTextFields["Password"].exists,
            "the press asked for a password: its sheet, not a seal, holds the button\(fresh.debugDescription)")
        XCTAssertTrue(tapNewNote(fresh), "New Note is nowhere: neither the toolbar nor its overflow")

        let editor = fresh.textViews.firstMatch
        let held = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == false"), object: editor)
        XCTAssertEqual(
            XCTWaiter.wait(for: [held], timeout: 5), .completed,
            "the note opened during the seal takes keystrokes\(fresh.debugDescription)")
        // A disabled editor reads no value: the enabled one is read first, so the pressed note's must not pass.
        let released = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                editor.exists && editor.isEnabled && (editor.value as? String ?? "").isEmpty
            },
            object: editor)
        XCTAssertEqual(
            XCTWaiter.wait(for: [released], timeout: 60), .completed,
            "once the seal ended, no empty note with its editor back was open: New Note opened none, or the editor "
                + "stayed held\(fresh.debugDescription)")
        XCTAssertTrue(showList(fresh), "list did not reappear")
        XCTAssertEqual(
            fresh.staticTexts.matching(NSPredicate(format: "label == %@", "Locked Note")).count, 2,
            "the pressed note did not seal\(fresh.debugDescription)")
    }

    /// The session's password was verified at setup.
    ///
    /// No sync runs between the keyring's swap and the press: a note not yet edited schedules none, and a sync
    /// would take the screen to unlock before the press.
    func testARefusedLockPressOpensTheSheetAndSaysThePasswordChangedOnAnotherDevice() throws {
        let (app, setupScreenShown) = try setUpThroughSetupFlow()
        XCTAssertTrue(setupScreenShown, "setup screen did not appear\(app.debugDescription)")
        XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")

        var state = try XCTUnwrap(readServerState(), "server state unreadable at the keyring swap")
        state["keyringBlob"] = ServerKeyring.anotherKey
        try writeServerState(state)

        XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
        XCTAssertTrue(waitForEditor(app).exists, "editor did not appear")
        let lock = app.buttons["LockToolbar"]
        XCTAssertTrue(
            lock.waitForExistence(timeout: 10), "Lock did not appear in the detail toolbar\(app.debugDescription)")
        lock.tap()

        let sheetPassword = app.secureTextFields["Password"]
        XCTAssertTrue(
            sheetPassword.waitForExistence(timeout: 10),
            "the refused press opened no lock sheet\(app.debugDescription)")
        let sentence = app.staticTexts[
            "Your password was changed on another device. Enter that password to continue."
        ]
        XCTAssertTrue(
            sentence.waitForExistence(timeout: 10),
            "the sheet the refused press opened does not say the password changed on another device"
                + "\(app.debugDescription)")
        XCTAssertTrue(app.buttons["Cancel"].isEnabled, "the sheet of a refused press can no longer be left")
        click(app.buttons["Cancel"])
        XCTAssertTrue(showList(app), "list did not reappear")
        XCTAssertEqual(
            app.staticTexts.matching(NSPredicate(format: "label == %@", "Locked Note")).count, 0,
            "the refused press sealed the note\(app.debugDescription)")
    }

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

        let changed = try launchApp()
        XCTAssertTrue(changed.exists, "spawned app did not appear")
        let row = changed.staticTexts["Locked Note"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "the locked row did not survive the relaunch")
        row.tap()
        XCTAssertTrue(
            changed.secureTextFields["Password"].waitForExistence(timeout: 10),
            "the sealed note's detail did not prompt\n\(changed.debugDescription)")
        XCTAssertTrue(showList(changed), "list did not reappear")
        try submitChangePassword(changed, current: Self.password, new: "harbor window lamp")
        let changeGone = expectation(
            for: NSPredicate(format: "exists == 0"), evaluatedWith: changed.buttons["ChangePasswordSubmit"])
        wait(for: [changeGone], timeout: 60)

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

    #if os(iOS)
        func testAFailedOpenOfTheSessionsPasswordOffersItsRetryUnderTheSentence() throws {
            let (app, setupScreenShown) = try setUpThroughSetupFlow()
            XCTAssertTrue(setupScreenShown, "setup screen did not appear\(app.debugDescription)")
            XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
            app.terminate()
            let fresh = try launchApp()
            XCTAssertTrue(fresh.exists, "spawned app did not appear")
            let (_, lockToolbarShown, lockSheetShown, lockSheetButtonShown) = createAndLockNote(fresh, text: "Secret stash")
            XCTAssertTrue(lockToolbarShown, "Lock did not appear in the detail toolbar\(fresh.debugDescription)")
            XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\(fresh.debugDescription)")
            XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")

            // A note locked under another password reaches this device from the server, an hour older than the one
            // just locked: it is the list's second row.
            var state = try XCTUnwrap(readServerState(), "server state unreadable at the arriving note")
            var notes = try XCTUnwrap(state["notes"] as? [String: [String: Any]], "server holds no notes")
            let nextSeq = (state["nextSeq"] as? Int ?? 0) + 1
            notes[Self.arrivingLockedNoteID] = [
                "version": 1, "seq": nextSeq, "deleted": false, "blob": Self.arrivingLockedNoteBlob,
                "updatedAt": Int(Date.now.timeIntervalSince1970 * 1000) - 3_600_000,
            ]
            state["notes"] = notes
            state["nextSeq"] = nextSeq
            try writeServerState(state)
            XCUIDevice.shared.press(.home)
            let backgrounded = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in fresh.state == .runningBackground }, object: nil)
            XCTAssertEqual(
                XCTWaiter.wait(for: [backgrounded], timeout: 10), .completed, "the home press left the app in front")
            fresh.activate()
            let lockedRows = fresh.staticTexts.matching(NSPredicate(format: "label == %@", "Locked Note"))
            let arrived = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == 2"), object: lockedRows)
            XCTAssertEqual(
                XCTWaiter.wait(for: [arrived], timeout: 30), .completed,
                "the note locked under another password never reached this device\(fresh.debugDescription)")

            // The server's keyring no longer parses, so the refused open can say only what is wrong with it.
            var damaged = try XCTUnwrap(readServerState(), "server state unreadable at the keyring swap")
            let keyring = damaged["keyringBlob"]
            damaged["keyringBlob"] = ServerKeyring.unreadable
            try writeServerState(damaged)
            lockedRows.element(boundBy: 1).tap()
            let sentence = fresh.staticTexts[
                "The server's password record is damaged. "
                    + "Notes can't sync, lock, unlock or change a password until it is repaired."
            ]
            XCTAssertTrue(
                sentence.waitForExistence(timeout: 30),
                "the refused open never said what is wrong with the keyring\(fresh.debugDescription)")
            let retry = fresh.buttons["Unlock"]
            XCTAssertTrue(
                retry.waitForExistence(timeout: 5),
                "a failed open of the session's password offers no way to try it again\(fresh.debugDescription)")
            XCTAssertTrue(retry.isHittable, "the retry is covered\(fresh.debugDescription)")
            XCTAssertGreaterThanOrEqual(
                retry.frame.minY, sentence.frame.maxY, "the retry does not stand under the sentence")

            var repaired = damaged
            repaired["keyringBlob"] = keyring
            try writeServerState(repaired)
            retry.tap()
            let asked = fresh.staticTexts[
                "This note wasn't locked with your current password. Enter the password it was locked with."
            ]
            XCTAssertTrue(
                asked.waitForExistence(timeout: 30),
                "the retry under the sentence did not open the note again\(fresh.debugDescription)")
            XCTAssertTrue(
                fresh.secureTextFields["Password"].waitForExistence(timeout: 5),
                "the retried open asked for a password and no field took it\(fresh.debugDescription)")
        }
    #endif
}
