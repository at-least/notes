import XCTest

@MainActor
final class NotesUITests: XCTestCase {
  private static let password = "bridge lantern cactus"
  private static let bundleID = "com.newlix.notesapp"

  private var tempDirectory: URL?
  /// Whether a delete's Undo ends by itself, after 20 s and not the person's five. Else it stays, as a slow
  /// machine would press too late. Set before the test's first launch.
  private var undoOfferEnds = false
  /// Settings of the system's for this test's launches alone, each a name and its value: the Mac's own are the person's.
  private var systemSettings: [String: String] = [:]

  private func launchArguments(storeDirectory: URL, passwordSetUp: Bool) -> [String] {
    ["-uitest-temp-store", storeDirectory.path]
      + (undoOfferEnds ? ["-uitest-undo-offer-ends"] : [])
      + (passwordSetUp ? ["-uitest-password-set-up", Self.password] : [])
      + systemSettings.flatMap { ["-\($0.key)", $0.value] }
  }

  // The asynchronous setUp and tearDown are this class's own to isolate on the main actor, as its tests are.
  override func setUp() async throws {
    continueAfterFailure = false
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("notes-uitest-\(UUID().uuidString)", isDirectory: true)
    tempDirectory = directory
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  override func tearDown() async throws {
    terminateRunningApp()
    let directory = try XCTUnwrap(tempDirectory, "the test never created its temp directory")
    let attached = Result {
      if testRun?.failureCount != 0 { try attachFiles(in: directory) }
    }
    try FileManager.default.removeItem(at: directory)
    try attached.get()
  }

  /// The files a failed test leaves, kept in the run's result bundle: the fake server's shows what a relaunch test lost.
  private func attachFiles(in directory: URL) throws {
    for name in try FileManager.default.subpathsOfDirectory(atPath: directory.path) {
      let file = directory.appendingPathComponent(name)
      guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
        continue
      }
      let attachment = XCTAttachment(data: try Data(contentsOf: file))
      attachment.name = name
      attachment.lifetime = .keepAlways
      add(attachment)
    }
  }

  /// On macOS a leftover instance is adopted by the next XCUIApplication(bundleIdentifier:), with the wrong temp
  /// directory and server. XCTest ends it: the test runner's sandbox refuses NSRunningApplication.terminate().
  private func terminateRunningApp() {
    let app = XCUIApplication()
    if app.state != .notRunning { app.terminate() }
  }

  private func launchApp() throws -> XCUIApplication {
    try launchApp(storeDirectory: XCTUnwrap(tempDirectory, "the test has no temp directory"))
  }

  private func launchApp(
    storeDirectory: URL, contentSize: String? = nil, passwordSetUp: Bool = false
  ) throws -> XCUIApplication {
    #if os(macOS)
      try spawnProcess(storeDirectory: storeDirectory, passwordSetUp: passwordSetUp)
      let app = XCUIApplication(bundleIdentifier: Self.bundleID)
      // activate() starts an app that has died, which without the flag opens the person's store; and by the bundle id
      // it may be an installed Release build, which reads no flag, so a dead one is refused below
      app.launchArguments = launchArguments(
        storeDirectory: storeDirectory, passwordSetUp: passwordSetUp)
      guard app.appears(within: 30) else { return app }
      guard app.state != .notRunning else {
        throw NSError(
          domain: "NotesUITests", code: 2,
          userInfo: [
            NSLocalizedDescriptionKey:
              "the spawned Notes ended before the test could activate it: read its crash report in "
              + "~/Library/Logs/DiagnosticReports"
          ])
      }
      // The test runner holds the frontmost slot between tests, and synthesized events need activate() to take it.
      app.activate()
      sleep(2)  // the app's own activation and first paint
      return app
    #else
      let app = XCUIApplication()
      app.launchArguments = launchArguments(
        storeDirectory: storeDirectory, passwordSetUp: passwordSetUp)
      if let contentSize {
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", contentSize]
      }
      app.launch()
      return app
    #endif
  }

  #if os(macOS)
    /// The binary is exec'd, which gives the app the test runner's sandbox, and with it the runner's container, where the
    /// store's folder is: an app XCTest launches has its window, but is refused that folder (macOS 27.2, measured
    /// 2026-12-22), and NSWorkspace openApplication drops configuration.arguments (measured 2026-11-25).
    private func spawnProcess(storeDirectory: URL, passwordSetUp: Bool) throws {
      terminateRunningApp()
      XCTAssertTrue(
        comesTrue(within: 5) {
          !NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == Self.bundleID }
        }, "the app of an earlier launch is still running")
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
      appProcess.arguments = launchArguments(
        storeDirectory: storeDirectory, passwordSetUp: passwordSetUp)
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

  /// The launch after the one that set the password up, which the app goes through by itself
  /// (app/Notes/UITestPasswordSetUp.swift): the session holds no password, so the first Lock asks for one. Not for a
  /// test about the setup screen, what a setup leaves, or a key the device forgets or keeps, nor for one whose session
  /// must hold the password from its start: those begin with setUpThroughSetupFlow().
  private func launchWithPasswordSetUp() throws -> XCUIApplication {
    let directory = try XCTUnwrap(tempDirectory, "the test has no temp directory")
    let app = try launchApp(storeDirectory: directory, passwordSetUp: true)
    let isShown = isListShown(app, timeout: 30)
    // written by the app's openModel(), which has no other way to tell a test
    let why = try? String(
      contentsOf: directory.appendingPathComponent("password-set-up-failed.txt"), encoding: .utf8)
    XCTAssertTrue(
      isShown,
      "the list did not appear over a password set up: \(why ?? "the app gave no reason")\n\(app.debugDescription)"
    )
    return app
  }

  private func setUpThroughSetupFlow() throws -> (app: XCUIApplication, setupScreenShown: Bool) {
    let app = try launchApp()
    XCTAssertTrue(app.exists, "spawned app did not appear")
    let passwordField = app.secureTextFields.element(boundBy: 0)
    let setupScreenShown = passwordField.appears(within: 30)
    if setupScreenShown {
      click(passwordField)
      passwordField.typeText(Self.password)
      click(app.buttons["Create Password"])
    }
    return (app, setupScreenShown)
  }

  /// Waits until the element can be pressed, as a press on one that still slides in is lost. One out of the screen never
  /// comes to it: the press then goes on, and XCTest scrolls there.
  ///
  /// macOS clicks: press(forDuration:) has a stricter foreground gate.
  private func click(_ element: XCUIElement) {
    _ = comesTrue(within: 5) { element.exists && element.isHittable }
    #if os(macOS)
      element.click()
    #else
      element.tap()
    #endif
  }

  /// A narrow window hides New Note behind the toolbar's overflow popup (measured on a 900 pt window, macOS 27.2).
  private func isListShown(_ app: XCUIApplication, timeout: TimeInterval) -> Bool {
    if app.buttons["New Note"].appears(within: timeout) { return true }
    return app.popUpButtons["more toolbar items"].appears(within: 30)
  }

  private func tapNewNote(_ app: XCUIApplication) -> Bool {
    let newNote = app.buttons["New Note"]
    if newNote.appears(within: 30) {
      click(newNote)
      return true
    }
    let more = app.popUpButtons["more toolbar items"]
    let overflowShown = more.appears(within: 30)
    if overflowShown {
      click(more)
      let item = app.menuItems["New Note"]
      let itemShown = item.appears(within: 30)
      if itemShown {
        click(item)
      }
      return itemShown
    }
    return false
  }

  private func showList(_ app: XCUIApplication) -> Bool {
    #if os(iOS)
      // New Note is in an open note's toolbar too; Change Password is in the list's alone.
      let list = app.buttons["Change Password"]
      let back = app.navigationBars.buttons["Notes"]
      // While a note slides in or out the list's toolbar is there beside it.
      func onlyTheListShows() -> Bool {
        list.exists && !back.exists && !app.textViews.firstMatch.exists
          && !app.secureTextFields.firstMatch.exists
      }
      _ = comesTrue(within: 30) { (back.exists && !list.exists) || onlyTheListShows() }
      if back.exists {
        click(back)
      }
      return comesTrue(within: 30) { onlyTheListShows() }
    #else
      return isListShown(app, timeout: 30)
    #endif
  }

  private func waitForEditor(_ app: XCUIApplication) -> XCUIElement {
    let editor = app.textViews.firstMatch
    _ = editor.appears(within: 30)
    return editor
  }

  private func createNote(_ app: XCUIApplication, text: String) {
    let editor = openEmptyNote(app)
    click(editor)
    editor.typeText(text)
  }

  /// A note open before the press has an editor too, so the new note's is told by its having no text.
  private func openEmptyNote(_ app: XCUIApplication) -> XCUIElement {
    XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
    let editor = app.textViews.firstMatch
    XCTAssertTrue(
      comesTrue(within: 30) { isEmptyEditor(editor) },
      "New Note opened no empty editor\n\(app.debugDescription)")
    return editor
  }

  #if os(iOS)
    private func pressHome(_ app: XCUIApplication) {
      XCUIDevice.shared.press(.home)
      XCTAssertTrue(
        comesTrue(within: 30) { app.state == .runningBackground },
        "the home press left the app in front")
    }

    /// Returns once the window stands in its place: the system grows it out of the app's icon, and a tap on what it
    /// shows meanwhile lands beside it.
    private func bringToFront(_ app: XCUIApplication) {
      app.activate()
      let window = app.windows.firstMatch
      XCTAssertTrue(
        comesTrue(within: 30) { window.exists && window.frame.origin == .zero },
        "the app did not come back to the front\n\(app.debugDescription)")
    }
  #endif

  private var serverStateFileURL: URL {
    get throws {
      try XCTUnwrap(tempDirectory, "the test has no temp directory").appendingPathComponent(
        "fake-server.json")
    }
  }

  private func readServerState() throws -> [String: Any]? {
    let data = try Data(contentsOf: serverStateFileURL)
    return try JSONSerialization.jsonObject(with: data) as? [String: Any]
  }

  private func writeServerState(_ state: [String: Any]) throws {
    try JSONSerialization.data(withJSONObject: state).write(
      to: serverStateFileURL, options: .atomic)
  }

  private enum ServerKeyring {
    static let unreadable = "AAAA"

    /// The keyring that `blob` is, once another device changed its password to one that no test knows: of the same key,
    /// as a keyring of another key is another account's.
    static func withAnotherPassword(_ blob: Any?) throws -> String {
      let data = try XCTUnwrap(
        (blob as? String).flatMap { Data(base64Encoded: $0) }, "the server holds no keyring")
      var keyring = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      keyring["sealed"] = Data(repeating: 0, count: 60).base64EncodedString()
      return try JSONSerialization.data(withJSONObject: keyring).base64EncodedString()
    }

    /// The keyring of an account of its own, whose password no test knows.
    static func ofAnotherAccount(_ blob: Any?) throws -> String {
      let data = try XCTUnwrap(
        Data(base64Encoded: withAnotherPassword(blob)), "the keyring is no base64")
      var keyring = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      keyring["keyID"] = "0000000000000000"
      return try JSONSerialization.data(withJSONObject: keyring).base64EncodedString()
    }
  }

  /// The acceptance suite's golden of a locked note's bytes on a device, sealed under another password: the fake server
  /// seals them under the app's master key as they arrive.
  private static let arrivingLockedNoteID = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
  private static let arrivingLockedNoteBytes =
    "AyIFZjVmeKi75Im5C2SITN8ACSfAirLg/fqe9SRuaumlnQDMxK4Y/C51hdyRz9cPMLRsCvZId/Zb9czvqZDM+HGldHCn9rxRGb0ragryBi19T/fnpkgSMoUjYc5yXkDyWKVsA2EVhMepbvPtjru5WGIVrAgJ7IsCrovC/3cybsU="

  private static let arrivingLockedNotePassword = "fixture password 12"
  private static let arrivingLockedNoteText = "locked fixture text"

  /// Another device's lock of a note this one does not hold, which the server's changes feed carries to it with the next
  /// pull; answers the seq its row takes there, as long as the app saves nothing before.
  @discardableResult
  private func addLockedNote(bytes: String, updatedAt: Int) throws -> Int {
    var state = try XCTUnwrap(readServerState(), "server state unreadable at the arriving note")
    state["locks"] = [Self.arrivingLockedNoteID: ["bytes": bytes, "updatedAt": updatedAt]]
    try writeServerState(state)
    return (state["lastSeq"] as? Int ?? 0) + 1
  }

  /// `row` as another device's save of it leaves it, but for what that save put in.
  private func savedOnceMore(_ row: [String: Any], seq: Int) -> [String: Any] {
    var row = row
    let number = (row["saveNumber"] as? Int ?? 0) + 1
    row["saveNumber"] = number
    row["versions"] = ["e1": number]
    row["seq"] = seq
    return row
  }

  /// A call the fake server keeps waiting until the test releases it.
  private enum Hold: String {
    case read = "holdKeyringRead"
    case put = "holdKeyringPut"
    /// The read of `changes` behind a first page of one row.
    case secondPage = "holdSecondPage"

    var markerName: String {
      switch self {
      case .read: "fake-server-keyring-read-held"
      case .put: "fake-server-keyring-put-held"
      case .secondPage: "fake-server-second-page-held"
      }
    }
  }

  private func tempFileURL(_ name: String) throws -> URL {
    try XCTUnwrap(tempDirectory, "the test has no temp directory").appendingPathComponent(name)
  }

  private func hold(_ hold: Hold) throws {
    var state = try XCTUnwrap(readServerState(), "server state unreadable at the hold")
    state[hold.rawValue] = true
    try writeServerState(state)
  }

  private func waitUntilHeld(_ hold: Hold, timeout: TimeInterval) -> Bool {
    guard let marker = try? tempFileURL(hold.markerName) else { return false }
    return comesTrue(within: timeout) { FileManager.default.fileExists(atPath: marker.path) }
  }

  private func release(_ hold: Hold, _ change: (inout [String: Any]) -> Void = { _ in })
    throws
  {
    var state = try XCTUnwrap(readServerState(), "server state unreadable at the release")
    change(&state)
    state[hold.rawValue] = false
    try writeServerState(state)
  }

  /// Waits until the fake server's changes feed has served the app every row through `seq`.
  private func waitUntilServed(through seq: Int, timeout: TimeInterval) -> Bool {
    guard let marker = try? tempFileURL("fake-server-changes-served") else { return false }
    return comesTrue(within: timeout) {
      guard let data = try? Data(contentsOf: marker),
        let next = Int(String(decoding: data, as: UTF8.self))
      else { return false }
      return next >= seq
    }
  }

  private func submitChangePassword(_ app: XCUIApplication, current: String, new: String) throws {
    #if os(macOS)
      app.typeKey(",", modifierFlags: .command)
    #else
      let changePasswordButton = app.buttons["Change Password"]
      XCTAssertTrue(
        changePasswordButton.appears(within: 30),
        "Change Password did not appear in the list's toolbar\n\(app.debugDescription)")
      click(changePasswordButton)
    #endif
    let currentField = app.secureTextFields["Current password"]
    XCTAssertTrue(
      currentField.appears(within: 30),
      "the change form did not ask for the current password\n\(app.debugDescription)")
    click(currentField)
    currentField.typeText(current)
    let newField = app.secureTextFields["New password"]
    XCTAssertTrue(
      newField.appears(within: 30), "the change form has no new-password field")
    click(newField)
    newField.typeText(new)
    click(app.buttons["ChangePasswordSubmit"])
  }

