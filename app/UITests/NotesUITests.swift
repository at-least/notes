import XCTest

/// PLAN.md stage 5 UI tests: first-device setup, create, edit, delete.
/// Hermetic: launch arguments swap the server for the app's in-process
/// FakeServerAPI and point the store and Keychain at a per-test temp
/// directory, so nothing touches notes.example.com or the real master key.
final class NotesUITests: XCTestCase {
    private static let password = "bridge lantern cactus"

    private var tempDirectory: URL!

    override func setUpWithError() throws {
        continueAfterFailure = false
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notes-uitest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        super.tearDown()
        // Keep the directory on failure: the fake server's file is the first
        // place to look when a relaunch test loses its data.
        if testRun?.failureCount == 0 {
            try? FileManager.default.removeItem(at: tempDirectory)
        } else {
            print("UITEST TEMP DIR KEPT: \(tempDirectory.path)")
        }
    }

    private func launchApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-uitest-fake-api",
            "-uitest-temp-store", tempDirectory.path,
        ]
        app.launch()
        return app
    }

    /// Password twice, recovery screen, "I Saved It", then the list. Every
    /// test starts here because the app has no data without the setup flow.
    private func setUpThroughSetupFlow() -> XCUIApplication {
        let app = launchApp()

        let firstPassword = app.secureTextFields.element(boundBy: 0)
        XCTAssertTrue(firstPassword.waitForExistence(timeout: 30), "setup screen did not appear\n\(app.debugDescription)")
        firstPassword.tap()
        firstPassword.typeText(Self.password)
        let secondPassword = app.secureTextFields.element(boundBy: 1)
        secondPassword.tap()
        secondPassword.typeText(Self.password)
        app.buttons["Continue"].tap()

        XCTAssertTrue(
            app.buttons["I Saved It"].waitForExistence(timeout: 30),
            "recovery code screen did not appear"
        )
        app.buttons["I Saved It"].tap()

        XCTAssertTrue(
            app.buttons["New Note"].waitForExistence(timeout: 30),
            "note list did not appear after setup"
        )
        return app
    }

    /// On iPhone the editor pushes over the list; on macOS both panes are
    /// always visible. Returns to the list where a list assertion can run.
    private func showList(_ app: XCUIApplication) {
        let back = app.buttons["BackButton"]
        if back.exists {
            back.tap()
        }
        XCTAssertTrue(app.buttons["New Note"].waitForExistence(timeout: 10), "list did not reappear")
    }

    private func createNote(_ app: XCUIApplication, text: String) -> XCUIElement {
        app.buttons["New Note"].tap()
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10), "editor did not appear")
        editor.tap()
        editor.typeText(text)
        return editor
    }

    private func openNote(_ app: XCUIApplication, titled title: String) -> XCUIElement {
        let row = app.staticTexts[title]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "row \(title) not in list\n\(app.debugDescription)")
        row.tap()
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10), "editor did not open")
        editor.tap()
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
        app.buttons["Delete"].tap()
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
