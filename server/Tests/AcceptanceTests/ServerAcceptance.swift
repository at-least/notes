import Testing

/// Holds every test of this target but those of `DeployedProgramTests`, which the gate names as a suite of its own and which
/// has the same limit. A test here waits for a server, a program, an answer or a line for as long as that takes: one whose
/// wait has no end is cancelled at the limit, and so fails by its name and ends.
///
/// The tests run side by side, so each one's time is nearly that of them all: 16 seconds on a machine with four programs
/// ready to run for each core (2026-12-25).
@Suite(.timeLimit(.minutes(1))) struct ServerAcceptance {}