  private func pollServerNotes(until met: ([String: [String: Any]]) -> Bool)
    -> [String: [String: Any]]?
  {
    guard let fileURL = try? serverStateFileURL else { return nil }
    var notes: [String: [String: Any]]?
    _ = comesTrue(within: 30) {
      guard
        let data = try? Data(contentsOf: fileURL),
        let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let read = state["notes"] as? [String: [String: Any]]
      else { return false }
      notes = read
      return met(read)
    }
    return notes
  }

  private func waitForServerPush() -> [String: [String: Any]]? {
    pollServerNotes(until: { !$0.isEmpty })
  }

  /// The push of a note's lock: the text typed before it may have been pushed already.
  private func waitForTheLocksPush() -> [String: [String: Any]]? {
    let notes = pollServerNotes(until: { $0.values.contains(where: isLocked) })
    return notes?.values.contains(where: isLocked) == true ? notes : nil
  }

  /// A locked note's blob on the server begins with its format's number (NotesCrypto, LockedNote.swift).
  private func isLocked(_ serverNote: [String: Any]) -> Bool {
    (serverNote["blob"] as? String).flatMap { Data(base64Encoded: $0) }?.first == 2
  }

  /// A push later than the one that left `earlier`.
  private func waitForAPush(after earlier: [String: [String: Any]]) -> Bool {
    func saves(_ notes: [String: [String: Any]], _ id: String) -> Int {
      notes[id]?["saveNumber"] as? Int ?? 0
    }
    func isLater(_ notes: [String: [String: Any]]) -> Bool {
      notes.keys.contains { saves(notes, $0) > saves(earlier, $0) }
    }
    return pollServerNotes(until: isLater).map(isLater) == true
  }

  #if os(macOS)
    /// macOS gives a text's words as its value and leaves its label empty.
    private static let wordsKey = "value"
  #else
    private static let wordsKey = "label"
  #endif

  private func shownTextElement(_ app: XCUIApplication, containing words: String) -> XCUIElement {
    app.staticTexts.containing(NSPredicate(format: "%K CONTAINS %@", Self.wordsKey, words))
      .firstMatch
  }

  /// A text of a row in the list. On macOS the open note stands beside the list and may show the same text.
  private func rowTextElement(_ app: XCUIApplication, _ words: String) -> XCUIElement {
    app.cells.staticTexts[words]
  }

  /// Whether the list offered the row's delete, which is then pressed: the swipe's on iOS; the File menu's on macOS, as
  /// XCTest's swipe and scroll there bring out no swipe action (macOS 27.2, measured 2026-12-22).
  private func deleteInTheList(_ app: XCUIApplication, row: XCUIElement) -> Bool {
    #if os(macOS)
      click(row)
      click(app.menuBars.menuBarItems["File"])
      let delete = app.menuBars.menuItems["Delete Note"]
      let offered = comesTrue(within: 30) { delete.exists && delete.isEnabled }
    #else
      row.swipeLeft()
      let delete = app.buttons["Delete"]
      let offered = delete.appears(within: 30)
    #endif
    if offered {
      click(delete)
    }
    return offered
  }

  private func deleteNoteAndWaitForTheTombstonePush(_ app: XCUIApplication, row: XCUIElement)
    -> (undoOffered: Bool, serverNotes: [String: [String: Any]]?)
  {
    XCTAssertTrue(deleteInTheList(app, row: row), "the list offered no Delete for the row")
    let undo = app.buttons["Undo"]
    let undoOffered = undo.appears(within: 30)
    let serverNotes = pollServerNotes(until: { notes in
      !notes.isEmpty && notes.values.allSatisfy { ($0["deleted"] as? Bool) == true }
    })
    return (undoOffered, serverNotes)
  }

  private func openNote(_ app: XCUIApplication, titled title: String) -> (
    editor: XCUIElement, rowShown: Bool
  ) {
    let row = rowTextElement(app, title)
    let rowShown = row.appears(within: 30)
    if rowShown {
      click(row)
      let editor = app.textViews.firstMatch
      _ = editor.appears(within: 30)
      click(editor)
      return (editor, rowShown)
    }
    return (app.textViews.firstMatch, rowShown)
  }

  /// iOS shows it by its keyboard. macOS has none to show: there the note is typed into, and its text read back.
  private func newNoteTakesTypingWithNoPress(_ app: XCUIApplication) -> Bool {
    #if os(macOS)
      let editor = app.textViews.firstMatch
      guard comesTrue(within: 30, { isEmptyEditor(editor) }) else { return false }
      app.typeText("typed at once")
      return settledEditorText(editor, expected: "typed at once") == "typed at once"
    #else
      return app.keyboards.firstMatch.appears(within: 30)
    #endif
  }

  func testNewNoteFocusesTheEditor() throws {
    let app = try launchWithPasswordSetUp()
    XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
    XCTAssertTrue(
      newNoteTakesTypingWithNoPress(app),
      "New Note did not give its editor the keyboard\n\(app.debugDescription)")
  }

  /// The one test that goes from the setup screens on into ordinary use in one session, so it is not for
  /// launchWithPasswordSetUp().
  func testCreateEditDeleteNote() throws {
    let (app, setupScreenShown) = try setUpThroughSetupFlow()
    XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
    XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
    #if os(iOS)
      XCTAssertTrue(
        app.keyboards.firstMatch.leaves(within: 30),
        "the setup's keyboard stayed over the list\n\(app.debugDescription)")
    #endif

    createNote(app, text: "Bananas")
    XCTAssertTrue(showList(app), "list did not reappear")
    XCTAssertTrue(
      app.staticTexts["Bananas"].appears(within: 30), "new note did not appear in the list")
    let created = try XCTUnwrap(
      waitForServerPush(), "the new note never reached the fake server")

    let (editor, rowShown) = openNote(app, titled: "Bananas")
    XCTAssertTrue(rowShown, "row Bananas not in list\n\(app.debugDescription)")
    XCTAssertTrue(editor.exists, "editor did not open")
    editor.typeText("\nwhole milk")
    XCTAssertTrue(showList(app), "list did not reappear")
    // The caret's place decides which line holds the typed text, so the row is matched by CONTAINS.
    let editedRow = shownTextElement(app, containing: "whole milk")
    XCTAssertTrue(editedRow.appears(within: 30), "edited text did not appear in the list")

    // Pushed first: an unpushed note is hard deleted and leaves no tombstone for a broken list to show.
    XCTAssertTrue(waitForAPush(after: created), "the edit never reached the fake server")
    // The sync stays held at its keyring read: once it removed the tombstone, a list that shows deleted rows
    // would pass too.
    try hold(.read)
    XCTAssertTrue(deleteInTheList(app, row: editedRow), "the list offered no Delete for the row")
    XCTAssertTrue(app.buttons["Undo"].appears(within: 30), "delete did not offer Undo")
    XCTAssertTrue(editedRow.leaves(within: 30), "the deleted note stayed in the list")
  }

  func testAnEditIsPushedAboutTwoSecondsAfterTheLastKeystroke() throws {
    let app = try launchWithPasswordSetUp()
    XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
    let editor = waitForEditor(app)
    XCTAssertTrue(editor.exists, "editor did not appear")
    click(editor)
    // The server stamps a row as it takes it, so the wait is read from its stamp and not from when the test looked.
    // One key, timed from before it is typed: a slow machine only lengthens what is measured.
    let beforeTheKey = Date()
    editor.typeText("D")
    let pushed = try XCTUnwrap(
      waitForServerPush()?.values.first, "the typed note never reached the fake server")
    XCTAssertEqual(pushed["saveNumber"] as? Int, 1, "the stamp read is a later push's")
    let stamp = try XCTUnwrap(pushed["updatedAt"] as? Int, "the pushed row has no stamp")
    let waited = Double(stamp) / 1_000 - beforeTheKey.timeIntervalSince1970
    XCTAssertGreaterThanOrEqual(
      waited, 2,
      "the keystroke was pushed \(waited) s after it: the push did not wait for the typing to end")
  }

  func testAnUndoOfferNobodyPressesExpires() throws {
    undoOfferEnds = true
    let app = try launchWithPasswordSetUp()
    createNote(app, text: "Ephemeral")
    XCTAssertTrue(showList(app), "list did not reappear")
    let pushedNotes = try XCTUnwrap(
      waitForServerPush(), "the pushed note never reached the fake server")
    XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
    let deleted = deleteNoteAndWaitForTheTombstonePush(app, row: app.staticTexts["Ephemeral"])
    XCTAssertTrue(deleted.undoOffered, "delete did not offer Undo")
    let serverNotes = try XCTUnwrap(
      deleted.serverNotes, "the tombstone never reached the fake server")
    XCTAssertTrue(
      serverNotes.values.allSatisfy { ($0["deleted"] as? Bool) == true },
      "the fake server notes are not all deleted")
    XCTAssertTrue(app.buttons["Undo"].leaves(within: 30), "the Undo nobody pressed stayed")
  }

  func testUndoRestoresTheDeletedNote() throws {
    let app = try launchWithPasswordSetUp()
    createNote(app, text: "Undone")
    XCTAssertTrue(showList(app), "list did not reappear")
    let pushedNotes = try XCTUnwrap(
      waitForServerPush(), "the pushed note never reached the fake server")
    XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
    let deleted = deleteNoteAndWaitForTheTombstonePush(app, row: app.staticTexts["Undone"])
    XCTAssertTrue(deleted.undoOffered, "delete did not offer Undo")
    let serverNotes = try XCTUnwrap(
      deleted.serverNotes, "the tombstone never reached the fake server")
    XCTAssertTrue(
      serverNotes.values.allSatisfy { ($0["deleted"] as? Bool) == true },
      "the fake server notes are not all deleted")
    let undo = app.buttons["Undo"]
    XCTAssertTrue(undo.appears(within: 30), "delete did not offer Undo")
    #if os(iOS)
      XCTAssertGreaterThanOrEqual(
        undo.frame.height, 44, "Undo is too short a target to press in five seconds")
      XCTAssertGreaterThanOrEqual(
        undo.frame.width, 44, "Undo is too narrow a target to press in five seconds")
    #endif
    click(undo)
    XCTAssertTrue(
      app.staticTexts["Undone"].appears(within: 30),
      "the deleted note did not come back after Undo\n\(app.debugDescription)"
    )
  }

  func testAnAbandonedNewNoteLeavesNoRow() throws {
    let app = try launchWithPasswordSetUp()
    #if os(macOS)
      XCTAssertTrue(
        app.staticTexts["No Notes"].appears(within: 30),
        "the list holds a note before one is made\n\(app.debugDescription)")
      XCTAssertFalse(
        app.cells.firstMatch.exists, "the empty list is a row of itself\n\(app.debugDescription)")
      let kept = createNoteToLeaveFor(app)
      _ = openEmptyNote(app)
      let abandoned = rowTextElement(app, "New Note")
      XCTAssertTrue(
        abandoned.appears(within: 30), "the open new note has no row\n\(app.debugDescription)")
      click(kept)
      XCTAssertTrue(
        abandoned.leaves(within: 30), "the abandoned new note left a row\n\(app.debugDescription)")
    #else
      XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
      XCTAssertTrue(waitForEditor(app).exists, "editor did not appear")
      XCTAssertTrue(
        app.buttons["Change Password"].leaves(within: 30),
        "the note's toolbar offers Change Password")
      XCTAssertTrue(showList(app), "list did not reappear")
      XCTAssertTrue(
        app.staticTexts["No Notes"].appears(within: 30),
        "the abandoned new note left a row\(app.debugDescription)")
      XCTAssertTrue(
        app.cells.firstMatch.leaves(within: 30),
        "the empty list is a row of itself\(app.debugDescription)")
    #endif
  }

  #if os(macOS)
    /// Another note's row: the list stands beside the open note there, which is left by choosing another.
    private func createNoteToLeaveFor(_ app: XCUIApplication) -> XCUIElement {
      createNote(app, text: "Kept")
      let row = rowTextElement(app, "Kept")
      XCTAssertTrue(
        row.appears(within: 30), "the note to leave for has no row\n\(app.debugDescription)")
      return row
    }
  #endif

  func testANewNotePressAfterAnAbandonedOneFocusesTheEditor() throws {
    let app = try launchWithPasswordSetUp()
    #if os(macOS)
      let kept = createNoteToLeaveFor(app)
      _ = openEmptyNote(app)
      click(kept)
    #else
      XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
      XCTAssertTrue(waitForEditor(app).exists, "editor did not appear")
      XCTAssertTrue(showList(app), "list did not reappear")
      XCTAssertTrue(
        app.keyboards.firstMatch.leaves(within: 30), "a keyboard from before New Note stays up")
    #endif
    XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
    XCTAssertTrue(
      newNoteTakesTypingWithNoPress(app),
      "the second New Note did not give its editor the keyboard\n\(app.debugDescription)")
    #if os(iOS)
      XCTAssertTrue(showList(app), "list did not reappear")
      XCTAssertTrue(
        app.staticTexts["No Notes"].appears(within: 30),
        "an abandoned empty note left a row\(app.debugDescription)")
    #endif
  }

  #if os(iOS)
    /// A note another device emptied opens with no focus: it is no new note of this one.
    func testNewNoteOverTheEmptyOpenNoteFocusesItsEditor() throws {
      let app = try launchWithPasswordSetUp()
      createNote(app, text: "Emptied elsewhere")
      XCTAssertTrue(showList(app), "list did not reappear")
      let pushedNotes = try XCTUnwrap(
        waitForServerPush(), "the pushed note never reached the fake server")
      pressHome(app)
      var state = try XCTUnwrap(readServerState(), "server state unreadable at the edit")
      state["edits"] = [try XCTUnwrap(pushedNotes.keys.first, "no note id on the server"): ""]
      try writeServerState(state)
      bringToFront(app)

      let row = app.staticTexts["New Note"]
      XCTAssertTrue(
        row.appears(within: 30),
        "the emptied note's row never arrived\(app.debugDescription)")
      click(row)
      XCTAssertTrue(waitForEditor(app).exists, "the emptied note opened no editor")
      XCTAssertFalse(
        app.keyboards.firstMatch.appears(within: 2),
        "the emptied note opened focused\(app.debugDescription)")

      XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
      XCTAssertTrue(
        app.keyboards.firstMatch.appears(within: 30),
        "New Note over the empty open note left its editor unfocused\(app.debugDescription)")
    }
  #endif

  func testSearchFiltersNotes() throws {
    let app = try launchWithPasswordSetUp()
    createNote(app, text: "apple pie recipe")
    XCTAssertTrue(showList(app), "list did not reappear")
    createNote(app, text: "banana bread recipe")
    XCTAssertTrue(showList(app), "list did not reappear")

    let searchField = app.searchFields.firstMatch
    XCTAssertTrue(
      searchField.appears(within: 30),
      "search field did not appear\n\(app.debugDescription)")
    click(searchField)
    searchField.typeText("apple")

    XCTAssertTrue(
      app.staticTexts["banana bread recipe"].leaves(within: 30),
      "a note without the word searched for stayed in the list")
    XCTAssertTrue(
      app.staticTexts["apple pie recipe"].exists, "the matching note left the list")
  }

  func testAFailedSyncShowsTheAttentionLineInRed() throws {
    let app = try launchWithPasswordSetUp()
    createNote(app, text: "Plain note")
    XCTAssertTrue(showList(app), "list did not reappear")
    let pushedNotes = try XCTUnwrap(
      waitForServerPush(), "the pushed note never reached the fake server")
    XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
    let (relaunched, attention) = try relaunchOntoAFailedSync(app)
    XCTAssertTrue(
      attention.exists,
      "the failed sync never showed the attention line\n\(relaunched.debugDescription)")
    #if os(iOS)
      let row = relaunched.staticTexts["Plain note"]
      XCTAssertTrue(
        row.appears(within: 30),
        "the note is not in the list\n\(relaunched.debugDescription)")
      XCTAssertFalse(
        speaksInRed(row), "the row's title reads red: the color check cannot tell the voices apart")
      XCTAssertTrue(
        comesTrue(within: 30) { speaksInRed(attention) },
        "the failed sync's line is not red: only the error voice says the user must act")
    #endif
  }

