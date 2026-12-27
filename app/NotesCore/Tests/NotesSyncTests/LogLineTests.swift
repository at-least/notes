import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSyncTestSupport
import OneSQLite
import Testing

@testable import NotesLog
@testable import NotesSync

/// What a line of the log holds of the values that it is given. That a `String` is none of them the compiler says, where
/// one is written into a line.
@Suite struct LogLineTests {
  private static let id = "0b8f3f0e-6f0e-4f43-8a39-0d9a4c1f7a11"

  /// An error of somebody else's, whose words quote what it was found in.
  private struct Quoting: Error {
    let found: String
  }

  private enum Named: String, Decodable {
    case one
  }

  @Test func theNumbersTheNamesAndTheIDsOfALineAreInIt() throws {
    let line: LogLine =
      "\(3) \(true) \(Duration.seconds(2)) \(#function as StaticString) \(id: Self.id) \(try SavedVersions(json: #"{"e1":2}"#))"
    #expect(
      line.text
        == "3 true 2.0 seconds theNumbersTheNamesAndTheIDsOfALineAreInIt() \(Self.id) {\"e1\":2}")
  }

  @Test func eachOfSeveralIDsIsInTheLineOnceAndNoneIsSaidToBeNone() {
    let other = "1" + Self.id.dropFirst()
    let line: LogLine = "\(ids: [other, Self.id, other]), \(ids: [])"
    #expect(line.text == "\(Self.id) \(other), none")
  }

  @Test func aTextThatIsNoIDAndNoEpochIsNotShownWhereOneIsToBe() {
    let line: LogLine =
      "\(id: NeverShown.text), \(ids: [NeverShown.text]), \(epoch: NeverShown.text)"
    #expect(NeverShown.shown(of: line) == [])
    let epoch = String(repeating: "0a", count: 16)
    #expect(("\(epoch: epoch)" as LogLine).text == epoch)
  }

  @Test func aKeyIsInALineByItsName() {
    let key = SymmetricKey(data: NeverShown.bytes)
    let line: LogLine = "\(idOf: key)"
    #expect(line.text == NotesCrypto.keyID(for: key))
    #expect(NeverShown.shown(of: line) == [])
  }

  /// Its type, domain and code tell which it is.
  @Test func anErrorOfSomebodyElsesIsInALineWithoutItsWords() {
    let quoting = Quoting(found: NeverShown.text)
    #expect(NeverShown.shown(of: quoting) != [])
    let line: LogLine = "\(quoting)"
    #expect(line.text.hasPrefix("Quoting ("))
    #expect(NeverShown.shown(of: line) == [])
  }

  /// An error of this app's, whose payload is a text from elsewhere.
  private struct Found: ErrorForTheLog {
    let found: String
    var lineInTheLog: LogLine { "found \(lengthOf: found)" }
  }

  @Test func anErrorForTheLogIsInALineByTheLineThatItGives() {
    let found = Found(found: NeverShown.text)
    #expect(NeverShown.shown(of: found) != [])
    #expect(("it failed: \(found)" as LogLine).text == "it failed: found a text of 8 bytes")
  }

  /// Each of this app's errors that carries a text, by what a line quotes of a text of no known form.
  @Test func anErrorOfThisAppsQuotesNoTextOfAnotherFormThanItIsToHave() throws {
    let text = NeverShown.text
    let errors: [any Error] = [
      NoteIDNotLowercase(id: text), LocalStoreError.pageWriteFoundNoNote(id: text),
      LocalStoreError.damagedColumn(.sent, id: text, length: 1),
      SyncEnd.undecryptable(id: text, versions: .none, editedAt: 1),
      RuledOutAnswer.rowOfAnotherNote(asked: text, named: text),
      RuledOutAnswer.pageNamingANoteTwice(note: text),
      RuledOutAnswer.rowCoveredByTheBaseOfAWaitingNote(note: text, base: .none, row: .none),
    ]
    for error in errors {
      #expect(NeverShown.shown(of: error) != [])
      #expect(NeverShown.shown(of: "\(error)" as LogLine) == [])
    }
  }

  @Test func theRefusalOfAnIDInCapitalsShowsIt() {
    let id = Self.id.uppercased()
    #expect(("\(NoteIDNotLowercase(id: id))" as LogLine).text.contains(id))
  }

  /// `EncodingError` quotes the value that it could not write, `DecodingError` what it read.
  @Test func anErrorOfTheCodersIsInALineWithoutItsWords() throws {
    let unwritten = #expect(throws: EncodingError.self) {
      try JSONEncoder().encode([NeverShown.text: Double.infinity])
    }
    let unread = #expect(throws: DecodingError.self) {
      try JSONDecoder().decode([String: Named].self, from: Data(#"{"tortoise":"tortoise"}"#.utf8))
    }
    let errors: [any Error] = [try #require(unwritten), try #require(unread)]
    for error in errors {
      #expect(NeverShown.shown(of: error) != [])
      #expect(NeverShown.shown(of: "\(error)" as LogLine) == [])
    }
  }

  @Test(.temporaryFolder) func anErrorOfTheDatabaseIsInALineWithItsSQLAndNoValue() async throws {
    let database = try SQLiteDatabase(path: tempStoreURL("values").path, file: .madeIfMissing)
    let refused = await #expect(throws: SQLiteError.self) {
      try await database.write { tx in
        try tx.execute("CREATE TABLE one (text TEXT CHECK (text = 'a'))")
        try tx.execute("INSERT INTO one (text) VALUES (\(NeverShown.text))")
      }
    }
    await closeAndSeeItClosed(database)
    let line: LogLine = "\(try #require(refused))"
    #expect(line.text.contains("INSERT INTO one"), "\(line)")
    #expect(NeverShown.shown(of: line) == [])
  }

  /// The read's error has the value itself in its payload.
  @Test(.temporaryFolder) func aFailedReadOfAColumnIsInALineWithItsNameAndNoValue() async throws {
    let database = try SQLiteDatabase(path: tempStoreURL("columns").path, file: .madeIfMissing)
    try await database.write { tx in
      try tx.execute("CREATE TABLE one (text TEXT, blob BLOB)")
      try tx.execute("INSERT INTO one VALUES (\(NeverShown.text), \(NeverShown.bytes))")
    }
    let ofTheText = await #expect(throws: SQLiteError.self) {
      try await database.read { tx in
        let _: Int? = try tx.row("SELECT text, blob FROM one")?["text"]
      }
    }
    let ofTheBlob = await #expect(throws: SQLiteError.self) {
      try await database.read { tx in
        let _: String? = try tx.row("SELECT text, blob FROM one")?["blob"]
      }
    }
    await closeAndSeeItClosed(database)
    for (error, column) in [(ofTheText, "text"), (ofTheBlob, "blob")] {
      let error = try #require(error)
      guard case .mismatch(_, _, _, let found) = error else {
        Issue.record("the read of the column \(column) ended as \(error)")
        continue
      }
      #expect(NeverShown.shown(of: found) != [])
      let line: LogLine = "\(error)"
      #expect(line.text.contains("column `\(column)`"), "\(line)")
      #expect(NeverShown.shown(of: line) == [])
    }
  }

  /// Whether a line may quote the texts of the case, which are SQL, names of the schema, paths and SQLite's own words. A
  /// case that a later version of the package adds does not compile here, and is looked at then.
  private func isLookedAt(_ error: SQLiteError) -> Bool {
    switch error {
    case .busy, .constraint, .failed, .noStatement, .severalStatements, .transactionControl,
      .connectionSetting, .nulInSQL, .notANumber, .handParameter, .valueNotAParameter,
      .valueOrdersNothing, .listTakenForOneValue, .wrongCall, .writeInRead, .writeOfWhatIsRead,
      .severalRows, .noRow, .noValue, .notOneColumn, .nothingInserted, .notAnInsert,
      .insertWithoutRowid, .notUTF8, .noSuchColumn, .ambiguousColumn, .mismatch, .dateOutOfRange,
      .transactionEnded, .closed, .timedOut, .rolledBack, .foreignKeyViolations, .noFile,
      .emptyFile, .logWithoutDatabase, .filesAreLost, .fileExists, .cannotOpen, .cannotWriteCopy:
      true
    }
  }

  @Test func everyErrorOfTheDatabaseIsInALineWithNoValueOfARow() {
    // Of all the cases this one alone has a value that a row held
    for value in [SQLiteValue.text(NeverShown.text), .blob(NeverShown.bytes)] {
      let error = SQLiteError.mismatch(column: "a", sql: "SELECT a", wanted: "Int", found: value)
      #expect(isLookedAt(error))
      #expect(NeverShown.shown(of: "\(error)" as LogLine) == [])
    }
  }

  @Test func aValueWhoseTypeAloneIsAskedForIsNotInTheLine() {
    let line: LogLine = "\(typeOf: NeverShown.text) \(typeOf: nil)"
    #expect(line.text == "String nothing")
  }

  @Test func aLongLineIsPartsThatAreTheWholeOfItInItsOrder() throws {
    let most = LogLine.mostBytesOfAPart
    #expect(("a line" as LogLine).parts == ["a line"])
    for word in ["word ", "語", "e\u{301}"] {
      let words = String(repeating: word, count: 2 * most / word.utf8.count + 1)
      let parts = ("\(path: URL(filePath: "/" + words))" as LogLine).parts
      #expect(parts.count == 3)
      var whole = ""
      for (number, part) in parts.enumerated() {
        let end = " (part \(number + 1) of 3 of this line)"
        #expect(part.hasSuffix(end), "\(part)")
        let piece = part.dropLast(end.count)
        #expect(piece.utf8.count <= most)
        whole += piece
      }
      #expect(whole == "/" + words)
    }
  }

  @Test func anAddressThatIsNoFilesIsNotInALine() throws {
    let address = try #require(URL(string: "https://notes.example.com/\(NeverShown.text)"))
    #expect(NeverShown.shown(of: "\(path: address)" as LogLine) == [])
    #expect(("\(path: URL(filePath: "/a/b"))" as LogLine).text == "/a/b")
  }
}
