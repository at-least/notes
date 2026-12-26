import CryptoKit
import Foundation

@testable import NotesCrypto

/// The suite's derivations, at 100 rounds through NotesCrypto's internals: its public API takes the real count, and a
/// public declaration of this module may name a type only through a public import.
func cheapKeyring(masterKey: SymmetricKey, password: Password) throws -> Data {
  try NotesCrypto.makeKeyring(masterKey: masterKey, password: password, iterations: 100)
}

func cheapLockedNoteKey(password: Password) throws -> LockedNoteKey {
  try NotesCrypto.makeLockedNoteKey(password: password, form: .note, iterations: 100)
}

func cheapLockedNoteKey(password: Password, toReseal locked: LockedNote) throws -> LockedNoteKey {
  try NotesCrypto.makeLockedNoteKey(password: password, form: locked.knownForm(), iterations: 100)
}
