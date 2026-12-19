/*
 * The ready line of the app and the tail of its output (README.md, L18,
 * L19). app-run.sh (nix/home/sandbox/) forks the app first (L11), and that
 * process waits. app-run.sh starts the systemd --user manager, writes the
 * cursor of the journal the sandbox sees to a file (journalctl
 * --cursor-file), and starts the follower (journalctl --follow
 * --cursor-file -t <app>[-<name>]) with its stdout on the pipe supervise
 * reads. Only then does it let the app go, which joins its scope and its
 * journal stream (systemd-run --scope, systemd-cat) and execs. supervise
 * (cmd/launcher supervise.go) ends the splash at the first ready line in
 * that pipe and shows its tail on a failure. It reads no journal of the
 * sandbox.
 *
 * The journal is one the sandbox writes: the `_sandbox` namespace of the
 * host with `permissions.journal` host, the files of the journald inside
 * with sandbox, kept in the state dir across runs, or with volatile, gone
 * with the run. An earlier run left its lines there, the ready line of its
 * app among them. With sandbox the attacker of that run also wrote the
 * files themselves: a planted line may sort before or after any cursor
 * (journalctl merges files by seqnum, monotonic or realtime, all of which
 * the writer picks), and the model lets it.
 *
 * The attacker of this run starts with the sandbox: the manager runs the
 * units of the home, and any process there can write to the journal of the
 * sandbox, to the pipe (its stdout, inherited or opened through /proc), or
 * kill the follower. Rate limits and the size of a line are left out: the
 * journald inside has no rate limit (journal.nix), and the `_sandbox`
 * namespace of the host has the default of journald, shared by the whole
 * sandbox (README.md, permissions.journal).
 */
module launch_ready

open util/ordering[Line] as LO

abstract sig Run {}
one sig Earlier, Now extends Run {}

// A line of the journal, in the order journalctl shows it
sig Line { era: one Run }
sig Ready in Line {}      // the ready line, cfg.Ready
sig Planted in Line {}    // written into the files by the attacker of an earlier run
sig ByAttacker in Line {} // written in this run by a process of the sandbox other than the app

fact {
  Planted in era.Earlier
  ByAttacker in era.Now
  // journald appended them before this run started
  all e: era.Earlier - Planted, n: era.Now | LO/lt[e, n]
}

abstract sig Flag {}
one sig
  Up,        // app-run.sh runs: the sandbox of this run exists, the app forked
  Cursor,    // the cursor is in its file
  Following, // the follower runs
  Go,        // the app may join its stream and exec
  Counted    // supervise saw a ready line
  extends Flag {}
var sig Flags in Flag {}
var sig Stored, Piped in Line {}
var lone sig Mark in Line {}  // the cursor: the last line of the journal when it was taken
var lone sig Count in Line {} // the ready line that ended the splash

abstract sig Guard {}
one sig
  CursorBound, // app-run.sh: the follower shows only lines past the cursor, all of them when the journal was empty
  WaitGo,      // app-run.sh: the app joins its stream only once the follower runs
  Inside       // app-run.sh starts the follower in the sandbox; supervise reads the pipe alone (supervise.go)
  extends Guard {}

pred keepLines { Stored' = Stored and Piped' = Piped and Mark' = Mark and Count' = Count }