  /// The voice is a color only the screen shows: system red (255/59/48) keeps its channel distances where
  /// antialiasing blends it into either background, and the grays never do.
  private func speaksInRed(_ element: XCUIElement) -> Bool {
    guard let (_, pixels) = rgba(element.screenshot()) else { return false }
    for pixel in stride(from: 0, to: pixels.count, by: 4) {
      let red = Int(pixels[pixel])
      let green = Int(pixels[pixel + 1])
      let blue = Int(pixels[pixel + 2])
      if red >= 200 && green <= 140 && blue <= 140 { return true }
    }
    return false
  }

  /// Two pictures of one button differ in ink.
  ///
  /// More than 20 pixels apart by over 60 in a channel: a glyph swap moves hundreds, the same glyph drawn twice none.
  private func inkDiffers(_ first: XCUIScreenshot, _ second: XCUIScreenshot) -> Bool {
    guard let one = rgba(first), let two = rgba(second) else { return true }
    guard one.width == two.width, one.pixels.count == two.pixels.count else { return true }
    var differing = 0
    for pixel in stride(from: 0, to: one.pixels.count, by: 4) {
      let apart =
        (0..<3).map { abs(Int(one.pixels[pixel + $0]) - Int(two.pixels[pixel + $0])) }.max() ?? 0
      if apart > 60 { differing += 1 }
    }
    return differing > 20
  }

  private func rgba(_ shot: XCUIScreenshot) -> (width: Int, pixels: [UInt8])? {
    #if os(macOS)
      // The image is asked for its bitmap with no context: CoreGraphics makes one for the call.
      let image = unsafe shot.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    #else
      let image = shot.image.cgImage
    #endif
    guard let picture = image else { return nil }
    var pixels = [UInt8](repeating: 0, count: picture.width * picture.height * 4)
    // The context draws into `pixels`, which outlives it: the context is made, used and released inside the call.
    let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
      guard let base = bytes.baseAddress else { return false }
      guard
        let context = unsafe CGContext(
          data: base, width: picture.width, height: picture.height,
          bitsPerComponent: 8,
          bytesPerRow: picture.width * 4, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return false }
      context.draw(picture, in: CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
      return true
    }
    return drawn ? (picture.width, pixels) : nil
  }

  private func relaunchOntoAFailedSync(_ app: XCUIApplication) throws
    -> (relaunched: XCUIApplication, attention: XCUIElement)
  {
    var state = try XCTUnwrap(readServerState())
    var notes = try XCTUnwrap(state["notes"] as? [String: [String: Any]], "server holds no notes")
    let id = try XCTUnwrap(notes.keys.first, "no note id on the server")
    let nextSeq = (state["lastSeq"] as? Int ?? 0) + 1
    var row = savedOnceMore(
      try XCTUnwrap(notes[id], "the server state lost the note row"), seq: nextSeq)
    row["blob"] = "AAAA"
    notes[id] = row
    state["notes"] = notes
    state["lastSeq"] = nextSeq
    try writeServerState(state)

    app.terminate()
    let relaunched = try launchApp()
    XCTAssertTrue(relaunched.exists, "spawned app did not appear")
    let attention = shownTextElement(relaunched, containing: "couldn't be decrypted")
    _ = attention.appears(within: 30)
    return (relaunched, attention)
  }

  #if os(iOS)
    func testAStandingSyncLineShowsUnderTheOpenNoteOnACompactWidth() throws {
      let app = try launchWithPasswordSetUp()
      createNote(app, text: "Plain note")
      XCTAssertTrue(showList(app), "list did not reappear")
      let pushedNotes = try XCTUnwrap(
        waitForServerPush(), "the pushed note never reached the fake server")
      XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
      let (relaunched, listLine) = try relaunchOntoAFailedSync(app)
      XCTAssertTrue(
        listLine.appears(within: 30),
        "the failed sync never showed the attention line\n\(relaunched.debugDescription)")
      let row = relaunched.staticTexts["Plain note"]
      XCTAssertTrue(
        row.appears(within: 30),
        "the note is not in the list\n\(relaunched.debugDescription)")
      click(row)
      XCTAssertTrue(
        waitForEditor(relaunched).exists,
        "the note did not open\n\(relaunched.debugDescription)")

      let line = relaunched.staticTexts["DetailAttentionLine"]
      XCTAssertTrue(
        line.appears(within: 30),
        "the failed sync's line does not stand under the open note\n\(relaunched.debugDescription)")
      XCTAssertTrue(
        comesTrue(within: 30) { line.isHittable },
        "the line under the open note is covered\n\(relaunched.debugDescription)")
      XCTAssertTrue(
        line.label.contains("couldn't be decrypted"),
        "the line under the open note says: \(line.label)")
      XCTAssertTrue(
        comesTrue(within: 30) { speaksInRed(line) },
        "the failed sync's line under the open note is not red: only the error voice says the user must act"
      )
    }
  #endif

  func testAStandingSyncMessageKeepsTheUndoOffer() throws {
    let app = try launchWithPasswordSetUp()
    createNote(app, text: "Plain note")
    XCTAssertTrue(showList(app), "list did not reappear")
    let pushedNotes = try XCTUnwrap(
      waitForServerPush(), "the pushed note never reached the fake server")
    XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
    let (relaunched, attention) = try relaunchOntoAFailedSync(app)
    XCTAssertTrue(
      attention.exists,
      "the failed sync never showed the attention line\n\(relaunched.debugDescription)")

    let row = relaunched.staticTexts["Plain note"]
    XCTAssertTrue(
      row.appears(within: 30),
      "the note is not in the list\n\(relaunched.debugDescription)")
    XCTAssertTrue(deleteInTheList(relaunched, row: row), "the list offered no Delete for the row")
    let undo = relaunched.buttons["Undo"]
    XCTAssertTrue(
      undo.appears(within: 30), "no Undo offer beside the standing sync message")
    XCTAssertTrue(attention.exists, "the delete's offer replaced the sync's message")
    XCTAssertTrue(row.leaves(within: 30), "the deleted note stayed in the list")
    click(undo)
    XCTAssertTrue(
      row.appears(within: 30),
      "the Undo beside the sync message did not bring the note back\n\(relaunched.debugDescription)"
    )
  }

  func testRelaunchKeepsNotes() throws {
    let (app, setupScreenShown) = try setUpThroughSetupFlow()
    XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
    XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
    createNote(app, text: "Persisted note")
    XCTAssertTrue(showList(app), "list did not reappear")
    XCTAssertTrue(
      app.staticTexts["Persisted note"].appears(within: 30),
      "the persisted note did not appear in the list")

    app.terminate()
    let relaunched = try launchApp()
    XCTAssertTrue(relaunched.exists, "spawned app did not appear")
    XCTAssertTrue(
      relaunched.staticTexts["Persisted note"].appears(within: 30),
      "the note did not survive a relaunch\n\(relaunched.debugDescription)"
    )
  }

  /// The relaunch is the only window: a user action would rebuild the list itself.
  func testPulledNoteAppearsInTheList() throws {
    let app = try launchWithPasswordSetUp()
    createNote(app, text: "Resurrected")
    XCTAssertTrue(showList(app), "list did not reappear")
    let pushedNotes = try XCTUnwrap(
      waitForServerPush(), "the pushed note never reached the fake server")
    XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
    let captured = try readServerState()
    let capturedNotes = try XCTUnwrap(
      captured?["notes"] as? [String: [String: Any]], "no server notes after the push"
    )

    let deleted = deleteNoteAndWaitForTheTombstonePush(app, row: app.staticTexts["Resurrected"])
    XCTAssertTrue(deleted.undoOffered, "delete did not offer Undo")
    let serverNotes = try XCTUnwrap(
      deleted.serverNotes, "the tombstone never reached the fake server")
    XCTAssertTrue(
      serverNotes.values.allSatisfy { ($0["deleted"] as? Bool) == true },
      "the fake server notes are not all deleted")
    app.terminate()

    var state = try XCTUnwrap(readServerState(), "server state unreadable at rewrite time")
    var notes = try XCTUnwrap(state["notes"] as? [String: [String: Any]], "server holds no notes")
    let id = try XCTUnwrap(notes.keys.first, "no note id on the server")
    let nextSeq = (state["lastSeq"] as? Int ?? 0) + 1
    var liveRow = savedOnceMore(
      try XCTUnwrap(notes[id], "the server state lost the note row"), seq: nextSeq)
    let capturedRow = try XCTUnwrap(capturedNotes[id], "the captured state lost the note row")
    liveRow["deleted"] = false
    liveRow["blob"] = capturedRow["blob"]
    state["lastSeq"] = nextSeq
    notes[id] = liveRow
    state["notes"] = notes
    try writeServerState(state)

    let relaunched = try launchApp()
    XCTAssertTrue(relaunched.exists, "spawned app did not appear")
    XCTAssertTrue(
      relaunched.staticTexts["Resurrected"].appears(within: 30),
      "the pulled note never appeared in the list\n\(relaunched.debugDescription)"
    )
  }

  func testPreviewRendersMarkdown() throws {
    let app = try launchWithPasswordSetUp()
    createNote(app, text: "# Heading one\n\n**bold** move")

    let previewButton = app.buttons["Preview"]
    XCTAssertTrue(
      previewButton.appears(within: 30), "Preview did not appear in the toolbar")
    click(previewButton)
    let rendered = shownTextElement(app, containing: "bold move")
    XCTAssertTrue(rendered.appears(within: 30), "the rendered text never appeared")
    #if os(macOS)
      let value = rendered.value as? String ?? ""
    #else
      let value = rendered.label
    #endif
    XCTAssertFalse(value.contains("**"), "bold markers leaked into the preview: \(value)")
    XCTAssertFalse(value.contains("#"), "heading markers leaked into the preview: \(value)")

    click(app.buttons["Edit"])
    let editor = app.textViews.firstMatch
    XCTAssertTrue(editor.appears(within: 30), "editor did not come back")
    XCTAssertEqual(
      settledEditorText(editor, expected: "# Heading one\n\n**bold** move"),
      "# Heading one\n\n**bold** move",
      "the editor does not show the note's markdown after leaving the preview")

    createNote(app, text: "# Second note\n\nplain second body")
    click(previewButton)
    XCTAssertTrue(showList(app), "list did not reappear")
    #if os(macOS)
      // the second note is still chosen, and to choose it again is no change of the selection
      click(rowTextElement(app, "Heading one"))
    #endif
    let secondRow = rowTextElement(app, "Second note")
    XCTAssertTrue(
      secondRow.appears(within: 30), "second row did not appear\n\(app.debugDescription)")
    click(secondRow)
    let editorAgain = app.textViews.firstMatch
    XCTAssertTrue(
      editorAgain.appears(within: 30), "a note chosen from the list opened in the preview"
    )
    XCTAssertEqual(
      settledEditorText(editorAgain, expected: "# Second note\n\nplain second body"),
      "# Second note\n\nplain second body",
      "the note chosen after a preview does not show its markdown in the editor")

    _ = openEmptyNote(app)
    // The open note is empty, so the press makes no note and no selection change resets the preview for it.
    XCTAssertTrue(
      previewButton.appears(within: 30), "Preview did not appear over the empty note")
    click(previewButton)
    XCTAssertTrue(
      app.textViews.firstMatch.leaves(within: 30), "the preview did not take the editor's place")
    XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
    XCTAssertTrue(
      app.textViews.firstMatch.appears(within: 30),
      "New Note over an empty note in the preview did not bring its editor back\n\(app.debugDescription)"
    )
  }

  private func settledEditorText(_ editor: XCUIElement, expected: String) -> String {
    _ = comesTrue(within: 30) { text(of: editor) == expected }
    return text(of: editor) ?? ""
  }

  /// The editor's text once it holds `part`, or as it stands after 30 s.
  private func settledEditorText(_ editor: XCUIElement, containing part: String) -> String {
    _ = comesTrue(within: 30) { text(of: editor)?.contains(part) == true }
    return text(of: editor) ?? ""
  }

  /// Read in one snapshot, as on iOS a disabled editor reads as an empty one. macOS reads its text either way, and there
  /// `isEnabled` says nothing: AppKit's text view has no AXEnabled, which XCTest reports as disabled (macOS 27.2, measured
  /// 2026-12-22).
  private func isEmptyEditor(_ editor: XCUIElement) -> Bool {
    // a snapshot of one not there is tried for two seconds
    guard editor.exists, let seen = try? editor.snapshot() else { return false }
    let isEmpty = (seen.value as? String ?? "").isEmpty
    #if os(macOS)
      return isEmpty
    #else
      return isEmpty && seen.isEnabled
    #endif
  }

  /// Nil with no such editor: asked for its value, one that left since the look before would end the test. An empty one
  /// answers "", and so does a disabled one on iOS.
  private func text(of editor: XCUIElement) -> String? {
    // a snapshot of one not there is tried for two seconds
    guard editor.exists, let seen = try? editor.snapshot() else { return nil }
    return seen.value as? String ?? ""
  }

