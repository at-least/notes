import Testing

@testable import notes

/// The deployed database would be served otherwise, or a new one made in its place, whatever was asked.
@Test(arguments: [
  ["--version"], ["/tmp/copy.db"], ["make-new-database", "/tmp/copy.db"], ["--trial"],
  ["make-new-database", "--trial"], ["--trial", "/tmp/copy.db", "make-new-database"],
  ["--trial", "/tmp/copy.db", "/tmp/other.db"], [""],
])
func wordsThatNotesDoesNotKnowAreRefused(words: [String]) {
  #expect(Words(words) == nil)
}

@Test(arguments: [
  ([], false, "/srv/db/notes/notes.db", "notes make-new-database"),
  (["make-new-database"], true, "/srv/db/notes/notes.db", "notes make-new-database"),
  (["--trial", "/a.db"], false, "/a.db", "notes make-new-database --trial /a.db"),
  (
    ["make-new-database", "--trial", "/a.db"], true, "/a.db",
    "notes make-new-database --trial /a.db"
  ),
])
func aTrialsDatabaseIsTheOneThatItsRefusalHasMade(
  given: [String], makes: Bool, database: String, command: String
) throws {
  let words = try #require(Words(given))
  #expect(words.makesNewDatabase == makes)
  #expect(words.database == database)
  #expect(words.newDatabaseCommand == command)
}
