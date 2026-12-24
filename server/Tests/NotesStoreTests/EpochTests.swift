import NotesStore
import Testing

@Test(arguments: ["e", "0", "z9", String(repeating: "a", count: 32)])
func aTextOfAnEpochsFormIsOne(text: String) throws {
  #expect(try Epoch(text).text == text)
}

/// A row saved under any other text could not be read back.
@Test(arguments: [
  "", "E1", "e-1", "e 1", "e\n", "é", "`", "{", "/", ":", String(repeating: "a", count: 33),
])
func anyOtherTextIsNoEpoch(text: String) {
  #expect(throws: NotAnEpoch.self) { try Epoch(text) }
}

@Test func anEpochThatIsMadeHasTheFormAndIsAnotherEachTime() throws {
  let made = Epoch.make()
  #expect(try Epoch(made.text) == made)
  #expect(made.text.utf8.count == 32)
  #expect(made != Epoch.make())
}
