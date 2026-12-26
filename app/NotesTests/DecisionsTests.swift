import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesLog
import NotesSync
import Security
import Testing

@testable import Notes_iOS

@Suite
struct DecisionsTests {
  private let key = SymmetricKey(data: Data((0..<32).map(UInt8.init)))
  private let keyring = KeyringResponse(version: 2, blob: Data([0x01]))
  private let unreadForm = NotesCrypto.Error.unsupportedBlobFormat(
    found: "the format byte 0x05", reads: "0x01")

  @Test func anOpenCopyLocksAgainAtOnceWhateverTheSessionHolds() {
    #expect(Decisions.lockRoute(noteIsOpen: true, verifiedPassword: nil) == .relock)
    #expect(Decisions.lockRoute(noteIsOpen: true, verifiedPassword: "pw") == .relock)
  }

  @Test func aPlainNoteSealsWithTheVerifiedPasswordOrAsksForOne() {
    #expect(
      Decisions.lockRoute(noteIsOpen: false, verifiedPassword: "pw") == .sealWithVerified("pw"))
    #expect(Decisions.lockRoute(noteIsOpen: false, verifiedPassword: nil) == .sheet)
  }

  @Test func aSealInFlightOrASheetHoldsTheLockButtonWhateverIsSelectedAndAFailedPressDoesNot() {
    let free = [Seal?.none, .refused(noteID: "a", failure: .couldNotLock)].map {
      Decisions.takesLockPress(canLock: true, seal: $0)
    }
    #expect(free == [true, true])
    let held = [Seal.pressing(noteID: "a"), .sheet(LockSheet(noteID: "a"))].map {
      Decisions.takesLockPress(canLock: true, seal: $0)
    }
    #expect(held == [false, false])
    #expect(Decisions.takesLockPress(canLock: false, seal: nil) == false)
  }

  @Test
  func theLockedLookStandsForASealHereOrARelockWhileTheSessionHoldsThePasswordAndNoOtherIsAskedFor()
  {
    let working = LockedLine(failure: nil, isWorking: true)
    #expect(
      Decisions.lockedDetail(LockedState(), isSealedHere: true, hasPassword: true, isOpening: true)
        == .lockedLook(working))
    #expect(
      Decisions.lockedDetail(
        LockedState(isRelocked: true), isSealedHere: false, hasPassword: true, isOpening: false)
        == .lockedLook(LockedLine()))
    #expect(
      Decisions.lockedDetail(LockedState(), isSealedHere: false, hasPassword: true, isOpening: true)
        == .opening(working))
    #expect(
      Decisions.lockedDetail(
        LockedState(), isSealedHere: true, hasPassword: false, isOpening: false)
        == .prompt(LockedLine()))
    #expect(
      Decisions.lockedDetail(
        LockedState(failure: .wrongPassword), isSealedHere: false, hasPassword: false,
        isOpening: false)
        == .prompt(LockedLine(failure: .wrongPassword)))
  }

  @Test func aNoteLockedWithAnotherPasswordAsksForItThoughTheSessionHoldsItsOwn() {
    #expect(
      Decisions.lockedDetail(
        LockedState(failure: .lockedWithAnotherPassword, asksForPassword: true), isSealedHere: true,
        hasPassword: true, isOpening: false)
        == .prompt(LockedLine(failure: .lockedWithAnotherPassword)))
  }

  @Test func aKeyRoutesStraightToTheNotesWithNoKeyringRead() {
    #expect(Decisions.unlockPrompt(after: .key(key)) == nil)
  }

  @Test func noKeyAsksUnderTheFirstDevicesPromptAndNoKeychainSentence() {
    #expect(
      Decisions.unlockPrompt(after: .notFound)
        == UnlockPrompt(prompt: .unlockFirstDevicePrompt, keychainFailure: nil))
  }

  @Test func aKeychainReadThatFailedAsksForThePasswordAndKeepsItsSentenceForTheRedLine() {
    #expect(
      Decisions.unlockPrompt(after: .failed(errSecInteractionNotAllowed))
        == UnlockPrompt(prompt: .unlockPasswordPrompt, keychainFailure: .unlockKeychainUnreadable))
  }

  @Test func theRecordRoutesADeviceWithNoKeyAndTheNoConnectionScreenCarriesThePromptAndItsSentence()
  {
    for prompt: UnlockPrompt in [.firstDevice, .keychainUnreadable] {
      #expect(
        Decisions.route(after: .present(keyring, epoch: "e1"), prompt: prompt)
          == .unlock(prompt, keyring))
      #expect(
        Decisions.route(after: .absent, prompt: prompt) == .setup,
        "never set up, or wiped")
      #expect(
        Decisions.route(after: .missing(.unreachable), prompt: prompt)
          == .noConnection(prompt, says: .noConnectionScreen))
      #expect(
        Decisions.route(after: .missing(.sayingNothing), prompt: prompt)
          == .noConnection(prompt, says: .noConnectionScreen))
      #expect(
        Decisions.route(after: .missing(.otherForm), prompt: prompt)
          == .noConnection(prompt, says: .otherForm))
    }
  }

  @Test func aRefusedKeyringIsThePasswordsSentenceAndAnUnreadableOneNamesTheRecord() {
    #expect(
      Decisions.keyringFailure(NotesCrypto.Error.authenticationFailed, failed: .couldNotLock)
        == .wrongPassword)
    #expect(
      Decisions.keyringFailure(unreadForm, failed: .couldNotLock)
        == .keyringUnusable
    )
    #expect(
      Decisions.keyringFailure(NotesCrypto.Error.kdfFailed(-1), failed: .couldNotLock)
        == .couldNotLock)
  }

  let endsSaying: [(SealEnd, Message)] = [
    (.unreachable, .noConnectionToLock), (.otherForm, .otherForm), (.damaged, .keyringUnusable),
    (.failed, .couldNotLock),
  ]

  @Test func aSealEndsOnAReadOfTheRecordThatFailed() {
    #expect(Decisions.sealEnd(.unreachable) == .unreachable)
    #expect(Decisions.sealEnd(.otherForm) == .otherForm)
    #expect(Decisions.sealEnd(.sayingNothing) == .failed)
    #expect(
      Decisions.sealEnd(verificationFailed: NotesCrypto.Error.authenticationFailed) == .refused)
    #expect(
      Decisions.sealEnd(verificationFailed: unreadForm) == .damaged)
    #expect(Decisions.sealEnd(verificationFailed: NotesCrypto.Error.kdfFailed(-1)) == .failed)
  }

  @Test
  func
    aSealsFailureIsSaidInTheSheetForATypedPasswordAndOnThePressForTheSessionsAndKeepsThePassword()
  {
    for (end, message) in endsSaying {
      for selected in ["a", "b"] {
        #expect(
          Decisions.sealOutcome(end, of: "a", password: .typed("typed"), selectedID: selected)
            == .init(
              password: .keep, seal: .sheet(LockSheet(noteID: "a", failure: message)), sync: .none))
        #expect(
          Decisions.sealOutcome(end, of: "a", password: .session("held"), selectedID: selected)
            == .init(password: .keep, seal: .refused(noteID: "a", failure: message), sync: .none))
      }
    }
  }

  @Test func aSealThatFailsOverAnotherDevicesLockSaysWhereTheTextStands() {
    #expect(
      Decisions.sealOutcome(
        .failedOverAnotherLock, of: "a", password: .session("held"), selectedID: "a")
        == .init(
          password: .keep, seal: .refused(noteID: "a", failure: .lockedElsewhereFirst), sync: .none)
    )
  }

  @Test func aRecordRefusingATypedPasswordSaysItInTheSheetAndKeepsTheSessionsPassword() {
    #expect(
      Decisions.sealOutcome(.refused, of: "a", password: .typed("typed"), selectedID: "a")
        == .init(
          password: .keep, seal: .sheet(LockSheet(noteID: "a", failure: .wrongPassword)),
          sync: .none))
  }

  @Test
  func aRecordRefusingTheSessionsPasswordDropsItAndAsksInASheetOverItsNoteOrOnThePressOfANoteLeft()
  {
    #expect(
      Decisions.sealOutcome(.refused, of: "a", password: .session("held"), selectedID: "a")
        == .init(
          password: .stale("held"),
          seal: .sheet(LockSheet(noteID: "a", failure: .changedElsewhere)), sync: .none))
    #expect(
      Decisions.sealOutcome(.refused, of: "a", password: .session("held"), selectedID: "b")
        == .init(
          password: .stale("held"), seal: .refused(noteID: "a", failure: .changedElsewhere),
          sync: .none),
      "no sheet opens over another note")
  }

  @Test
  func aSealThatSealedAdoptsATypedPasswordAndSyncsSoonAndOneThatFoundNothingEndsSilent() {
    let edits: [(KeyPassword, PasswordEdit)] = [
      (.typed("pw"), .adopt("pw")), (.session("pw"), .keep),
    ]
    for (password, edit) in edits {
      #expect(
        Decisions.sealOutcome(.sealed, of: "a", password: password, selectedID: "a")
          == .init(password: edit, seal: nil, sync: .soon),
        "a seal replaces a password the session holds, or puts back one it dropped")
      #expect(
        Decisions.sealOutcome(.gone, of: "a", password: password, selectedID: "a")
          == .init(password: .keep, seal: nil, sync: .none))
    }
  }

  @Test func aSealIsWrittenOnlyUnderAPasswordTheSessionStillHoldsOrATypedOneWhereItHoldsNone() {
    for password: KeyPassword in [.typed("pw"), .session("pw")] {
      #expect(Decisions.sealsUnder(password, held: "pw"))
      #expect(!Decisions.sealsUnder(password, held: "changed"))
    }
    #expect(Decisions.sealsUnder(.typed("pw"), held: nil))
    #expect(!Decisions.sealsUnder(.session("pw"), held: nil), "the session dropped it as stale")
  }

  /// One password has one key however its accents were typed (NotesCrypto), so it is one to the session too.
  @Test func aPasswordIsTheSessionsHoweverItsAccentsWereTyped() {
    let (whole, inParts): (Password, Password) = ("caf\u{E9}", "cafe\u{301}")
    for password: KeyPassword in [.typed(inParts), .session(inParts)] {
      #expect(Decisions.sealsUnder(password, held: whole))
    }
    #expect(PasswordEdit.stale(inParts).applied(to: whole) == nil)
  }

  @Test(arguments: [
    (PasswordEdit.keep, "held" as Password?, "held" as Password?), (.keep, nil, nil),
    (.set("new"), "held", "new"),
    (.adopt("typed"), nil, "typed"), (.adopt("typed"), "held", "held"), (.drop, "held", nil),
    (.stale("held"), "held", nil), (.stale("old"), "held", "held"),
  ])
  func aPasswordEditAdoptsOnlyIntoAnEmptySessionAndAStaleOneDropsOnlyThePasswordItNames(
    edit: PasswordEdit, held: Password?, after: Password?
  ) {
    #expect(edit.applied(to: held) == after)
  }

  @Test
  func aReadThatFailedSaysTheServerIsOutOfReachOrOfAnotherFormAndAnyOtherFailureSaysNothing() {
    #expect(Decisions.missingRecord(readFailed: NotesAPIError.network) == .unreachable)
    #expect(
      Decisions.missingRecord(readFailed: NotesAPIError.untrustedServer(code: -1202))
        == .unreachable)
    #expect(Decisions.missingRecord(readFailed: NotesAPIError.otherForm) == .otherForm)
    #expect(
      Decisions.missingRecord(readFailed: NotesAPIError.serverError(500)) == .sayingNothing
    )
    #expect(
      Decisions.missingRecord(readFailed: NotesAPIError.badResponse) == .sayingNothing)
  }

  @Test func aServerOfAnotherFormIsNotSaidToBeOutOfReach() {
    #expect(Decisions.noConnectionTitle(over: .otherForm) == .cantUseServer)
    #expect(Decisions.noConnectionTitle(over: .noConnectionScreen) == .cantReachServer)
  }

  @Test func onlyARefusedKeyringSaysThePasswordIsStaleAndOnlyADamagedOneSaysItIsUnusable() {
    #expect(
      Decisions.keyringCheck(unwrapFailed: NotesCrypto.Error.authenticationFailed) == .refuses)
    #expect(
      Decisions.keyringCheck(unwrapFailed: unreadForm) == .unusable)
    #expect(Decisions.keyringCheck(unwrapFailed: NotesCrypto.Error.kdfFailed(-1)) == .unknown)
  }

  @Test func aKeyringPutThatFailedSaysWhyOnceTheReadSaysNothingLanded() {
    for (putError, sentence) in [
      (NotesAPIError.network, Message.noConnection), (.otherForm, .otherForm),
      (.serverError(500), .couldNotChangePassword), (.badResponse, .couldNotChangePassword),
    ] {
      #expect(
        Decisions.lostPutFailure(putError: putError, keyring: .opens) == nil, "the PUT was taken")
      for keyring: Decisions.KeyringCheck in [
        .refuses, .unusable, .unreachable, .otherForm, .unknown,
      ] {
        #expect(
          Decisions.lostPutFailure(putError: putError, keyring: keyring)
            == sentence)
      }
    }
  }

  @Test func anUnknownFormatKeepsTheTypingAndEverythingElseRefusesThePassword() {
    #expect(Decisions.openEnd(refusedBy: unreadForm) == .unreadable)
    #expect(Decisions.openEnd(refusedBy: NotesCrypto.Error.authenticationFailed) == .wrongPassword)
    #expect(Decisions.openEnd(refusedBy: NotesCrypto.Error.kdfFailed(-1)) == .wrongPassword)
  }

  @Test(arguments: [
    (OpenEnd.moved, Message.couldNotUnlock), (.unreadable, .unlockNoteUnreadable),
    (.rowUnreadable, .couldNotUnlock),
    (.wrongPassword, .wrongPassword), (.unconfirmed(.noConnection), .noConnection),
  ])
  func anOpenThatKeptNoCopySaysItsOwnEndOverTheLockedState(end: OpenEnd, sentence: Message) {
    #expect(
      Decisions.openOutcome(end, standing: LockedState(isRelocked: true))
        == .init(password: .keep, locked: LockedState(failure: sentence, isRelocked: true)))
  }

  @Test
  func anOpenThatOpenedDropsTheLockedStateAndOneThatFoundNoRowOrThisDevicesLockLeavesItAsItStood() {
    let standing = LockedState(failure: nil, asksForPassword: true)
    #expect(
      Decisions.openOutcome(.opened, standing: standing) == .init(password: .keep, locked: nil))
    for end in [OpenEnd.gone, .lockedHere] {
      #expect(
        Decisions.openOutcome(end, standing: standing) == .init(password: .keep, locked: standing))
    }
  }

  @Test
  func aRefusalOfAPasswordTheRecordTakesAsksForThePasswordTheNoteWasLockedWithAndAdoptsATypedOne() {
    let asks = LockedState(failure: .lockedWithAnotherPassword, asksForPassword: true)
    #expect(
      Decisions.openOutcome(.refused(adopting: nil), standing: LockedState())
        == .init(password: .keep, locked: asks))
    #expect(
      Decisions.openOutcome(.refused(adopting: "typed"), standing: LockedState())
        == .init(password: .adopt("typed"), locked: asks))
    #expect(
      Decisions.openOutcome(.refused(adopting: "typed"), standing: nil)
        == .init(password: .adopt("typed"), locked: nil),
      "a note left meanwhile keeps no state, and the password the record took is adopted all the same"
    )
  }

  @Test(arguments: [
    (KeyPassword.typed("pw"), Decisions.KeyringCheck.opens, PasswordEdit.adopt("pw")),
    (.typed("pw"), .refuses, .keep),
    (.typed("pw"), .unusable, .keep), (.typed("pw"), .unreachable, .keep),
    (.typed("pw"), .otherForm, .keep), (.typed("pw"), .unknown, .keep),
    (.session("pw"), .refuses, .stale("pw")), (.session("pw"), .opens, .keep),
    (.session("pw"), .unusable, .keep),
    (.session("pw"), .unreachable, .keep), (.session("pw"), .otherForm, .keep),
    (.session("pw"), .unknown, .keep),
  ])
  func aRecordCheckAdoptsATypedPasswordItOpensUnderAndDropsTheSessionsOwnItRefusesAndElseLeavesIt(
    password: KeyPassword, check: Decisions.KeyringCheck, edit: PasswordEdit
  ) {
    #expect(Decisions.passwordAfterCheck(check, of: password) == edit)
  }

  @Test(arguments: [
    (Decisions.KeyringCheck.opens, OpenEnd.refused(adopting: "typed")), (.refuses, .wrongPassword),
    (.unknown, .unconfirmed(.couldNotUnlock)), (.unusable, .unconfirmed(.keyringUnusable)),
    (.unreachable, .unconfirmed(.noConnection)), (.otherForm, .unconfirmed(.otherForm)),
  ])
  func aTypedPasswordTheNoteRefusesIsIncorrectOnlyWhenTheKeyringRefusesItToo(
    check: Decisions.KeyringCheck, end: OpenEnd
  ) {
    #expect(Decisions.typedOpenRefusal(keyring: check, typed: "typed") == end)
  }

  /// The line that says how an open ended has nothing else that tells one cause from another.
  @Test func eachEndOfARefusedOpenHasANameOfItsOwnInTheLog() {
    let checks: [Decisions.KeyringCheck] = [
      .opens, .refuses, .unusable, .unreachable, .otherForm, .unknown,
    ]
    let names = checks.map {
      Decisions.typedOpenRefusal(keyring: $0, typed: "typed").nameInTheLog.description
    }
    #expect(Set(names).count == checks.count, "\(names)")
    let unnamed = OpenEnd.unconfirmed(.tryAgain).nameInTheLog.description
    #expect(!names.contains(unnamed), "\(names)")
    #expect(!names.contains("unconfirmed"), "\(names)")
    #expect(unnamed.contains("no name in the log"))
  }

  @Test func aChangeEndsOnAReadOfTheRecordThatFailed() {
    #expect(Decisions.changeEnd(.unreachable) == .failed(.noConnection))
    #expect(Decisions.changeEnd(.otherForm) == .failed(.otherForm))
    #expect(Decisions.changeEnd(.sayingNothing) == .failed(.couldNotChangePassword))
  }

  @Test(arguments: [
    (
      ChangeEnd.recordTook(new: "new"),
      Decisions.ChangeOutcome(
        password: .set("new"), isWorking: true, closesForm: false, failure: nil, sync: .none)
    ),
    (
      .finished,
      .init(password: .keep, isWorking: false, closesForm: true, failure: nil, sync: .soon)
    ),
    (
      .serverWithoutTheNotes,
      .init(
        password: .keep, isWorking: false, closesForm: false, failure: .serverWithoutTheNotes,
        sync: .atOnce)
    ),
    (
      .failed(.wrongPassword),
      .init(
        password: .keep, isWorking: false, closesForm: false, failure: .wrongPassword, sync: .none)
    ),
    (
      .beaten,
      .init(
        password: .drop, isWorking: false, closesForm: false, failure: .changedElsewhere,
        sync: .none)
    ),
  ])
  func aChangeEndsAsItsEndSays(end: ChangeEnd, outcome: Decisions.ChangeOutcome) {
    #expect(Decisions.changeOutcome(end) == outcome)
  }

  @Test
  func theDetailOfALockedRowStartsFreshOrKeepsWhatStandsAndTheSessionOpensWhatItDidNotSealOrRelock()
  {
    func setup(
      isLocked: Bool = true, hasCopy: Bool = false, standing: LockedState? = nil,
      isSealedHere: Bool = false,
      hasPassword: Bool = true, isOpening: Bool = false
    ) -> Decisions.DetailSetup {
      Decisions.detailSetup(
        isLocked: isLocked, hasCopy: hasCopy, standing: standing, isSealedHere: isSealedHere,
        hasPassword: hasPassword, isOpening: isOpening)
    }
    #expect(setup(isLocked: false) == .init(state: nil, startsOpen: false))
    #expect(
      setup(hasCopy: true) == .init(state: nil, startsOpen: false), "an open copy gets the editor")
    #expect(setup() == .init(state: LockedState(), startsOpen: true))
    #expect(setup(hasPassword: false) == .init(state: LockedState(), startsOpen: false))
    #expect(
      setup(isSealedHere: true) == .init(state: LockedState(), startsOpen: false), "sealed here")
    #expect(
      setup(isOpening: true) == .init(state: LockedState(), startsOpen: false), "already opening")
    let relocked = LockedState(isRelocked: true)
    #expect(setup(standing: relocked) == .init(state: relocked, startsOpen: false), "relocked")
    #expect(
      setup(isLocked: false, standing: relocked) == .init(state: nil, startsOpen: false),
      "a plain row has none")
  }

  @Test func theLockedStateOfAnEarlierAttemptStandsWithItsSentenceAndOpensNothingAgain() {
    let earlier = LockedState(failure: .couldNotUnlock)
    #expect(
      Decisions.detailSetup(
        isLocked: true, hasCopy: false, standing: earlier, isSealedHere: false, hasPassword: true,
        isOpening: false)
        == .init(state: earlier, startsOpen: false))
    let asks = LockedState(failure: nil, asksForPassword: true)
    #expect(
      Decisions.detailSetup(
        isLocked: true, hasCopy: false, standing: asks, isSealedHere: false, hasPassword: true,
        isOpening: false)
        == .init(state: asks, startsOpen: false))
  }

  @Test(arguments: [
    (StoreRefusal.create, Message.couldNotCreate), (.delete, .couldNotDelete),
    (.discard, .couldNotDelete), (.read, .couldNotRead),
  ])
  func aStoreRefusalsSentenceFollowsItsKind(refusal: StoreRefusal, message: Message) {
    #expect(refusal.message == message)
  }

  @Test(arguments: [
    ([StoreRefusal.delete, .create, .read], true, false, Message.couldNotUndo as Message?),
    ([.delete, .create, .read], false, false, .couldNotCreate),
    ([.create, .delete, .read], false, true, .couldNotDelete),
    ([.create, .discard, .read], false, false, .couldNotDelete),
    ([.read], false, false, .couldNotRead),
    ([.read], false, true, nil), ([], false, false, nil),
  ])
  func anUndosRefusalIsSaidFirstThenTheNewestPressesThenARead(
    refusals: [StoreRefusal], isUndoRefused: Bool, isNoteOpen: Bool, said: Message?
  ) {
    #expect(
      Decisions.refusalSaidFirst(refusals, isUndoRefused: isUndoRefused, isNoteOpen: isNoteOpen)
        == said)
  }

  @Test(arguments: [
    ("b", ["a", "b", "c"], "b" as String?, "c"), ("a", ["a", "b", "c"], "a", "b"),
    ("c", ["a", "b", "c"], "c", "b"),
    ("a", ["a"], "a", nil), ("x", ["x", "y"], "x", "y"), ("b", ["a", "b", "c"], nil, nil),
    ("hidden by the search", ["a", "b"], "hidden by the search", nil),
    ("b", ["a", "b", "c"], "a", nil),
  ])
  func deletingTheSelectedNoteSelectsTheNoteNowAtItsPlace(
    deleted: String, visible: [String], selected: String?, expected: String?
  ) {
    #expect(
      Decisions.selectionAfterDelete(deletedID: deleted, in: visible, selectedID: selected)
        == expected)
  }

  @Test func onlyAPasswordTheNoteOrTheKeyringRefusedEmptiesTheFieldItWasTypedIn() {
    #expect(Message.wrongPassword.clearsTypedPassword)
    #expect(Message.lockedWithAnotherPassword.clearsTypedPassword)
    for kept: Message in [
      .changedElsewhere, .noConnection, .otherForm, .noConnectionToLock, .couldNotLock,
      .lockedElsewhereFirst, .couldNotChangePassword,
      .couldNotSetUp, .keyringUnusable, .unlockNoteUnreadable, .changeNotFinished,
      .unlockKeychainUnreadable, .unlockPasswordPrompt, .couldNotUnlock,
      .changedLeftNotes(LeftNotes(ofAKnownForm: [1]), now: 2, locale: english, calendar: utc),
    ] {
      #expect(!kept.clearsTypedPassword)
    }
  }

  private let english = Locale(identifier: "en_US")
  private let german = Locale(identifier: "de_DE")
  private var utc: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    return calendar
  }

  private let now = 1_700_000_000_000 + 86_400_000 * 60

  @Test func theLeftNotesSentenceNamesOneRowByTheDateItsRowShows() {
    let edited = 1_700_000_000_000
    #expect(
      Message.changedLeftNotes(
        LeftNotes(ofAKnownForm: [edited]), now: now, locale: english, calendar: utc
      ).text
        == "Notes changed the password. One locked note still has the password it was locked with: the one last "
        + "edited 2 months ago. To move it to the new password, open it with that password.")
    #expect(
      Message.changedLeftNotes(
        LeftNotes(ofAKnownForm: [edited]), now: now, locale: german, calendar: utc
      ).text
        == "Notes changed the password. One locked note still has the password it was locked with: the one last "
        + "edited vor 2 Monaten. To move it to the new password, open it with that password.")
  }

  @Test func theLeftNotesSentenceNamesManyRowsOldestFirst() {
    let older = 1_700_000_000_000
    let newer = older + 86_400_000 * 40
    #expect(
      Message.changedLeftNotes(
        LeftNotes(ofAKnownForm: [newer, older]), now: now, locale: english, calendar: utc
      )
      .text
        == "Notes changed the password. 2 locked notes still have the password they were locked with: the ones "
        + "last edited 2 months ago, 2 weeks ago. To move them to the new password, open each with that "
        + "password.")
  }

  private static let older = 1_700_000_000_000
  private static let newer = older + 86_400_000 * 40

  @Test(arguments: [
    (
      LeftNotes(ofALaterForm: [older]),
      "Notes changed the password. One locked note was locked by a newer version of Notes and still has the password it was locked with: the one last edited 2 months ago. Update Notes on this device to open it."
    ),
    (
      LeftNotes(ofALaterForm: [newer, older]),
      "Notes changed the password. 2 locked notes were locked by a newer version of Notes and still have the password they were locked with: the ones last edited 2 months ago, 2 weeks ago. Update Notes on this device to open them."
    ),
    (
      LeftNotes(ofAKnownForm: [newer], ofALaterForm: [older]),
      "Notes changed the password. One locked note still has the password it was locked with: the one last edited 2 weeks ago. To move it to the new password, open it with that password. One locked note was locked by a newer version of Notes and still has the password it was locked with: the one last edited 2 months ago. Update Notes on this device to open it."
    ),
    (
      LeftNotes(ofAKnownForm: [newer, older], ofALaterForm: [newer, older]),
      "Notes changed the password. 2 locked notes still have the password they were locked with: the ones last edited 2 months ago, 2 weeks ago. To move them to the new password, open each with that password. 2 locked notes were locked by a newer version of Notes and still have the password they were locked with: the ones last edited 2 months ago, 2 weeks ago. Update Notes on this device to open them."
    ),
  ])
  func theLeftNotesSentenceTellsThoseThatOnlyANewerNotesOpensByThemselves(
    left: LeftNotes, sentence: String
  ) {
    #expect(
      Message.changedLeftNotes(left, now: now, locale: english, calendar: utc).text == sentence)
  }

  @Test(arguments: [
    (
      false, nil as UnseenChangeEnd?, SyncStatus.idle, nil as Message?, false, [] as [Int], false,
      nil as AttentionLine?
    ),
    (false, nil, .needsUnlock, nil, false, [], false, nil),
    (
      false, nil, .serverWithoutTheNotes(.noKeyring), .couldNotDelete, true, [7], true,
      .serverWithoutTheNotes
    ),
    (
      false, nil, .failed("stopped"), .couldNotDelete, true, [], true,
      .sync("stopped", needsAction: true)
    ),
    (
      false, nil, .retrying("later"), .couldNotDelete, true, [], true,
      .sync("later", needsAction: false)
    ),
    (false, nil, .idle, .couldNotUndo, true, [], true, .storeFailure(.couldNotUndo)),
    (false, nil, .needsUnlock, .couldNotCreate, false, [], false, .storeFailure(.couldNotCreate)),
    (false, nil, .idle, .couldNotDelete, false, [7], false, .storeFailure(.couldNotDelete)),
    (false, nil, .failed("stopped"), nil, true, [7], false, .sync("stopped", needsAction: true)),
    (false, nil, .retrying("later"), nil, false, [7], false, .sync("later", needsAction: false)),
    (false, nil, .idle, nil, true, [7], true, .changeNotFinished),
    (false, nil, .idle, nil, false, [7], true, .leftNotes(LeftNotes(ofAKnownForm: [7]))),
    (false, nil, .idle, nil, false, [7], false, .leftNotes(LeftNotes(ofAKnownForm: [7]))),
    (false, nil, .idle, nil, false, [], true, .undoOffer),
    (true, nil, .failed("stopped"), .couldNotDelete, true, [7], true, .changedBeforeDelete),
    (true, .failed(.noConnection), .idle, nil, false, [], false, .changedBeforeDelete),
    (
      false, .failed(.noConnection), .failed("stopped"), .couldNotDelete, true, [7], true,
      .changeFailed(.noConnection)
    ),
    (
      false, .failed(.noConnection), .serverWithoutTheNotes(.noKeyring), .couldNotDelete, true, [7],
      true, .serverWithoutTheNotesAndChangeFailed(.noConnection)
    ),
    (
      false, .finished, .serverWithoutTheNotes(.noKeyring), nil, false, [], false,
      .serverWithoutTheNotes
    ),
    (
      false, .finished, .retrying("later"), nil, false, [], false,
      .sync("later", needsAction: false)
    ),
    (false, .finished, .idle, nil, true, [], false, .changeNotFinished),
    (false, .finished, .idle, nil, false, [7], false, .leftNotes(LeftNotes(ofAKnownForm: [7]))),
    (false, .finished, .idle, nil, false, [], true, .passwordChanged),
  ])
  func
    theAttentionLineShowsTheChangedNoteThenAFailedChangeThenTheSyncTheRefusalTheKeptCommitTheLeftNotesAFinishedChangeAndTheOffer(
      changed: Bool, unseen: UnseenChangeEnd?, status: SyncStatus, refusal: Message?,
      keptCommit: Bool, left: [Int],
      offered: Bool,
      expected: AttentionLine?
    )
  {
    #expect(
      AttentionLine(
        isChangedBeforeDelete: changed, unseenChangeEnd: unseen, status: status,
        listFailure: refusal,
        changeNotFinished: keptCommit,
        leftNotes: LeftNotes(ofAKnownForm: left),
        isUndoOffered: offered) == expected)
  }

  @Test func theErrorVoiceIsForASyncThatNeedsActionARefusalAndALeftNotesSentence() {
    #expect(AttentionLine.sync("stopped", needsAction: true).isError)
    #expect(AttentionLine.changedBeforeDelete.isError)
    #expect(AttentionLine.serverWithoutTheNotes.isError)
    #expect(AttentionLine.serverWithoutTheNotesAndChangeFailed(.wrongPassword).isError)
    #expect(AttentionLine.changeFailed(.wrongPassword).isError)
    #expect(!AttentionLine.passwordChanged.isError)
    #expect(AttentionLine.storeFailure(.couldNotRead).isError)
    #expect(AttentionLine.leftNotes(LeftNotes(ofAKnownForm: [7])).isError)
    #expect(AttentionLine.leftNotes(LeftNotes(ofALaterForm: [7])).isError)
    #expect(!AttentionLine.sync("later", needsAction: false).isError)
    #expect(
      !AttentionLine.changeNotFinished.isError, "a kept commit lands with no action of the user's")
    #expect(!AttentionLine.undoOffer.isError)
  }

  @Test func theButtonThatUsesThisServerIsAtEachLineOfAServerWithoutTheNotesAndAtNoOther() {
    #expect(AttentionLine.serverWithoutTheNotes.offersToUseThisServer)
    #expect(
      AttentionLine.serverWithoutTheNotesAndChangeFailed(.serverWithoutTheNotes)
        .offersToUseThisServer)
    #expect(!AttentionLine.changeFailed(.serverWithoutTheNotes).offersToUseThisServer)
    #expect(!AttentionLine.sync("stopped", needsAction: true).offersToUseThisServer)
  }

  @Test func theChangePasswordPaneHoldsTheFormOnlyWhileTheNotesScreenStands() {
    #expect(Decisions.changePasswordPane(.notes(Session())) == .form)
    #expect(
      Decisions.changePasswordPane(.setup(FormState()))
        == .unavailable(.changePasswordNeedsSetup))
    #expect(
      Decisions.changePasswordPane(.noConnection(.firstDevice, says: .noConnectionScreen))
        == .unavailable(.changePasswordNeedsConnection))
    #expect(
      Decisions.changePasswordPane(.noConnection(.firstDevice, says: .otherForm))
        == .unavailable(.otherForm))
    for route: Route in [.launching, .unlock(.firstDevice, keyring, FormState()), .ending] {
      #expect(Decisions.changePasswordPane(route) == .unavailable(.changePasswordNeedsUnlock))
    }
  }

  @Test func theLockButtonOfAnOpenLockedNoteShowsItOpenAndAPlainNotesShowsItShut() {
    #expect(Decisions.lockToolbarGlyph(noteIsLocked: true) == "lock.open")
    #expect(Decisions.lockToolbarGlyph(noteIsLocked: false) == "lock")
  }

  @Test func everyRowsSecondLineStartsWithItsDateAndGoesOnWithTheNotesSecondLine() {
    let edited = 1_700_000_000_000
    #expect(
      Decisions.rowLines(
        of: .text("Plans\n**Hike** with Sam"), updatedAt: edited, now: now,
        locale: english,
        calendar: utc)
        == .init(title: "Plans", isLocked: false, date: "2 months ago", preview: "Hike with Sam"))
    #expect(
      Decisions.rowLines(
        of: .text("Plans"), updatedAt: edited, now: now, locale: german, calendar: utc)
        == .init(title: "Plans", isLocked: false, date: "vor 2 Monaten", preview: nil))
  }

  @Test(
    arguments: [
      ("Plans\n   \nHike", "Hike"), ("  \nPlans\nHike", "Hike"), ("\t\n\nPlans\n \t\nHike", "Hike"),
      ("Plans\n  \n ", nil), ("  \nPlans", nil),
    ] as [(String, String?)])
  func aRowsSecondLineIsTheFirstAfterItsTitleThatIsNotBlank(text: String, second: String?) {
    let lines = Decisions.rowLines(
      of: .text(text), updatedAt: 1_700_000_000_000, now: now, locale: english, calendar: utc)
    #expect(lines.title == "Plans")
    #expect(lines.preview == second)
  }

  @Test func aLockedRowSaysLockedNoteOverItsGlyphAndDateAndACopyMadeOfAConflictSaysSo() throws {
    let edited = 1_700_000_000_000
    let locked = try NotesCrypto.sealLockedNote(
      "secret", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    #expect(
      Decisions.rowLines(
        of: .locked(locked), updatedAt: edited, now: now, locale: english, calendar: utc)
        == .init(title: "Locked Note", isLocked: true, date: "2 months ago", preview: nil))
    #expect(
      Decisions.rowLines(
        of: .locked(locked.asConflictCopy()), updatedAt: edited, now: now, locale: english,
        calendar: utc)
        == .init(
          title: "Locked Conflicted Copy", isLocked: true, date: "2 months ago", preview: nil))
  }
}