pred start { Up not in Flags and Flags' = Flags + Up and keepLines }
// Inside, app-run.sh takes it; on the host the launcher could at any time
pred cursor[g: set Guard] {
  Cursor not in Flags and (Inside in g implies Up in Flags)
  Flags' = Flags + Cursor and Mark' = LO/max[Stored]
  Stored' = Stored and Piped' = Piped and Count' = Count
}
pred follow[g: set Guard] {
  Following not in Flags
  Inside in g implies Up in Flags
  CursorBound in g implies Cursor in Flags
  Flags' = Flags + Following and keepLines
}
pred go[g: set Guard] {
  Up in Flags and Go not in Flags
  WaitGo in g implies Following in Flags
  Flags' = Flags + Go and keepLines
}
// journald appends after every line it appended before; planted lines sort as they like
pred append[l: Line] {
  l not in Stored and (all s: Stored - Planted | LO/lt[s, l])
  Stored' = Stored + l and Flags' = Flags and Piped' = Piped and Mark' = Mark and Count' = Count
}
pred appWrite { Go in Flags and some l: era.Now - ByAttacker | append[l] }
pred attackWrite { Up in Flags and some l: ByAttacker | append[l] }
pred attackPipe {
  Up in Flags and some l: ByAttacker - Piped | Piped' = Piped + l
  Flags' = Flags and Stored' = Stored and Mark' = Mark and Count' = Count
}
pred shown[g: set Guard, l: Line] { CursorBound in g implies (no Mark or LO/lt[Mark, l] or l in Planted) }
pred relay[g: set Guard] {
  Following in Flags and some l: Stored - Piped | shown[g, l] and Piped' = Piped + l
  Flags' = Flags and Stored' = Stored and Mark' = Mark and Count' = Count
}
pred count {
  Counted not in Flags and some l: Piped & Ready | Count' = l
  Flags' = Flags + Counted and Stored' = Stored and Piped' = Piped and Mark' = Mark
}
pred stay { Flags' = Flags and keepLines }

pred sys[g: set Guard] {
  no Flags and Stored = era.Earlier and no Piped and no Mark and no Count
  always (start or cursor[g] or follow[g] or go[g] or appWrite or attackWrite or attackPipe or relay[g] or count or stay)
}
pred honest { no Planted + ByAttacker }
// Weak fairness for app-run.sh, the follower and supervise; the app writes when it likes
pred fair[g: set Guard] {
  (eventually always (Up not in Flags)) implies always eventually Up in Flags
  (eventually always (Cursor not in Flags and (Inside in g implies Up in Flags)))
    implies always eventually Cursor in Flags
  (eventually always (Following not in Flags and (Inside in g implies Up in Flags)
    and (CursorBound in g implies Cursor in Flags))) implies always eventually Following in Flags
  (eventually always (Up in Flags and Go not in Flags and (WaitGo in g implies Following in Flags)))
    implies always eventually Go in Flags
  all l: Line | (eventually always (Following in Flags and l in Stored - Piped and shown[g, l]))
    implies always eventually l in Piped
  (eventually always (Counted not in Flags and some Piped & Ready)) implies always eventually Counted in Flags
}

pred built { sys[CursorBound + WaitGo + Inside] }

// L18: without an attacker, only a ready line of this run ends the splash.
pred l18 { always all l: Count | l.era = Now }
assert L18 { (built and honest) implies l18 }
check L18 for 5 but 1..12 steps expect 0

// L18, revert: a follower bound to nothing (journalctl --follow shows the
// last 10 lines first) passes the ready line of the earlier run.
assert L18cursorRevert { (sys[WaitGo + Inside] and honest) implies l18 }
check L18cursorRevert for 5 but 1..12 steps expect 1

// L18, liveness: without an attacker, a ready line the app writes ends the
// splash.
pred l18live { (eventually some Stored & Ready & era.Now) implies eventually Counted in Flags }
assert L18live { (built and honest and fair[CursorBound + WaitGo + Inside]) implies l18live }
check L18live for 5 but 1..12 steps expect 0

// L18 liveness, revert: the app writes before the cursor is taken, so the
// cursor lies on its ready line and the follower never shows it.
assert L18goRevert { (sys[CursorBound + Inside] and honest and fair[CursorBound + Inside]) implies l18live }
check L18goRevert for 5 but 1..12 steps expect 1

// L19: nothing reaches supervise before a process of the sandbox of this run
// writes it, as with the stdout of the app before: what the sandbox wrote
// in an earlier run counts only through a process of this one, as the
// units it left in its home do.
pred l19 { always (some Piped implies Up in Flags) }
assert L19 { built implies l19 }
check L19 for 5 but 1..12 steps expect 0

// L19, revert: a follower on the host, from the start of supervise, passes
// what the earlier run planted before this sandbox runs.
assert L19insideRevert { sys[CursorBound + WaitGo] implies l19 }
check L19insideRevert for 5 but 1..12 steps expect 1

// Vacuity: the ready line of the app ends the splash, with a ready line of
// the earlier run in the journal.
run honestRun {
  built and honest and some era.Earlier & Ready
  eventually some Count & era.Now
} for 5 but 1..12 steps expect 1

// Vacuity: a process of the sandbox forges the ready line.
run forgeRun { built and eventually some Count & ByAttacker } for 5 but 1..12 steps expect 1

// Vacuity: a planted line of the earlier run ends the splash, once the
// sandbox of this run runs.
run plantedRun { built and eventually some Count & Planted } for 5 but 1..12 steps expect 1