  #if os(iOS)
    func testMarkdownToolbar() throws {
      let app = try launchWithPasswordSetUp()
      XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
      let editor = waitForEditor(app)
      XCTAssertTrue(editor.exists, "editor did not appear")
      click(editor)
      let bold = app.buttons["Markdown Bold"]
      XCTAssertTrue(
        bold.appears(within: 30),
        "markdown toolbar did not appear above the keyboard\n\(app.debugDescription)")

      click(bold)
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
      click(app.buttons["Markdown Italic"])
      XCTAssertEqual(
        settledEditorText(editor, expected: "**hi\n****"),
        "**hi\n****",
        "the editor does not show the expected text")
      editor.typeText("yo")
      XCTAssertEqual(
        settledEditorText(editor, expected: "**hi\n*yo***"),
        "**hi\n*yo***",
        "the editor does not show the expected text")
      click(app.buttons["Markdown Heading"])
      XCTAssertEqual(
        settledEditorText(editor, expected: "**hi\n### *yo***"),
        "**hi\n### *yo***",
        "the editor does not show the expected text")
      click(app.buttons["Markdown Heading"])
      XCTAssertEqual(
        settledEditorText(editor, expected: "**hi\n*yo***"),
        "**hi\n*yo***",
        "the editor does not show the expected text")
      click(app.buttons["Markdown Heading"])
      XCTAssertEqual(
        settledEditorText(editor, expected: "**hi\n### *yo***"),
        "**hi\n### *yo***",
        "the editor does not show the expected text")
      click(app.buttons["Markdown Link"])
      XCTAssertEqual(
        settledEditorText(editor, expected: "**hi\n### *yo[text](url)***"),
        "**hi\n### *yo[text](url)***",
        "the editor does not show the expected text")
      editor.typeText("example.com")
      XCTAssertEqual(
        settledEditorText(editor, expected: "**hi\n### *yo[example.com](url)***"),
        "**hi\n### *yo[example.com](url)***",
        "the editor does not show the expected text")
      click(app.buttons["Markdown List"])
      XCTAssertEqual(
        settledEditorText(editor, expected: "**hi\n- ### *yo[example.com](url)***"),
        "**hi\n- ### *yo[example.com](url)***",
        "the editor does not show the expected text")
      click(app.buttons["Markdown Code"])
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

  private func lockedRows(_ app: XCUIApplication) -> XCUIElementQuery {
    app.cells.staticTexts.matching(NSPredicate(format: "%K == %@", Self.wordsKey, "Locked Note"))
  }

  /// The toolbar's button is labelled "Lock Note", so the label "Lock" is the sheet's alone.
  private func lockSheetButton(_ app: XCUIApplication) -> XCUIElement {
    app.buttons.matching(
      NSPredicate(format: "label == %@", "Lock")
    ).firstMatch
  }

  private func createAndLockNote(_ app: XCUIApplication, text: String)
    -> (
      lockedRow: XCUIElement, lockToolbarShown: Bool, lockSheetShown: Bool,
      lockSheetButtonShown: Bool
    )
  {
    createNote(app, text: text)
    let lockToolbarButton = app.buttons["LockToolbar"]
    let lockToolbarShown = lockToolbarButton.appears(within: 30)
    if lockToolbarShown {
      click(lockToolbarButton)
    }
    let sheetPassword = app.secureTextFields["Password"]
    let lockSheetShown = sheetPassword.appears(within: 30)
    if lockSheetShown {
      click(sheetPassword)
      sheetPassword.typeText(Self.password)
    }
    // The dismiss is waited on through the sheet's Cancel: the locked detail's own Password field keeps sheetPassword's
    // query alive, and on macOS a running Lock is no button to XCTest but its spinner.
    let sheetLockButton = lockSheetButton(app)
    let lockSheetButtonShown = sheetLockButton.appears(within: 30)
    if lockSheetButtonShown {
      click(sheetLockButton)
      XCTAssertTrue(
        app.buttons["Cancel"].leaves(within: 30),
        "the lock sheet did not leave\n\(app.debugDescription)")
    }

    XCTAssertTrue(showList(app), "list did not reappear")
    let lockedRow = rowTextElement(app, "Locked Note")
    _ = lockedRow.appears(within: 30)
    return (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown)
  }

  func testASealedLockedNoteDeletesFromTheListAsksForNoPasswordAndUndoBringsItsLockBack() throws {
    let fresh = try launchWithPasswordSetUp()
    let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
      createAndLockNote(fresh, text: "Secret stash")
    XCTAssertTrue(
      lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
    XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")

    let relaunched = try launchApp()
    XCTAssertTrue(relaunched.exists, "spawned app did not appear")
    let row = rowTextElement(relaunched, "Locked Note")
    XCTAssertTrue(
      row.appears(within: 30),
      "the locked note did not survive the relaunch\n\(relaunched.debugDescription)"
    )

    XCTAssertTrue(deleteInTheList(relaunched, row: row), "the list offered no Delete for the row")
    XCTAssertTrue(
      row.leaves(within: 30),
      "the delete left the row of the locked note the session has not open\n\(relaunched.debugDescription)"
    )
    XCTAssertFalse(
      relaunched.secureTextFields["Password"].exists,
      "deleting a locked note asked for its password\n\(relaunched.debugDescription)")
    XCTAssertTrue(
      relaunched.staticTexts["Note deleted."].appears(within: 30),
      "the locked note's delete posted no undo offer\n\(relaunched.debugDescription)")
    let undo = relaunched.buttons["Undo"]
    XCTAssertTrue(undo.appears(within: 30), "delete offered no Undo")
    click(undo)
    XCTAssertTrue(
      row.appears(within: 30),
      "the deleted locked note did not come back after Undo\n\(relaunched.debugDescription)")
    XCTAssertFalse(
      relaunched.staticTexts["Secret stash"].exists,
      "the restored note lost its lock: its plaintext is in the row\n\(relaunched.debugDescription)"
    )
  }

  func testAnOpenedLockedNoteDeletesFromTheListAndUndoBringsItBack() throws {
    let fresh = try launchWithPasswordSetUp()
    let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
      createAndLockNote(fresh, text: "Secret stash")
    XCTAssertTrue(
      lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetButtonShown, "lock sheet button did not appear")
    XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")

    let relaunched = try launchApp()
    XCTAssertTrue(relaunched.exists, "spawned app did not appear")
    let row = rowTextElement(relaunched, "Locked Note")
    XCTAssertTrue(
      row.appears(within: 30),
      "the locked note did not survive the relaunch\n\(relaunched.debugDescription)"
    )
    click(row)
    let (editor, detailShown) = unlockThroughDetail(relaunched)
    XCTAssertTrue(detailShown, "locked detail did not appear\n\(relaunched.debugDescription)")
    XCTAssertTrue(editor.exists, "editor did not open after unlock")
    XCTAssertTrue(showList(relaunched), "list did not reappear")

    XCTAssertTrue(deleteInTheList(relaunched, row: row), "the list offered no Delete for the row")
    XCTAssertTrue(
      row.leaves(within: 30),
      "the delete left the row of the locked note the session holds open\n\(relaunched.debugDescription)"
    )
    let undo = relaunched.buttons["Undo"]
    XCTAssertTrue(undo.appears(within: 30), "delete did not offer Undo")
    click(undo)
    XCTAssertTrue(
      row.appears(within: 30),
      "the deleted locked note did not come back after Undo\n\(relaunched.debugDescription)")
    XCTAssertFalse(
      relaunched.staticTexts["Secret stash"].exists,
      "the restored note lost its lock: its plaintext is in the row\n\(relaunched.debugDescription)"
    )
  }

  func testEachRowLeadsItsSecondLineWithItsDateAndALockedRowsLockStandsBeforeIt() throws {
    let fresh = try launchWithPasswordSetUp()
    createNote(fresh, text: "Groceries\nmilk and eggs")
    XCTAssertTrue(showList(fresh), "list did not reappear")
    let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
      createAndLockNote(fresh, text: "Secret stash")
    XCTAssertTrue(
      lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
    XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")
    let relaunched = try launchApp()
    XCTAssertTrue(relaunched.exists, "spawned app did not appear")
    let lockedTexts = lockedRows(relaunched)
    XCTAssertEqual(
      lockedTexts.count, 1, "one locked row expected\n\(relaunched.debugDescription)")
    let dateTexts = relaunched.staticTexts.matching(
      NSPredicate(format: "%K MATCHES %@", Self.wordsKey, ".*(now|second|minute).*"))
    XCTAssertEqual(
      dateTexts.count, 2,
      "a row lost its relative-date line\n\(relaunched.debugDescription)"
    )
    let title = relaunched.staticTexts["Groceries"]
    let preview = relaunched.staticTexts["milk and eggs"]
    XCTAssertTrue(
      preview.exists, "the plain row shows no second line\n\(relaunched.debugDescription)")
    let lockedTitle = lockedTexts.firstMatch
    let dates = dateTexts.allElementsBoundByIndex
    let plainDate = try XCTUnwrap(
      dates.first { abs($0.frame.midY - preview.frame.midY) < 2 },
      "no date stands on the plain row's second line\n\(relaunched.debugDescription)")
    let lockedDate = try XCTUnwrap(
      dates.first { abs($0.frame.midY - preview.frame.midY) >= 2 },
      "the locked row has no date of its own")
    XCTAssertLessThanOrEqual(
      plainDate.frame.maxX, preview.frame.minX,
      "the plain row's second line does not lead with its date")
    XCTAssertEqual(
      plainDate.frame.minX, title.frame.minX, accuracy: 1,
      "the plain row's date does not start at the row's edge")
    XCTAssertEqual(
      lockedTitle.frame.minX, title.frame.minX, accuracy: 1,
      "the locked row's title does not start at the rows' edge")
    XCTAssertGreaterThan(
      lockedDate.frame.minX, lockedTitle.frame.minX + 8,
      "the locked row's date starts at the edge: no lock stands before it on its line")
  }

  private func unlockThroughDetail(_ app: XCUIApplication) -> (
    editor: XCUIElement, detailShown: Bool
  ) {
    let detailPassword = app.secureTextFields["Password"]
    let detailShown = detailPassword.appears(within: 30)
    if detailShown {
      click(detailPassword)
      detailPassword.typeText(Self.password)
      click(app.buttons["Unlock"])
      let editor = app.textViews.firstMatch
      _ = editor.appears(within: 30)
      return (editor, detailShown)
    }
    return (app.textViews.firstMatch, detailShown)
  }

  func testRelaunchKeepsAnUnlockedNoteEdit() throws {
    let fresh = try launchWithPasswordSetUp()
    let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
      createAndLockNote(fresh, text: "Secret stash")
    XCTAssertTrue(
      lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
    XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")
    let relaunched = try launchApp()
    XCTAssertTrue(relaunched.exists, "spawned app did not appear")
    let row = rowTextElement(relaunched, "Locked Note")
    XCTAssertTrue(
      row.appears(within: 30),
      "the locked note did not survive the relaunch\n\(relaunched.debugDescription)"
    )
    click(row)
    let (editor, detailShown) = unlockThroughDetail(relaunched)
    XCTAssertTrue(detailShown, "locked detail did not appear\n\(relaunched.debugDescription)")
    XCTAssertTrue(editor.exists, "editor did not open after unlock")
    let locked = try XCTUnwrap(
      waitForTheLocksPush(), "the locked note never reached the fake server")
    click(editor)
    editor.typeText("\nedit after unlock")
    XCTAssertTrue(waitForAPush(after: locked), "the edit never reached the fake server")
    relaunched.terminate()

    let second = try launchApp()
    XCTAssertTrue(second.exists, "spawned app did not appear")
    let reopenedRow = rowTextElement(second, "Locked Note")
    XCTAssertTrue(
      reopenedRow.appears(within: 30),
      "the locked note did not survive the relaunch\n\(second.debugDescription)"
    )
    click(reopenedRow)
    let (reopened, reopenedDetailShown) = unlockThroughDetail(second)
    XCTAssertTrue(reopenedDetailShown, "locked detail did not appear\n\(second.debugDescription)")
    XCTAssertTrue(reopened.exists, "editor did not open after unlock")
    let value = settledEditorText(reopened, containing: "edit after unlock")
    XCTAssertTrue(
      value.contains("edit after unlock"),
      "the edit did not survive the relaunch; editor value: \(value)"
    )
  }

  func testLockAndUnlockNote() throws {
    let fresh = try launchWithPasswordSetUp()
    createNote(fresh, text: "Plain")
    let plainLock = fresh.buttons["LockToolbar"]
    XCTAssertTrue(
      plainLock.appears(within: 30), "Lock did not appear over the plain note")
    let plainGlyph = plainLock.screenshot()
    XCTAssertTrue(showList(fresh), "list did not reappear")
    let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
      createAndLockNote(fresh, text: "Secret stash")
    XCTAssertTrue(
      lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
    XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")

    click(lockedRow)
    click(fresh.buttons["Unlock"])
    let editor = waitForEditor(fresh)
    XCTAssertTrue(editor.exists, "editor did not appear")
    let value = settledEditorText(editor, containing: "Secret stash")
    XCTAssertTrue(
      value.contains("Secret stash"),
      "unlocked text not visible; editor value: \(value)"
    )

    click(editor)
    editor.typeText("\nedit after unlock")

    let lockToolbarButton = fresh.buttons["LockToolbar"]
    // Pictured after the typing: a toolbar still changing to the open note's differs from any.
    XCTAssertTrue(
      inkDiffers(plainGlyph, lockToolbarButton.screenshot()),
      "the open locked note's Lock shows the plain note's closed lock, not an open one")
    click(lockToolbarButton)
    // A sheet asking for the password would keep the button.
    XCTAssertTrue(
      lockToolbarButton.leaves(within: 30),
      "the open note did not lock again with the password it was opened with\n\(fresh.debugDescription)"
    )
    XCTAssertTrue(showList(fresh), "list did not reappear")
    XCTAssertTrue(
      lockedRow.appears(within: 30),
      "row did not show the locked state after relock\n\(fresh.debugDescription)")

    let relaunched = try launchApp()
    XCTAssertTrue(relaunched.exists, "spawned app did not appear")
    let row = rowTextElement(relaunched, "Locked Note")
    XCTAssertTrue(
      row.appears(within: 30),
      "the locked note did not survive the relaunch\n\(relaunched.debugDescription)"
    )
    click(row)
    let wrongAttempt = relaunched.secureTextFields["Password"]
    XCTAssertTrue(
      wrongAttempt.appears(within: 30),
      "locked detail did not appear\n\(relaunched.debugDescription)")
    click(wrongAttempt)
    wrongAttempt.typeText("wrong password")
    click(relaunched.buttons["Unlock"])
    let typo = relaunched.staticTexts["That password is incorrect. Try again."]
    XCTAssertTrue(
      typo.appears(within: 30),
      "the wrong password was never reported\n\(relaunched.debugDescription)"
    )
    let (reopenedEditor, reopenedDetailShown) = unlockThroughDetail(relaunched)
    XCTAssertTrue(
      reopenedDetailShown, "locked detail did not appear\n\(relaunched.debugDescription)")
    XCTAssertTrue(reopenedEditor.exists, "editor did not open after unlock")
    let resealedValue = settledEditorText(reopenedEditor, containing: "edit after unlock")
    XCTAssertTrue(
      resealedValue.contains("edit after unlock"),
      "the edit did not survive the relock; editor value: \(resealedValue)"
    )
  }

  func testUnlockScreenRefusesAWrongPassword() throws {
    let refused = try unlockScreenRefusingAWrongPassword()
    XCTAssertEqual(
      refused.field.frame.minY, refused.fieldTop, accuracy: 1,
      "the refusal moved the field the typing goes back to")
    XCTAssertEqual(
      refused.button.frame.minY, refused.buttonTop, accuracy: 1,
      "the refusal moved the button: its sentence stands over it")
  }

  #if os(iOS)
    func testAnAccessibilitySizeKeepsTheUnlockFormsLinesWhenTheRefusalAppears() throws {
      let refused = try unlockScreenRefusingAWrongPassword(
        contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
      XCTAssertEqual(
        refused.prompt.frame.height, refused.promptHeight, accuracy: 1,
        "the refusal squeezed lines out of the prompt")
      XCTAssertTrue(
        comesTrue(within: 30) { refused.field.isHittable },
        "the field is not on screen above the keyboard after the refusal")
    }
  #endif

  /// The folder of a device with no key, whose server has what this test's has by now.
  private func secondDevice() throws -> URL {
    // The UUID in the directory's name keeps the second device's Keychain item this test's alone.
    let directory = try XCTUnwrap(tempDirectory, "the test has no temp directory")
      .appendingPathComponent("second-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try FileManager.default.copyItem(
      at: try serverStateFileURL, to: directory.appendingPathComponent("fake-server.json"))
    return directory
  }

  private func unlockScreenRefusingAWrongPassword(contentSize: String? = nil) throws
    -> (
      field: XCUIElement, fieldTop: CGFloat, prompt: XCUIElement, promptHeight: CGFloat,
      button: XCUIElement,
      buttonTop: CGFloat
    )
  {
    let app = try launchWithPasswordSetUp()
    app.terminate()

    let relaunched = try launchApp(storeDirectory: try secondDevice(), contentSize: contentSize)
    XCTAssertTrue(relaunched.exists, "spawned app did not appear")
    let passwordField = relaunched.secureTextFields["Password"]
    XCTAssertTrue(
      passwordField.appears(within: 30),
      "the app did not reach the unlock screen\(relaunched.debugDescription)")
    let prompt = relaunched.staticTexts["Enter the password you created on your other device."]
    let promptHeight = prompt.frame.height
    click(passwordField)
    passwordField.typeText("wrong password")
    let fieldTop = passwordField.frame.minY
    let button = relaunched.buttons["Unlock"]
    let buttonTop = button.frame.minY
    click(button)
    let refused = relaunched.staticTexts["That password is incorrect. Try again."]
    XCTAssertTrue(
      refused.appears(within: 30),
      "the wrong password was never refused on the unlock screen\(relaunched.debugDescription)")
    return (passwordField, fieldTop, prompt, promptHeight, button, buttonTop)
  }

  func testASecondDeviceUnlocksWithTheFirstOnesPasswordAndKeepsTheKey() throws {
    let (first, setupScreenShown) = try setUpThroughSetupFlow()
    XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(first.debugDescription)")
    XCTAssertTrue(isListShown(first, timeout: 30), "note list did not appear after setup")
    createNote(first, text: "Shared note")
    XCTAssertTrue(showList(first), "list did not reappear")
    let pushedNotes = try XCTUnwrap(
      waitForServerPush(), "the pushed note never reached the fake server")
    XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
    first.terminate()

    let secondDirectory = try secondDevice()
    let second = try launchApp(storeDirectory: secondDirectory)
    XCTAssertTrue(second.exists, "the second device did not appear")
    XCTAssertTrue(
      second.staticTexts["Enter the password you created on your other device."].appears(
        within: 30),
      "the second device did not reach the unlock screen\n\(second.debugDescription)")
    let passwordField = second.secureTextFields["Password"]
    XCTAssertTrue(
      passwordField.appears(within: 30), "the unlock screen has no password field")
    click(passwordField)
    passwordField.typeText("wrong password")
    click(second.buttons["Unlock"])
    let refused = second.staticTexts["That password is incorrect. Try again."]
    XCTAssertTrue(
      refused.appears(within: 30),
      "the wrong password was never refused on the unlock screen\n\(second.debugDescription)")
    click(passwordField)
    passwordField.typeText(Self.password)
    click(second.buttons["Unlock"])
    XCTAssertTrue(
      second.staticTexts["Shared note"].appears(within: 30),
      "the right password did not reach the first device's notes\n\(second.debugDescription)")

    second.terminate()
    let relaunched = try launchApp(storeDirectory: secondDirectory)
    XCTAssertTrue(relaunched.exists, "the second device did not appear")
    XCTAssertTrue(
      relaunched.staticTexts["Shared note"].appears(within: 30),
      "the relaunch asked for the password again: the unlock saved no key\n\(relaunched.debugDescription)"
    )
    XCTAssertFalse(
      relaunched.secureTextFields["Password"].exists,
      "the relaunch is on the unlock screen\n\(relaunched.debugDescription)")
  }

  func testTheNotesGoToAnEmptyServerOnceItsNewPasswordIsMade() throws {
    let app = try launchWithPasswordSetUp()
    createNote(app, text: "On this device")
    XCTAssertFalse(
      try XCTUnwrap(waitForServerPush(), "the note never reached the fake server").isEmpty)
    app.terminate()

    var state = try XCTUnwrap(readServerState(), "server state unreadable at the emptying")
    state["notes"] = [String: Any]()
    state["keyringBlob"] = nil
    state["keyringVersion"] = 0
    state["starts"] = 2
    try writeServerState(state)

    let relaunched = try launchApp()
    XCTAssertTrue(relaunched.exists, "spawned app did not appear")
    let sentence = shownTextElement(relaunched, containing: "This server doesn't have your notes.")
    XCTAssertTrue(
      sentence.appears(within: 30),
      "the sync said nothing of the empty server\n\(relaunched.debugDescription)")
    XCTAssertTrue(
      relaunched.staticTexts["On this device"].exists,
      "the notes are not on the screen\n\(relaunched.debugDescription)")
    click(relaunched.buttons["Use This Server…"])
    let text = shownTextElement(relaunched, containing: "You'll create a new password, and")
    XCTAssertTrue(
      text.appears(within: 30),
      "the window does not say what using the server does\n\(relaunched.debugDescription)")
    click(relaunched.buttons["Continue"])
    let field = relaunched.secureTextFields["Password"]
    XCTAssertTrue(
      field.appears(within: 30),
      "Continue did not bring the form up\n\(relaunched.debugDescription)")
    click(field)
    field.typeText("a new password 12")
    click(relaunched.buttons["Create Password"])

    let sent = try XCTUnwrap(waitForServerPush(), "the note never reached the new server")
    XCTAssertEqual(sent.count, 1)
    XCTAssertTrue(
      sentence.leaves(within: 30),
      "the sentence stands over a server that has the notes\n\(relaunched.debugDescription)")
    XCTAssertTrue(
      isListShown(relaunched, timeout: 30),
      "the form did not go back to the notes\n\(relaunched.debugDescription)")
  }

  func testTheButtonOfTheServersPasswordSaysThatItUsesTheServer() throws {
    let app = try launchWithPasswordSetUp()
    XCTAssertTrue(isListShown(app, timeout: 30), "the notes did not appear")
    app.terminate()

    var state = try XCTUnwrap(readServerState(), "server state unreadable at the exchange")
    state["notes"] = [String: Any]()
    state["keyringBlob"] = try ServerKeyring.ofAnotherAccount(state["keyringBlob"])
    state["starts"] = 2
    try writeServerState(state)

    let relaunched = try launchApp()
    let line = relaunched.buttons["Use This Server…"]
    XCTAssertTrue(
      line.appears(within: 30),
      "the sync said nothing of the other account's server\n\(relaunched.debugDescription)")
    click(line)
    let toTheForm = relaunched.buttons["Continue"]
    XCTAssertTrue(
      toTheForm.appears(within: 30),
      "the window does not go on by Continue\n\(relaunched.debugDescription)")
    click(toTheForm)
    let field = relaunched.secureTextFields["Password"]
    XCTAssertTrue(
      field.appears(within: 30),
      "Continue did not bring the form up\n\(relaunched.debugDescription)")
    click(field)
    field.typeText("no password of theirs")
    let submit = relaunched.buttons["Use This Server"]
    XCTAssertTrue(
      submit.appears(within: 30),
      "the form's button does not say what it does\n\(relaunched.debugDescription)")
    XCTAssertFalse(toTheForm.exists, "the form has a Continue\n\(relaunched.debugDescription)")
    click(submit)
    XCTAssertTrue(
      relaunched.staticTexts["That password is incorrect. Try again."].appears(within: 60),
      "the button did not try the password\n\(relaunched.debugDescription)")
  }

  #if os(iOS)
    func testBecomingActiveSyncs() throws {
      let app = try launchWithPasswordSetUp()
      createNote(app, text: "Deleted elsewhere")
      XCTAssertTrue(showList(app), "list did not reappear")
      let pushedNotes = try XCTUnwrap(
        waitForServerPush(), "the pushed note never reached the fake server")
      XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")
      let row = app.staticTexts["Deleted elsewhere"]
      XCTAssertTrue(row.appears(within: 30), "the pushed note is not in the list")

      pressHome(app)

      var state = try XCTUnwrap(readServerState(), "server state unreadable at the rewrite")
      var notes = try XCTUnwrap(state["notes"] as? [String: [String: Any]], "server holds no notes")
      let id = try XCTUnwrap(notes.keys.first, "no note id on the server")
      let nextSeq = (state["lastSeq"] as? Int ?? 0) + 1
      var serverRow = savedOnceMore(
        try XCTUnwrap(notes[id], "the server state lost the note row"), seq: nextSeq)
      serverRow["deleted"] = true
      serverRow["blob"] = NSNull()
      notes[id] = serverRow
      state["notes"] = notes
      state["lastSeq"] = nextSeq
      try writeServerState(state)

      bringToFront(app)
      XCTAssertTrue(isListShown(app, timeout: 30), "the list did not come back on return")
      XCTAssertTrue(
        row.leaves(within: 30),
        "the note another device deleted stayed in the list: becoming active did not sync")
    }
  #endif

  #if os(iOS)
    func testAPulledEditReplacesTheOpenEditorsText() throws {
      let app = try launchWithPasswordSetUp()
      createNote(app, text: "Typed here")
      let editor = app.textViews.firstMatch
      XCTAssertEqual(
        settledEditorText(editor, expected: "Typed here"), "Typed here",
        "the editor does not show the typed text")
      let pushedNotes = try XCTUnwrap(
        waitForServerPush(), "the pushed note never reached the fake server")
      XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")

      pressHome(app)
      var state = try XCTUnwrap(readServerState(), "server state unreadable at the edit")
      state["edits"] = [
        try XCTUnwrap(pushedNotes.keys.first, "no note id on the server"): "Edited elsewhere"
      ]
      try writeServerState(state)

      bringToFront(app)
      XCTAssertEqual(
        settledEditorText(editor, expected: "Edited elsewhere"), "Edited elsewhere",
        "the editor kept its old text after the pull replaced the open note's\n\(app.debugDescription)"
      )
      click(editor)
      editor.typeText("!")
      XCTAssertEqual(
        settledEditorText(editor, expected: "Edited elsewhere!"), "Edited elsewhere!",
        "the keystroke did not land on the pulled text")
    }
  #endif

  /// The app's store holds the other device's text while its list shows the one before: a launch reads its list, then
  /// syncs, and the sync waits at its second page.
  func testADeleteOfANoteChangedElsewhereLeavesItShowsItsNewTextAndSaysSo() throws {
    let app = try launchWithPasswordSetUp()
    createNote(app, text: "Shown here")
    XCTAssertTrue(showList(app), "list did not reappear")
    let pushedNotes = try XCTUnwrap(
      waitForServerPush(), "the pushed note never reached the fake server")
    let id = try XCTUnwrap(pushedNotes.keys.first, "no note id on the server")

    terminateRunningApp()
    var state = try XCTUnwrap(readServerState(), "server state unreadable at the edit")
    state["edits"] = [id: "Changed elsewhere"]
    state["locks"] = [
      Self.arrivingLockedNoteID: ["bytes": Self.arrivingLockedNoteBytes, "updatedAt": 1]
    ]
    state[Hold.secondPage.rawValue] = true
    try writeServerState(state)
    let relaunched = try launchApp()
    XCTAssertTrue(
      waitUntilHeld(.secondPage, timeout: 30), "the app never read the page behind the edit")
    let shown = rowTextElement(relaunched, "Shown here")
    XCTAssertTrue(shown.appears(within: 30), "the list shows the new text already")

    XCTAssertTrue(deleteInTheList(relaunched, row: shown), "the list offered no Delete for the row")
    XCTAssertTrue(
      relaunched.staticTexts[
        "This note was changed on another device. To delete it anyway, delete it again."
      ].appears(within: 30),
      "the delete did not say why the note stays\n\(relaunched.debugDescription)")
    let left = rowTextElement(relaunched, "Changed elsewhere")
    XCTAssertTrue(
      left.appears(within: 30),
      "the list does not show the text that stays\n\(relaunched.debugDescription)")

    XCTAssertTrue(
      deleteInTheList(relaunched, row: left), "the list offered no Delete for the row that stayed")
    XCTAssertTrue(
      left.leaves(within: 30),
      "the second delete left the note in the list\n\(relaunched.debugDescription)")
  }

  #if os(iOS)
    /// The two rows change places behind the swipe, so that the other one stands where the swiped one stood.
    func testASwipesDeleteTakesTheNoteThatWasSwipedThoughTheRowsMoveBeforeThePress() throws {
      let app = try launchWithPasswordSetUp()
      createNote(app, text: "Moves up")
      XCTAssertTrue(showList(app), "list did not reappear")
      let first = try XCTUnwrap(
        waitForServerPush(), "the pushed note never reached the fake server")
      let movesUp = try XCTUnwrap(first.keys.first, "no note id on the server")
      createNote(app, text: "Swiped")
      XCTAssertTrue(showList(app), "list did not reappear")
      let both = try XCTUnwrap(
        pollServerNotes(until: { $0.count == 2 }), "the second note never reached the fake server")
      let swiped = try XCTUnwrap(both.keys.first { $0 != movesUp }, "no second id on the server")

      terminateRunningApp()
      var state = try XCTUnwrap(readServerState(), "server state unreadable at the edit")
      state["edits"] = [movesUp: "Moved up"]
      state["locks"] = [
        Self.arrivingLockedNoteID: ["bytes": Self.arrivingLockedNoteBytes, "updatedAt": 1]
      ]
      state[Hold.secondPage.rawValue] = true
      try writeServerState(state)
      let relaunched = try launchApp()
      XCTAssertTrue(
        waitUntilHeld(.secondPage, timeout: 30), "the app never read the page behind the edit")
      let row = rowTextElement(relaunched, "Swiped")
      let below = rowTextElement(relaunched, "Moves up")
      XCTAssertTrue(row.appears(within: 30) && below.exists, "the list does not show the two notes")
      XCTAssertLessThan(row.frame.midY, below.frame.midY, "the swiped note is not the first row")

      row.swipeLeft()
      let delete = relaunched.buttons["Delete"]
      XCTAssertTrue(delete.appears(within: 30), "the list offered no Delete for the row")
      try release(.secondPage)
      let above = rowTextElement(relaunched, "Moved up")
      XCTAssertTrue(
        comesTrue(within: 30) { above.exists && above.frame.midY < row.frame.midY },
        "the rows did not change places\n\(relaunched.debugDescription)")
      // Where the list has shut the swipe, there is nothing to press: that refuses it.
      let isPressed = delete.exists
      if isPressed { click(delete) }

      XCTAssertEqual(
        comesTrue(within: isPressed ? 30 : 2) { !row.exists }, isPressed,
        "the press did not delete the swiped note, or no press did\n\(relaunched.debugDescription)")
      XCTAssertTrue(above.exists, "another note than the swiped one went")
      let left = pollServerNotes(until: { ($0[swiped]?["deleted"] as? Bool ?? false) == isPressed })
      XCTAssertEqual(left?[swiped]?["deleted"] as? Bool ?? false, isPressed)
      XCTAssertEqual(left?[movesUp]?["deleted"] as? Bool ?? false, false)
      add(XCTAttachment(string: "the press was \(isPressed ? "taken" : "refused")"))
    }

    func testAPulledDeleteClosesTheOpenNote() throws {
      let app = try launchWithPasswordSetUp()
      createNote(app, text: "Gone elsewhere")
      let pushedNotes = try XCTUnwrap(
        waitForServerPush(), "the pushed note never reached the fake server")
      XCTAssertFalse(pushedNotes.isEmpty, "the fake server holds no notes after the push")

      pressHome(app)
      var state = try XCTUnwrap(readServerState(), "server state unreadable at the delete")
      var notes = try XCTUnwrap(state["notes"] as? [String: [String: Any]], "server holds no notes")
      let id = try XCTUnwrap(notes.keys.first, "no note id on the server")
      let nextSeq = (state["lastSeq"] as? Int ?? 0) + 1
      var serverRow = savedOnceMore(
        try XCTUnwrap(notes[id], "the server state lost the note row"), seq: nextSeq)
      serverRow["deleted"] = true
      serverRow["blob"] = NSNull()
      notes[id] = serverRow
      state["notes"] = notes
      state["lastSeq"] = nextSeq
      try writeServerState(state)

      bringToFront(app)
      XCTAssertTrue(
        app.textViews.firstMatch.leaves(within: 30),
        "the editor stayed up for a note the pull removed\n\(app.debugDescription)")
      XCTAssertTrue(showList(app), "the list did not come back")
      XCTAssertTrue(
        app.staticTexts["Gone elsewhere"].leaves(within: 30),
        "the row of the note another device deleted stayed in the list")
    }
  #endif

  func testAStoreThatWillNotOpenSaysSo() throws {
    let directory = try XCTUnwrap(tempDirectory, "the test has no temp directory")
    let blocker = directory.appendingPathComponent("blocker")
    try Data("a file where the store's folder would be".utf8).write(to: blocker)
    // The UUID in the folder's name keeps its Keychain item this launch's alone: macOS holds the app at a question when it
    // reads an item that another build made.
    let blocked = try launchApp(
      storeDirectory: blocker.appendingPathComponent(
        "store-\(UUID().uuidString)", isDirectory: true))
    XCTAssertTrue(
      blocked.staticTexts["Can't Open Notes"].appears(within: 30),
      "a store that will not open showed no screen saying so\n\(blocked.debugDescription)")
    let retry = blocked.buttons["Try Again"]
    XCTAssertTrue(retry.exists, "the screen has no Try Again")

    try FileManager.default.removeItem(at: blocker)
    click(retry)
    XCTAssertTrue(
      blocked.secureTextFields["Password"].appears(within: 30),
      "Try Again did not open the model once the store could: setup did not appear\n\(blocked.debugDescription)"
    )
  }

  func testLockWithATypoSealsNothing() throws {
    let fresh = try launchWithPasswordSetUp()
    createNote(fresh, text: "Precious")
    let lockToolbar = fresh.buttons["LockToolbar"]
    XCTAssertTrue(
      lockToolbar.appears(within: 30),
      "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)"
    )
    click(lockToolbar)
    let sheetPassword = fresh.secureTextFields["Password"]
    XCTAssertTrue(
      sheetPassword.appears(within: 30),
      "lock sheet did not appear\n\(fresh.debugDescription)")
    click(sheetPassword)
    sheetPassword.typeText("wrong password")
    click(lockSheetButton(fresh))
    let refused = fresh.staticTexts["That password is incorrect. Try again."]
    XCTAssertTrue(
      refused.appears(within: 30), "the typo was never refused\n\(fresh.debugDescription)"
    )
    click(fresh.buttons["Cancel"])
    XCTAssertTrue(showList(fresh), "list did not reappear")
    XCTAssertTrue(
      fresh.staticTexts["Precious"].appears(within: 30),
      "the note lost its title: a typo sealed it\n\(fresh.debugDescription)"
    )
    XCTAssertTrue(
      comesTrue(within: 30) { lockedRows(fresh).count == 0 },
      "a typo sealed the note\n\(fresh.debugDescription)"
    )
  }

  func testSecondLockUsesTheSessionPassword() throws {
    let fresh = try launchWithPasswordSetUp()
    let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
      createAndLockNote(fresh, text: "First stash")
    XCTAssertTrue(
      lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
    XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")

    createNote(fresh, text: "Second stash")
    let secondToolbar = fresh.buttons["LockToolbar"]
    XCTAssertTrue(
      secondToolbar.appears(within: 30),
      "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)"
    )
    click(secondToolbar)
    // The button leaves when the seal ends; a sheet asking again would keep it.
    _ = secondToolbar.leaves(within: 60)
    XCTAssertFalse(
      fresh.secureTextFields["Password"].exists,
      "the second lock asked for the password again\n\(fresh.debugDescription)"
    )
    XCTAssertTrue(showList(fresh), "list did not reappear")
    XCTAssertTrue(
      comesTrue(within: 30) { lockedRows(fresh).count == 2 },
      "the second note did not seal under the session password\n\(fresh.debugDescription)"
    )
  }

  #if os(iOS)
    /// Every password form's first field takes the keyboard by itself, typed into with no tap: the lock sheet's and
    /// Change Password's once their sheet is up, a locked note's once its detail is in, the unlock screen's.
    func testAPasswordFormsFirstFieldTakesTheKeyboardByItself() throws {
      let fresh = try launchWithPasswordSetUp()
      createNote(fresh, text: "Focus by itself")
      let lock = fresh.buttons["LockToolbar"]
      XCTAssertTrue(
        lock.appears(within: 30),
        "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
      click(lock)
      let sheetPassword = fresh.secureTextFields["Password"]
      XCTAssertTrue(
        sheetPassword.appears(within: 30), "lock sheet did not appear\n\(fresh.debugDescription)")
      XCTAssertTrue(
        comesTrue(within: 30) { hasKeyboardFocus(sheetPassword) },
        "the lock sheet's field never took the keyboard\n\(fresh.debugDescription)")
      sheetPassword.typeText(Self.password)
      let sheetLockButton = lockSheetButton(fresh)
      click(sheetLockButton)
      XCTAssertTrue(
        sheetLockButton.leaves(within: 30),
        "the lock sheet did not leave\n\(fresh.debugDescription)")

      XCTAssertTrue(showList(fresh), "list did not reappear")
      let changePassword = fresh.buttons["Change Password"]
      XCTAssertTrue(
        changePassword.appears(within: 30),
        "Change Password did not appear in the list's toolbar\n\(fresh.debugDescription)")
      click(changePassword)
      let currentField = fresh.secureTextFields["Current password"]
      XCTAssertTrue(
        currentField.appears(within: 30),
        "the change form did not appear\n\(fresh.debugDescription)")
      XCTAssertTrue(
        comesTrue(within: 30) { hasKeyboardFocus(currentField) },
        "the change form's current-password field never took the keyboard\n\(fresh.debugDescription)"
      )

      let relaunched = try launchApp()
      let row = relaunched.staticTexts["Locked Note"]
      XCTAssertTrue(
        row.appears(within: 30),
        "the locked note did not survive the relaunch\n\(relaunched.debugDescription)")
      click(row)
      let detailPassword = relaunched.secureTextFields["Password"]
      XCTAssertTrue(
        detailPassword.appears(within: 30),
        "the locked note asked for no password\n\(relaunched.debugDescription)")
      XCTAssertTrue(
        comesTrue(within: 30) { hasKeyboardFocus(detailPassword) },
        "the locked note's field never took the keyboard\n\(relaunched.debugDescription)")
      relaunched.terminate()

      // The UUID in the directory's name keeps the second device's Keychain item this test's alone.
      let secondDirectory = try XCTUnwrap(tempDirectory, "the test has no temp directory")
        .appendingPathComponent("second-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(
        at: secondDirectory, withIntermediateDirectories: true)
      try FileManager.default.copyItem(
        at: try serverStateFileURL, to: secondDirectory.appendingPathComponent("fake-server.json"))
      let second = try launchApp(storeDirectory: secondDirectory)
      let unlockField = second.secureTextFields["Password"]
      XCTAssertTrue(
        unlockField.appears(within: 30),
        "the second device did not reach the unlock screen\n\(second.debugDescription)")
      XCTAssertTrue(
        comesTrue(within: 30) { hasKeyboardFocus(unlockField) },
        "the unlock screen's field never took the keyboard\n\(second.debugDescription)")
    }

    /// XCTest's own key, as the editor's keyboard is up already when a sheet opens over it: `app.keyboards` cannot tell
    /// which field has it.
    private func hasKeyboardFocus(_ element: XCUIElement) -> Bool {
      (element.value(forKey: "hasKeyboardFocus") as? Bool) == true
    }
  #endif

  func testTheLockSheetsCancelIsDisabledWhileTheSealRuns() throws {
    let fresh = try launchWithPasswordSetUp()
    try hold(.read)
    createNote(fresh, text: "Slow seal")
    let lock = fresh.buttons["LockToolbar"]
    XCTAssertTrue(
      lock.appears(within: 30),
      "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
    click(lock)
    let sheetPassword = fresh.secureTextFields["Password"]
    XCTAssertTrue(
      sheetPassword.appears(within: 30),
      "lock sheet did not appear\n\(fresh.debugDescription)")
    let cancel = fresh.buttons["Cancel"]
    XCTAssertTrue(cancel.isEnabled, "the sheet's Cancel is disabled before any seal runs")
    click(sheetPassword)
    sheetPassword.typeText(Self.password)
    click(lockSheetButton(fresh))
    XCTAssertTrue(waitUntilHeld(.read, timeout: 30), "the seal's keyring read was never held")
    // exists is checked too: a sheet that left reads the same as a disabled button.
    XCTAssertTrue(
      comesTrue(within: 30) { cancel.exists && !cancel.isEnabled },
      "the sheet's Cancel stayed enabled while the seal ran\n\(fresh.debugDescription)")
    let spinner = fresh.activityIndicators.firstMatch
    XCTAssertTrue(spinner.exists, "the running seal shows no spinner\n\(fresh.debugDescription)")
    #if os(macOS)
      // XCTest finds one element for the button and the spinner on it: the spinner, with the button's label
      XCTAssertEqual(
        spinner.label, "Lock", "the spinner is not the Lock button's\n\(fresh.debugDescription)")
    #else
      XCTAssertTrue(
        lockSheetButton(fresh).frame.contains(
          CGPoint(x: spinner.frame.midX, y: spinner.frame.midY)),
        "the running seal's spinner stands outside its button\n\(fresh.debugDescription)")
    #endif
    try release(.read)
    XCTAssertTrue(
      cancel.leaves(within: 60),
      "the sheet did not leave after the seal\n\(fresh.debugDescription)")
    XCTAssertTrue(showList(fresh), "list did not reappear")
    XCTAssertTrue(
      comesTrue(within: 30) { lockedRows(fresh).count == 1 },
      "the note was not sealed\n\(fresh.debugDescription)")
  }

  #if os(iOS)
    func testTheChangeSheetHasNoWayOutWhileTheChangeRuns() throws {
      let fresh = try launchWithPasswordSetUp()
      try hold(.put)
      try submitChangePassword(fresh, current: Self.password, new: "harbor window lamp")
      XCTAssertTrue(waitUntilHeld(.put, timeout: 30), "the keyring PUT was never held")
      let cancel = fresh.buttons["Cancel"]
      // exists is checked too: a sheet that left reads the same as a disabled button.
      XCTAssertTrue(
        comesTrue(within: 30) { cancel.exists && !cancel.isEnabled },
        "the sheet's Cancel stayed enabled while the change ran\n\(fresh.debugDescription)")

      // The drag starts on the sheet's bar, above the form: a swipe inside the form is the form's own scroll.
      let onTheBar = cancel.coordinate(withNormalizedOffset: CGVector(dx: 2, dy: 0.5))
      let below = fresh.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9))
      onTheBar.press(forDuration: 0.1, thenDragTo: below)
      XCTAssertFalse(
        cancel.leaves(within: 2),
        "the swipe-down closed the sheet while the change ran\n\(fresh.debugDescription)")
      XCTAssertFalse(cancel.isEnabled, "the sheet was read back after the change, not during it")
      try release(.put)
      XCTAssertTrue(
        cancel.leaves(within: 60),
        "the sheet did not leave after the change\n\(fresh.debugDescription)")
    }

    func testTheLockSheetsSwipeDownIsDisabledWhileTheSealRuns() throws {
      let fresh = try launchWithPasswordSetUp()
      try hold(.read)
      createNote(fresh, text: "Slow seal")
      let lock = fresh.buttons["LockToolbar"]
      XCTAssertTrue(
        lock.appears(within: 30),
        "Lock did not appear in the detail toolbar\(fresh.debugDescription)")
      click(lock)
      let sheetPassword = fresh.secureTextFields["Password"]
      XCTAssertTrue(
        sheetPassword.appears(within: 30),
        "lock sheet did not appear\(fresh.debugDescription)")
      click(sheetPassword)
      sheetPassword.typeText(Self.password)
      click(lockSheetButton(fresh))
      XCTAssertTrue(waitUntilHeld(.read, timeout: 30), "the seal's keyring read was never held")
      let cancel = fresh.buttons["Cancel"]
      XCTAssertTrue(
        comesTrue(within: 30) { cancel.exists && !cancel.isEnabled },
        "the sheet never showed the seal running\(fresh.debugDescription)")

      // The drag starts on the sheet's bar, above the form: a swipe inside the form is the form's own scroll.
      let onTheBar = cancel.coordinate(withNormalizedOffset: CGVector(dx: 2, dy: 0.5))
      let below = fresh.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9))
      onTheBar.press(forDuration: 0.1, thenDragTo: below)
      // The dismissal animates: the sheet is read back once it would have left.
      sleep(2)
      XCTAssertTrue(
        sheetPassword.exists,
        "the swipe-down closed the sheet while the seal ran\(fresh.debugDescription)")
      XCTAssertTrue(
        cancel.exists && !cancel.isEnabled, "the sheet was read back after the seal, not during it")
      try release(.read)
      XCTAssertTrue(
        lockSheetButton(fresh).leaves(within: 60),
        "the sheet did not leave after the seal\(fresh.debugDescription)")
      XCTAssertTrue(showList(fresh), "list did not reappear")
      XCTAssertTrue(
        comesTrue(within: 30) { lockedRows(fresh).count == 1 },
        "the note was not sealed\(fresh.debugDescription)")
    }
  #endif

  func testChangePasswordRewrapsLockedNotesAndRetiresTheOldPassword() throws {
    let changed = try launchWithPasswordSetUp()
    let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
      createAndLockNote(changed, text: "Secret stash")
    XCTAssertTrue(
      lockToolbarShown, "Lock did not appear in the detail toolbar\(changed.debugDescription)")
    XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\(changed.debugDescription)")
    XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
    XCTAssertTrue(lockedRow.exists, "row did not show the locked state\(changed.debugDescription)")

    try submitChangePassword(changed, current: Self.password, new: "harbor window lamp")
    // Three KDFs (verify, rewrap, seal) keep the sheet up a while.
    XCTAssertTrue(
      changed.buttons["ChangePasswordSubmit"].leaves(within: 60),
      "the form stayed up over the change\n\(changed.debugDescription)")

    XCTAssertTrue(showList(changed), "list did not reappear")
    XCTAssertTrue(
      lockedRow.appears(within: 30),
      "row lost the locked state\n\(changed.debugDescription)")
    click(lockedRow)
    click(changed.buttons["Unlock"])
    let editor = waitForEditor(changed)
    XCTAssertTrue(
      editor.exists,
      "the note did not open under the new password: the rewrap never reached the store\n\(changed.debugDescription)"
    )

    changed.terminate()
    let second = try launchApp()
    XCTAssertTrue(second.exists, "spawned app did not appear")
    let row = rowTextElement(second, "Locked Note")
    XCTAssertTrue(
      row.appears(within: 30),
      "the locked note did not survive the relaunch\n\(second.debugDescription)"
    )
    click(row)
    let prompt = second.secureTextFields["Password"]
    XCTAssertTrue(
      prompt.appears(within: 30),
      "locked detail did not appear\n\(second.debugDescription)")
    click(prompt)
    prompt.typeText(Self.password)
    click(second.buttons["Unlock"])
    let refused = second.staticTexts["That password is incorrect. Try again."]
    XCTAssertTrue(
      refused.appears(within: 30),
      "the old password still opened the note\n\(second.debugDescription)"
    )

    XCTAssertTrue(showList(second), "list did not reappear")
    createNote(second, text: "Late stash")
    let lock = second.buttons["LockToolbar"]
    XCTAssertTrue(
      lock.appears(within: 30),
      "Lock did not appear in the detail toolbar\n\(second.debugDescription)")
    click(lock)
    let sheetPassword = second.secureTextFields["Password"]
    XCTAssertTrue(
      sheetPassword.appears(within: 30),
      "lock sheet did not appear\n\(second.debugDescription)")
    click(sheetPassword)
    sheetPassword.typeText(Self.password)
    click(lockSheetButton(second))
    XCTAssertTrue(
      refused.appears(within: 30),
      "the old password still verifies against the server's keyring: the change left it there\n\(second.debugDescription)"
    )
    click(sheetPassword)
    sheetPassword.typeText("harbor window lamp")
    click(lockSheetButton(second))
    XCTAssertTrue(
      second.buttons["Cancel"].leaves(within: 60),
      "the new password did not seal the note: it was refused too\n\(second.debugDescription)")
    XCTAssertTrue(showList(second), "list did not reappear")
    XCTAssertTrue(
      comesTrue(within: 30) { lockedRows(second).count == 2 },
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
    let line = shownTextElement(stopped, containing: "The server's password record is damaged.")
    XCTAssertTrue(
      line.appears(within: 30),
      "the sync's sentence for an unreadable keyring never showed\n\(stopped.debugDescription)")
    XCTAssertFalse(
      stopped.buttons["Use This Server…"].exists,
      "an unreadable keyring was reported as another account's\n\(stopped.debugDescription)")
    stopped.terminate()

    let relaunched = try launchApp()
    XCTAssertTrue(relaunched.exists, "spawned app did not appear")
    XCTAssertTrue(
      isListShown(relaunched, timeout: 30),
      "the relaunch did not show the list: the item was deleted for an unreadable keyring\n\(relaunched.debugDescription)"
    )
    XCTAssertFalse(
      relaunched.secureTextFields["Password"].appears(within: 3),
      "the relaunch asked for a password\n\(relaunched.debugDescription)")
  }

  func testAChangePasswordAnotherDeviceBeatSaysSo() throws {
    let fresh = try launchWithPasswordSetUp()
    let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
      createAndLockNote(fresh, text: "Secret stash")
    XCTAssertTrue(
      lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
    XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")
    fresh.terminate()

    try hold(.put)
    let changed = try launchApp()
    XCTAssertTrue(changed.exists, "spawned app did not appear")
    try submitChangePassword(changed, current: Self.password, new: "harbor window lamp")
    XCTAssertTrue(waitUntilHeld(.put, timeout: 30), "the keyring PUT was never held")
    try release(.put) { state in
      state["keyringVersion"] = (state["keyringVersion"] as? Int ?? 0) + 1
    }

    let refused = changed.staticTexts[
      "Your password was changed on another device. Enter that password to continue."
    ]
    XCTAssertTrue(
      refused.appears(within: 30),
      "the refused PUT never said another device changed the password\n\(changed.debugDescription)")
    XCTAssertFalse(
      changed.buttons["ChangePasswordSubmit"].leaves(within: 2),
      "the form left after the refusal\n\(changed.debugDescription)")
    changed.terminate()
    let second = try launchApp()
    XCTAssertTrue(second.exists, "spawned app did not appear")
    XCTAssertTrue(
      rowTextElement(second, "Locked Note").appears(within: 30),
      "the note did not stay locked after the refused change\n\(second.debugDescription)")
  }

  #if os(iOS)
    func testALockedNoteArrivingDuringAChangeIsLeftAndNamed() throws {
      let fresh = try launchWithPasswordSetUp()
      let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
        createAndLockNote(fresh, text: "Secret stash")
      XCTAssertTrue(
        lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
      XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
      XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
      XCTAssertTrue(
        lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")
      XCTAssertNotNil(waitForTheLocksPush(), "the locked note never reached the fake server")
      fresh.terminate()

      let changed = try launchApp()
      XCTAssertTrue(changed.exists, "spawned app did not appear")
      XCTAssertTrue(
        isListShown(changed, timeout: 30), "note list did not appear after the relaunch")
      try hold(.put)
      try submitChangePassword(changed, current: Self.password, new: "harbor window lamp")
      XCTAssertTrue(waitUntilHeld(.put, timeout: 30), "the keyring PUT was never held")
      // Added once the PUT is held: a row added before it could arrive before the change, not during it.
      let arrivingSeq = try addLockedNote(
        bytes: Self.arrivingLockedNoteBytes,
        updatedAt: Int(Date.now.timeIntervalSince1970 * 1000))

      // Becoming active is the sync that lands the row while the PUT is held.
      pressHome(changed)
      bringToFront(changed)
      XCTAssertTrue(
        waitUntilServed(through: arrivingSeq, timeout: 30), "no sync pulled the arriving row")
      try release(.put)

      let named = shownTextElement(changed, containing: "still has the password it was locked with")
      XCTAssertTrue(
        named.appears(within: 30),
        "the arriving note was never named as left on the password it was locked with\n\(changed.debugDescription)"
      )
      XCTAssertTrue(
        changed.buttons["ChangePasswordSubmit"].leaves(within: 30),
        "the form stayed up over a change that finished\n\(changed.debugDescription)")
      // The sheet's dismissal animates over the row.
      XCTAssertTrue(
        comesTrue(within: 30) { named.isHittable },
        "the left note's sentence is not on screen\n\(changed.debugDescription)")
      XCTAssertTrue(
        comesTrue(within: 30) { speaksInRed(named) },
        "the left note's sentence is not red: it waits for the user to move the note\n\(changed.debugDescription)"
      )

      // The arriving note is the newer row; the change kept the stash's edit date.
      click(lockedRows(changed).element(boundBy: 0))
      let prompt = changed.secureTextFields["Password"]
      XCTAssertTrue(
        prompt.appears(within: 30),
        "the left note did not ask for the password it was locked with\n\(changed.debugDescription)"
      )
      click(prompt)
      prompt.typeText(Self.arrivingLockedNotePassword)
      click(changed.buttons["Unlock"])
      let editor = changed.textViews.firstMatch
      XCTAssertTrue(
        editor.appears(within: 30),
        "the left note's own password did not open it\n\(changed.debugDescription)")
      XCTAssertTrue(
        settledEditorText(editor, containing: Self.arrivingLockedNoteText).contains(
          Self.arrivingLockedNoteText),
        "the opened note is not the left one")
      XCTAssertTrue(showList(changed), "list did not reappear")
      XCTAssertTrue(
        named.leaves(within: 30),
        "the left note, opened with its own password, is still named as left\n\(changed.debugDescription)"
      )
    }
  #endif

  #if os(iOS)
    func testALeftLockedNoteAsksForThePasswordItWasLockedWithAndTheSessionKeepsItsOwn() throws {
      let locker = try launchWithPasswordSetUp()
      let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
        createAndLockNote(locker, text: "Secret stash")
      XCTAssertTrue(
        lockToolbarShown, "Lock did not appear in the detail toolbar\n\(locker.debugDescription)")
      XCTAssertTrue(
        lockSheetShown, "lock password sheet did not appear\n\(locker.debugDescription)")
      XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
      XCTAssertTrue(
        lockedRow.exists, "row did not show the locked state\n\(locker.debugDescription)")
      let lockerNotes = try XCTUnwrap(
        waitForTheLocksPush(), "the locked note never reached the fake server")
      let locked = try XCTUnwrap(
        lockerNotes.first { isLocked($0.value) }, "the server holds no locked note")
      locker.terminate()

      let secondDirectory = try XCTUnwrap(tempDirectory, "the test has no temp directory")
        .appendingPathComponent("second-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(
        at: secondDirectory, withIntermediateDirectories: true)
      let secondStateURL = secondDirectory.appendingPathComponent("fake-server.json")
      var secondState = try XCTUnwrap(readServerState(), "server state unreadable at the copy")
      secondState["notes"] = [String: [String: Any]]()
      try JSONSerialization.data(withJSONObject: secondState).write(
        to: secondStateURL, options: .atomic)

      let second = try launchApp(storeDirectory: secondDirectory)
      XCTAssertTrue(second.exists, "the second device did not appear")
      let unlockField = second.secureTextFields["Password"]
      XCTAssertTrue(
        unlockField.appears(within: 30),
        "the second device did not reach the unlock screen\n\(second.debugDescription)")
      click(unlockField)
      unlockField.typeText(Self.password)
      click(second.buttons["Unlock"])
      XCTAssertTrue(
        isListShown(second, timeout: 30),
        "the second device did not reach its notes\n\(second.debugDescription)")
      try submitChangePassword(second, current: Self.password, new: "harbor window lamp")
      XCTAssertTrue(
        second.buttons["ChangePasswordSubmit"].leaves(within: 60), "the form stayed up")

      // The state is read again: the change moved the server's keyring on.
      secondState = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: secondStateURL)) as? [String: Any],
        "the second device's server state is unreadable after the change")
      var notes = try XCTUnwrap(
        secondState["notes"] as? [String: [String: Any]], "the second server holds no notes")
      let nextSeq = (secondState["lastSeq"] as? Int ?? 0) + 1
      var row = locked.value
      row["seq"] = nextSeq
      notes[locked.key] = row
      secondState["notes"] = notes
      secondState["lastSeq"] = nextSeq
      try JSONSerialization.data(withJSONObject: secondState).write(
        to: secondStateURL, options: .atomic)
      pressHome(second)
      bringToFront(second)

      let leftRow = second.staticTexts["Locked Note"].firstMatch
      XCTAssertTrue(
        leftRow.appears(within: 30),
        "the note locked under the old password never reached the second device\n\(second.debugDescription)"
      )
      click(leftRow)
      let asked = second.staticTexts[
        "This note wasn't locked with your current password. Enter the password it was locked with."
      ]
      XCTAssertTrue(
        asked.appears(within: 30),
        "the note did not say it was locked with another password\n\(second.debugDescription)")
      let prompt = second.secureTextFields["Password"]
      XCTAssertTrue(
        prompt.appears(within: 30),
        "the sentence asked for a password and no field took it")
      click(prompt)
      prompt.typeText(Self.password)
      click(second.buttons["Unlock"])
      let editor = second.textViews.firstMatch
      XCTAssertTrue(
        editor.appears(within: 30),
        "the password the note was locked with did not open it\n\(second.debugDescription)")
      let value = settledEditorText(editor, containing: "Secret stash")
      XCTAssertTrue(
        value.contains("Secret stash"),
        "the opened note is not the left one; editor value: \(value)")

      XCTAssertTrue(showList(second), "list did not reappear")
      createNote(second, text: "Late stash")
      let lock = second.buttons["LockToolbar"]
      XCTAssertTrue(lock.appears(within: 30), "Lock did not appear over the new note")
      click(lock)
      XCTAssertTrue(
        lock.leaves(within: 30),
        "the press did not seal the note with the session's password\n\(second.debugDescription)")
      XCTAssertFalse(
        prompt.exists,
        "the press asked for a password: the note's own stood in for the session's\n\(second.debugDescription)"
      )
    }

  #endif

  func testASecondLockPressDuringTheFirstIsIgnored() throws {
    let fresh = try launchWithPasswordSetUp()
    let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
      createAndLockNote(fresh, text: "First stash")
    XCTAssertTrue(
      lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
    XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")

    // The hold is the next seal's alone, not the push's of this one, which would write the file it is set in.
    XCTAssertNotNil(waitForTheLocksPush(), "the locked note never reached the fake server")
    try hold(.read)
    createNote(fresh, text: "Second stash")
    let lock = fresh.buttons["LockToolbar"]
    XCTAssertTrue(lock.appears(within: 30), "Lock did not appear for the second note")
    click(lock)

    // exists is read too: the button leaves when the seal ends, and gone reads like disabled.
    XCTAssertTrue(
      comesTrue(within: 30) { lock.exists && !lock.isEnabled },
      "the Lock button stayed enabled while the press ran\n\(fresh.debugDescription)")
    if lock.isHittable {
      click(lock)
    }
    try release(.read)
    XCTAssertTrue(
      lock.leaves(within: 60),
      "the second note did not seal under the session password\n\(fresh.debugDescription)")
    XCTAssertFalse(
      fresh.staticTexts["Notes couldn't lock the note. Try again."].appears(within: 2),
      "a second press reported a failure for a seal that succeeded\n\(fresh.debugDescription)")
    XCTAssertTrue(showList(fresh), "list did not reappear")
    XCTAssertTrue(
      comesTrue(within: 30) { lockedRows(fresh).count == 2 },
      "the second note did not seal under the session password\n\(fresh.debugDescription)")
  }

  func testASealInFlightHoldsTheEditorOfANoteOpenedDuringIt() throws {
    let fresh = try launchWithPasswordSetUp()
    // The typed password of one seal is the session's: a press on a later note then runs with no sheet.
    let (_, lockToolbarShown, lockSheetShown, lockSheetButtonShown) = createAndLockNote(
      fresh, text: "First stash")
    XCTAssertTrue(
      lockToolbarShown, "Lock did not appear in the detail toolbar\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")

    // The hold is the next seal's alone, not the push's of this one, which would write the file it is set in.
    XCTAssertNotNil(waitForTheLocksPush(), "the locked note never reached the fake server")
    try hold(.read)
    createNote(fresh, text: "Pressed now")
    let lock = fresh.buttons["LockToolbar"]
    XCTAssertTrue(
      lock.appears(within: 30),
      "Lock did not appear for the note\(fresh.debugDescription)")
    click(lock)
    XCTAssertTrue(
      comesTrue(within: 30) { lock.exists && !lock.isEnabled },
      "the Lock button stayed enabled while the press ran\(fresh.debugDescription)")
    XCTAssertTrue(waitUntilHeld(.read, timeout: 30), "the seal's keyring read was never held")
    XCTAssertFalse(
      fresh.secureTextFields["Password"].exists,
      "the press asked for a password: its sheet, not a seal, holds the button\(fresh.debugDescription)"
    )
    XCTAssertTrue(tapNewNote(fresh), "New Note is nowhere: neither the toolbar nor its overflow")

    let editor = fresh.textViews.firstMatch
    #if os(macOS)
      // its isEnabled says nothing there (isEmptyEditor): keys are typed at it
      XCTAssertTrue(
        comesTrue(within: 30) { isEmptyEditor(editor) },
        "New Note opened no empty editor during the seal\n\(fresh.debugDescription)")
      fresh.typeText("typed during the seal")
      XCTAssertFalse(
        comesTrue(within: 2) { text(of: editor)?.isEmpty == false },
        "the note opened during the seal takes keystrokes\n\(fresh.debugDescription)")
    #else
      XCTAssertTrue(
        comesTrue(within: 30) { editor.exists && !editor.isEnabled },
        "the note opened during the seal takes keystrokes\(fresh.debugDescription)")
      // The pressed note's editor is held too, and the first look may still be at it.
      XCTAssertFalse(
        comesTrue(within: 2) { editor.exists && editor.isEnabled },
        "the note opened during the seal takes keystrokes\(fresh.debugDescription)")
    #endif
    try release(.read)
    // The pressed note's editor, held too, must not pass.
    XCTAssertTrue(
      comesTrue(within: 60) { isEmptyEditor(editor) },
      "once the seal ended, no empty note with its editor back was open: New Note opened none, or the editor "
        + "stayed held\(fresh.debugDescription)")
    #if os(macOS)
      XCTAssertTrue(
        comesTrue(within: 60) { lock.exists && lock.isEnabled },
        "the seal did not end\n\(fresh.debugDescription)")
      click(editor)
      fresh.typeText("typed after the seal")
      XCTAssertEqual(
        settledEditorText(editor, expected: "typed after the seal"), "typed after the seal",
        "the editor stayed held after the seal\n\(fresh.debugDescription)")
    #endif
    XCTAssertTrue(showList(fresh), "list did not reappear")
    XCTAssertTrue(
      comesTrue(within: 30) { lockedRows(fresh).count == 2 },
      "the pressed note did not seal\(fresh.debugDescription)")
  }

  #if os(macOS)
    func testQuotesAndDashesStayAsTheyWereTyped() throws {
      systemSettings = [
        "NSAutomaticQuoteSubstitutionEnabled": "YES", "NSAutomaticDashSubstitutionEnabled": "YES",
      ]
      let app = try launchWithPasswordSetUp()
      let typed = "\"quoted\" -- dashed "
      createNote(app, text: typed)
      let editor = app.textViews.firstMatch
      XCTAssertEqual(
        settledEditorText(editor, expected: typed), typed,
        "the editor does not hold what was typed\n\(app.debugDescription)")
      // macOS puts its own in their place a moment after they are typed.
      XCTAssertFalse(
        comesTrue(within: 2) { text(of: editor) != typed },
        "the editor put other characters in place of those typed\n\(app.debugDescription)")
    }

    func testALockPressThatFailsGivesTheEditorBackAsItStood() throws {
      let app = try launchWithPasswordSetUp()
      // The typed password of one seal is the session's: a press on a later note then runs with no sheet.
      _ = createAndLockNote(app, text: "First stash")
      XCTAssertNotNil(waitForTheLocksPush(), "the locked note never reached the fake server")
      try hold(.read)
      createNote(app, text: "Pressed now")
      for _ in "now" { app.typeKey(.leftArrow, modifierFlags: .shift) }
      let lock = app.buttons["LockToolbar"]
      click(lock)
      XCTAssertTrue(waitUntilHeld(.read, timeout: 30), "the seal's keyring read was never held")

      let editor = app.textViews.firstMatch
      app.typeText("typed during the seal")
      XCTAssertFalse(
        comesTrue(within: 2) { text(of: editor) != "Pressed now" },
        "the pressed note takes keystrokes during its seal\n\(app.debugDescription)")
      app.typeKey("z", modifierFlags: .command)
      XCTAssertFalse(
        comesTrue(within: 2) { text(of: editor) != "Pressed now" },
        "the pressed note takes an undo during its seal\n\(app.debugDescription)")

      try release(.read) { $0["keyringBlob"] = ServerKeyring.unreadable }
      XCTAssertTrue(
        comesTrue(within: 60) { lock.exists && lock.isEnabled },
        "the press did not end over the editor\n\(app.debugDescription)")
      app.typeText("later")
      XCTAssertEqual(
        settledEditorText(editor, expected: "Pressed later"), "Pressed later",
        "the editor lost its focus or its selection to the press\n\(app.debugDescription)")
      app.typeKey("z", modifierFlags: .command)
      app.typeKey("z", modifierFlags: .command)
      XCTAssertTrue(
        comesTrue(within: 5) { isEmptyEditor(editor) },
        "what was typed before the press can no longer be undone\n\(app.debugDescription)")

      app.typeKey("z", modifierFlags: [.command, .shift])
      app.typeKey("z", modifierFlags: [.command, .shift])
      XCTAssertEqual(
        settledEditorText(editor, expected: "Pressed later"), "Pressed later",
        "Redo did not bring the text back\n\(app.debugDescription)")
      click(app.searchFields.firstMatch)
      app.typeKey("z", modifierFlags: .command)
      XCTAssertFalse(
        comesTrue(within: 2) { text(of: editor) != "Pressed later" },
        "an undo in the search field undid the note's text\n\(app.debugDescription)")
    }
  #endif

  /// The session keeps its setup password here: a press with it is what the swap refuses.
  func testARefusedLockPressOpensTheSheetAndSaysThePasswordChangedOnAnotherDevice() throws {
    let (app, setupScreenShown) = try setUpThroughSetupFlow()
    XCTAssertTrue(setupScreenShown, "setup screen did not appear\(app.debugDescription)")
    XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")

    XCTAssertTrue(waitUntilServed(through: 0, timeout: 30), "the setup's sync never ran")
    var state = try XCTUnwrap(readServerState(), "server state unreadable at the keyring swap")
    state["keyringBlob"] = try ServerKeyring.withAnotherPassword(state["keyringBlob"])
    try writeServerState(state)

    XCTAssertTrue(tapNewNote(app), "New Note is nowhere: neither the toolbar nor its overflow")
    XCTAssertTrue(waitForEditor(app).exists, "editor did not appear")
    let lock = app.buttons["LockToolbar"]
    XCTAssertTrue(
      lock.appears(within: 30),
      "Lock did not appear in the detail toolbar\(app.debugDescription)")
    click(lock)

    let sheetPassword = app.secureTextFields["Password"]
    XCTAssertTrue(
      sheetPassword.appears(within: 30),
      "the refused press opened no lock sheet\(app.debugDescription)")
    let sentence = app.staticTexts[
      "Your password was changed on another device. Enter that password to continue."
    ]
    XCTAssertTrue(
      sentence.appears(within: 30),
      "the sheet the refused press opened does not say the password changed on another device"
        + "\(app.debugDescription)")
    XCTAssertTrue(
      app.buttons["Cancel"].isEnabled, "the sheet of a refused press can no longer be left")
    click(app.buttons["Cancel"])
    XCTAssertTrue(showList(app), "list did not reappear")
    XCTAssertTrue(
      comesTrue(within: 30) { lockedRows(app).count == 0 },
      "the refused press sealed the note\(app.debugDescription)")
  }

  func testAChangeFromThePromptOpensTheSealedNoteAfterwards() throws {
    let fresh = try launchWithPasswordSetUp()
    let (lockedRow, lockToolbarShown, lockSheetShown, lockSheetButtonShown) =
      createAndLockNote(fresh, text: "Secret stash")
    XCTAssertTrue(
      lockToolbarShown, "Lock did not appear in the detail toolbar\n\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\n\(fresh.debugDescription)")
    XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")
    XCTAssertTrue(lockedRow.exists, "row did not show the locked state\n\(fresh.debugDescription)")
    fresh.terminate()

    let changed = try launchApp()
    XCTAssertTrue(changed.exists, "spawned app did not appear")
    let row = rowTextElement(changed, "Locked Note")
    XCTAssertTrue(row.appears(within: 30), "the locked row did not survive the relaunch")
    click(row)
    XCTAssertTrue(
      changed.secureTextFields["Password"].appears(within: 30),
      "the sealed note's detail did not prompt\n\(changed.debugDescription)")
    XCTAssertTrue(showList(changed), "list did not reappear")
    try submitChangePassword(changed, current: Self.password, new: "harbor window lamp")
    XCTAssertTrue(
      changed.buttons["ChangePasswordSubmit"].leaves(within: 60),
      "the form stayed up over the change\n\(changed.debugDescription)")

    click(row)
    let editor = changed.textViews.firstMatch
    XCTAssertTrue(
      editor.appears(within: 30),
      "the sealed note did not open after the change made from its prompt\n\(changed.debugDescription)"
    )
    XCTAssertFalse(
      changed.secureTextFields["Password"].exists,
      "the note still asked for the password after the change made it the session's password\n\(changed.debugDescription)"
    )
    let value = settledEditorText(editor, containing: "Secret stash")
    XCTAssertTrue(
      value.contains("Secret stash"),
      "the opened note is not the sealed one; editor value: \(value)")
  }

  #if os(iOS)
    func testALockedNoteTheSessionsPasswordCannotOpenAsksForItsPasswordAtOnceWithTheKeyringDamaged()
      throws
    {
      let fresh = try launchWithPasswordSetUp()
      let (_, lockToolbarShown, lockSheetShown, lockSheetButtonShown) = createAndLockNote(
        fresh, text: "Secret stash")
      XCTAssertTrue(
        lockToolbarShown, "Lock did not appear in the detail toolbar\(fresh.debugDescription)")
      XCTAssertTrue(lockSheetShown, "lock password sheet did not appear\(fresh.debugDescription)")
      XCTAssertTrue(lockSheetButtonShown, "Lock sheet button did not appear")

      XCTAssertNotNil(waitForTheLocksPush(), "the locked note never reached the fake server")

      // An hour older than the note just locked, so it is the list's second row.
      try addLockedNote(
        bytes: Self.arrivingLockedNoteBytes,
        updatedAt: Int(Date.now.timeIntervalSince1970 * 1000) - 3_600_000)
      pressHome(fresh)
      bringToFront(fresh)
      XCTAssertTrue(
        comesTrue(within: 30) { lockedRows(fresh).count == 2 },
        "the note locked under another password never reached this device\(fresh.debugDescription)")

      // The server's keyring no longer parses: opening the note needs none of it.
      var damaged = try XCTUnwrap(readServerState(), "server state unreadable at the keyring swap")
      damaged["keyringBlob"] = ServerKeyring.unreadable
      try writeServerState(damaged)
      click(lockedRows(fresh).element(boundBy: 1))
      let asked = fresh.staticTexts[
        "This note wasn't locked with your current password. Enter the password it was locked with."
      ]
      XCTAssertTrue(
        asked.appears(within: 30),
        "the refused open did not ask for the password the note was locked with\(fresh.debugDescription)"
      )
      let prompt = fresh.secureTextFields["Password"]
      XCTAssertTrue(
        prompt.appears(within: 30),
        "the sentence asked for a password and no field took it\(fresh.debugDescription)")
      click(prompt)
      prompt.typeText(Self.arrivingLockedNotePassword)
      click(fresh.buttons["Unlock"])
      let editor = fresh.textViews.firstMatch
      XCTAssertTrue(
        editor.appears(within: 30),
        "the password the note was locked with did not open it with the keyring damaged\(fresh.debugDescription)"
      )
      let value = settledEditorText(editor, containing: Self.arrivingLockedNoteText)
      XCTAssertTrue(
        value.contains(Self.arrivingLockedNoteText),
        "the opened note is not the arriving one; editor value: \(value)")
    }
  #endif

  #if os(iOS)
    /// One byte with the format of a locked note: bytes shorter than its header are another format's. The session holds
    /// the setup's password: one without it asks for a password before it looks at the note.
    func testANoteLockedInAnotherFormatSaysSoAndOffersItsRetry() throws {
      let (app, setupScreenShown) = try setUpThroughSetupFlow()
      XCTAssertTrue(setupScreenShown, "setup screen did not appear\n\(app.debugDescription)")
      XCTAssertTrue(isListShown(app, timeout: 30), "note list did not appear after setup")
      try addLockedNote(
        bytes: Data([3]).base64EncodedString(),
        updatedAt: Int(Date.now.timeIntervalSince1970 * 1000))
      pressHome(app)
      bringToFront(app)
      let row = app.staticTexts["Locked Note"]
      XCTAssertTrue(
        row.appears(within: 30),
        "the note of another format never reached this device\(app.debugDescription)")
      click(row)
      let sentence = app.staticTexts[
        "This note was locked by a newer version of Notes. Update Notes on this device to open it."
      ]
      XCTAssertTrue(
        sentence.appears(within: 30),
        "the open did not say the note is another format's\(app.debugDescription)")
      XCTAssertFalse(
        app.secureTextFields["Password"].exists,
        "a note no password opens asked for one\(app.debugDescription)")
      let retry = app.buttons["Unlock"]
      XCTAssertTrue(
        comesTrue(within: 30) { retry.exists && retry.isEnabled },
        "the failed open offers no way to try again\(app.debugDescription)")
      click(retry)
      // The sentence of the open before reads the same, so it is looked for once the press has taken it away.
      sleep(1)
      XCTAssertTrue(
        sentence.appears(within: 30),
        "the retried open did not say why it failed\(app.debugDescription)")
    }

    /// The session holds no password after a relaunch: what a typed one does to it shows at the next Lock press,
    /// which seals with the session's password or opens the sheet without one.
    func testATypedPasswordIsAdoptedOnlyOnceTheKeyringTakesIt() throws {
      let app = try launchWithPasswordSetUp()
      app.terminate()
      try addLockedNote(
        bytes: Self.arrivingLockedNoteBytes,
        updatedAt: Int(Date.now.timeIntervalSince1970 * 1000))
      let keyring = try XCTUnwrap(
        readServerState()?["keyringBlob"] as? String, "the server holds no keyring")

      let first = try launchApp()
      let row = first.staticTexts["Locked Note"]
      XCTAssertTrue(
        row.appears(within: 30),
        "the note locked under another password never arrived\(first.debugDescription)")
      click(row)
      let prompt = first.secureTextFields["Password"]
      XCTAssertTrue(prompt.appears(within: 30), "the locked note asked for no password")

      // No sync runs between the two writes: a sync would say the same sentence in the attention line.
      var state = try XCTUnwrap(readServerState(), "server state unreadable at the keyring swap")
      state["keyringBlob"] = ServerKeyring.unreadable
      try writeServerState(state)
      click(prompt)
      prompt.typeText("wrong password")
      click(first.buttons["Unlock"])
      let damaged = first.staticTexts[
        "The server's password record is damaged. Notes can't sync, lock, unlock or change a password until it is "
          + "repaired."
      ]
      XCTAssertTrue(
        damaged.appears(within: 30),
        "a typed password the keyring could not check did not say the record is damaged\(first.debugDescription)"
      )
      XCTAssertFalse(
        first.staticTexts["That password is incorrect. Try again."].exists,
        "a password nothing could check was called incorrect")
      state = try XCTUnwrap(readServerState(), "server state unreadable at the keyring's return")
      state["keyringBlob"] = keyring
      try writeServerState(state)

      XCTAssertTrue(showList(first), "list did not reappear")
      click(row)
      XCTAssertTrue(prompt.appears(within: 30), "the locked note asked for no password")
      click(prompt)
      prompt.typeText(Self.arrivingLockedNotePassword)
      click(first.buttons["Unlock"])
      XCTAssertTrue(
        first.textViews.firstMatch.appears(within: 30),
        "the note's own password did not open it")
      XCTAssertTrue(showList(first), "list did not reappear")
      createNote(first, text: "Plain")
      let lock = first.buttons["LockToolbar"]
      XCTAssertTrue(lock.appears(within: 30), "Lock did not appear over the plain note")
      click(lock)
      let sheetPassword = first.secureTextFields["Password"]
      XCTAssertTrue(
        sheetPassword.appears(within: 30),
        "the press sealed with no sheet: a note's password the keyring refuses became the session's"
          + "\(first.debugDescription)")
      XCTAssertFalse(
        first.staticTexts[
          "Your password was changed on another device. Enter that password to continue."
        ].exists,
        "the press tried a note's password the keyring refuses as the session's\(first.debugDescription)"
      )
      click(first.buttons["Cancel"])
      first.terminate()

      let second = try launchApp()
      let secondRow = second.staticTexts["Locked Note"]
      XCTAssertTrue(
        secondRow.appears(within: 30), "the locked note did not survive the relaunch")
      click(secondRow)
      let secondPrompt = second.secureTextFields["Password"]
      XCTAssertTrue(
        secondPrompt.appears(within: 30), "the locked note asked for no password")
      click(secondPrompt)
      secondPrompt.typeText(Self.password)
      click(second.buttons["Unlock"])
      XCTAssertTrue(
        second.staticTexts[
          "This note wasn't locked with your current password. Enter the password it was locked with."
        ].appears(within: 30),
        "the account's password at a note locked with another was not told apart from a wrong one"
          + "\(second.debugDescription)")
      click(secondPrompt)
      secondPrompt.typeText(Self.arrivingLockedNotePassword)
      click(second.buttons["Unlock"])
      XCTAssertTrue(
        second.textViews.firstMatch.appears(within: 30),
        "the note's own password did not open it")
      second.terminate()

      let third = try launchApp()
      let thirdRow = third.staticTexts["Locked Note"]
      XCTAssertTrue(
        thirdRow.appears(within: 30), "the locked note did not survive the relaunch")
      click(thirdRow)
      let thirdPrompt = third.secureTextFields["Password"]
      XCTAssertTrue(
        thirdPrompt.appears(within: 30), "the locked note asked for no password")
      click(thirdPrompt)
      thirdPrompt.typeText(Self.password)
      click(third.buttons["Unlock"])
      let editor = third.textViews.firstMatch
      XCTAssertTrue(
        editor.appears(within: 30),
        "the note opened with its own password while the session held the account's did not move to the "
          + "account's\(third.debugDescription)")
      XCTAssertTrue(
        settledEditorText(editor, containing: Self.arrivingLockedNoteText).contains(
          Self.arrivingLockedNoteText),
        "the opened note is not the moved one")
    }
  #endif
}
