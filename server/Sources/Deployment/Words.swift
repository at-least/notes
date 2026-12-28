import NotesStore

/// The one deployment's values, not settings: caddy is the only client, and it reaches the server on the loopback.
public let listenHost = "127.0.0.1"
/// These two are reached by a `Words` alone, `Words([])` where the deployed ones are meant: the compiler lets no other module
/// name them. That the program asks the `Words` it was started with, and neither writes `Words([])` nor one of the two
/// itself, which the compiler would take, is held by the gate's rule `the-deployed-values-by-the-words-given` (one-gate.json),
/// whose pattern is of the port and the root of the path below.
let listenPort = 8790
let databasePath = "/srv/db/notes/notes.db"

/// What the deployed program was asked for. It is no part of the program itself, so that the tests can ask what words come
/// to before they start it with them.
public struct Words: Sendable {
  public static let usage = """
    notes [make-new-database] [--trial <database>]
      no word              serve \(databasePath) on \(listenHost):\(listenPort) until a signal
      make-new-database    make that database, empty, where no file is, and end
      --trial <database>   the same on this database in its place, and a server then listens on \(listenHost) at a port the
                           system picks, which its log says, and stops once its standard input ends too
    """

  public private(set) var makesNewDatabase = false
  public private(set) var trialDatabase: String?

  public init?(_ words: [String]) {
    var rest = words[...]
    if rest.first == "make-new-database" {
      makesNewDatabase = true
      rest.removeFirst()
    }
    // A flag or nothing in the place of a path would be the name of a database
    if rest.first == "--trial", rest.count == 2, let path = rest.last, !path.isEmpty,
      !path.hasPrefix("-")
    {
      trialDatabase = rest.removeLast()
      rest.removeFirst()
    }
    guard rest.isEmpty else { return nil }
  }

  public var database: String { trialDatabase ?? databasePath }

  /// The port it listens on; 0 has the system pick one.
  public var port: Int { trialDatabase == nil ? listenPort : 0 }

  /// The command that makes a new database where these words serve one, as a shell takes it.
  public var newDatabaseCommand: String {
    "notes make-new-database" + (trialDatabase.map { " --trial \($0.asOneWordOfTheShell)" } ?? "")
  }
}
