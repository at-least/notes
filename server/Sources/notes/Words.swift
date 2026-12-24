/// What the program was asked for.
struct Words {
  static let usage = """
    notes [make-new-database] [--trial <database>]
      no word              serve \(databasePath) on \(listenHost):\(listenPort) until a signal
      make-new-database    make that database, empty, where no file is, and end
      --trial <database>   the same on this database in its place, and a server then listens on \(listenHost) at a port the
                           system picks, which its log says, and stops once its standard input ends too
    """

  private(set) var makesNewDatabase = false
  private(set) var trialDatabase: String?

  init?(_ words: [String]) {
    var rest = words[...]
    if rest.first == "make-new-database" {
      makesNewDatabase = true
      rest.removeFirst()
    }
    if rest.first == "--trial", rest.count == 2 {
      trialDatabase = rest.removeLast()
      rest.removeFirst()
    }
    guard rest.isEmpty else { return nil }
  }

  var database: String { trialDatabase ?? databasePath }

  /// The words that make a new database where these serve one.
  var newDatabaseCommand: String {
    "notes make-new-database" + (trialDatabase.map { " --trial \($0)" } ?? "")
  }
}
