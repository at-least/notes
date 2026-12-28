import Deployment
import Testing

/// The deployed database would be served otherwise, or a new one made in its place, whatever was asked.
@Test(arguments: [
  ["--version"], ["/tmp/copy.db"], ["make-new-database", "/tmp/copy.db"], ["--trial"],
  ["make-new-database", "--trial"], ["--trial", "/tmp/copy.db", "make-new-database"],
  ["--trial", "/tmp/copy.db", "/tmp/other.db"], [""],
  // A flag or nothing is no path: a database of that name would be made or served
  ["--trial", "--help"], ["--trial", "-h"], ["--trial", "--trial"], ["--trial", ""],
  ["make-new-database", "--trial", "--help"], ["make-new-database", "--trial", ""],
])
func wordsThatNotesDoesNotKnowAreRefused(words: [String]) {
  #expect(Words(words) == nil)
}

@Test(arguments: [
  ([], false, "/srv/db/notes/notes.db", 8790, "notes make-new-database"),
  (["make-new-database"], true, "/srv/db/notes/notes.db", 8790, "notes make-new-database"),
  (["--trial", "/a.db"], false, "/a.db", 0, "notes make-new-database --trial '/a.db'"),
  (
    ["make-new-database", "--trial", "/a.db"], true, "/a.db", 0,
    "notes make-new-database --trial '/a.db'"
  ),
])
func aTrialsDatabaseIsTheOneThatItsRefusalHasMade(
  given: [String], makes: Bool, database: String, port: Int, command: String
) throws {
  let words = try #require(Words(given))
  #expect(words.makesNewDatabase == makes)
  #expect(words.database == database)
  #expect(words.port == port)
  #expect(words.newDatabaseCommand == command)
}
