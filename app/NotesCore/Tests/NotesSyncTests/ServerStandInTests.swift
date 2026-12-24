import Foundation
import NotesSyncTestSupport
import Testing

/// A UI test writes the rows of the app's fake server by hand.
@Test func aServersFileInWhichTwoRowsHoldOneSeqIsRefused() throws {
  func file(seqs: [Int]) throws -> Data {
    let rows = seqs.enumerated().map { index, seq in
      (
        "0000000\(index)-0000-4000-8000-000000000000",
        ["version": 1, "seq": seq, "deleted": true, "updatedAt": 1] as [String: Any]
      )
    }
    return try JSONSerialization.data(
      withJSONObject: ["notes": Dictionary(uniqueKeysWithValues: rows)])
  }
  #expect(try JSONDecoder().decode(ServerStandIn.self, from: file(seqs: [1, 2])).notes.count == 2)
  #expect(throws: DecodingError.self) {
    try JSONDecoder().decode(ServerStandIn.self, from: file(seqs: [2, 2]))
  }
}
