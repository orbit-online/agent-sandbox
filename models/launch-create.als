/*
 * A source of the mount list with missing = "create" in a directory every
 * host user writes, such as the scratchpad of Claude Desktop in the /tmp
 * of the host (README.md, L17). The attacker here is another host user,
 * not the sandbox: it can make the name before the launcher does, as a
 * directory, a file or a link of its own, at any time.
 *
 * The launcher opens the source without following a link, making it a
 * directory of mode 700 when the name is missing (internal/nofollow Open);
 * a name made by someone else between the open's ENOENT and the mkdir is
 * opened as it is (EEXIST). The attach then opens the source again by its
 * path (internal/attach clone) and mounts what is there.
 *
 * The kernel (Linux 6.18, may_delete and the sticky check of
 * fs/namei.c): in a sticky directory only the owner of an entry, the
 * owner of the directory, or root removes or renames the entry. The host
 * /tmp is mode 1777 and root's, and root is trusted.
 */
module launch_create

// HIDE: Guard Env Phase Obj

abstract sig Guard {}
one sig
  OwnerCheck // internal/nofollow OwnDir, on the fd makeSource holds (cmd/launcher/binds.go): an existing source that
             // isn't a directory of the launcher's user refuses the launch
  extends Guard {}

abstract sig Env {}
one sig
  Sticky // the source lies directly in the sticky /tmp of the host (claude-desktop scratchpad.nix)
  extends Env {}

// What is at the name: the user's own directory, or what the other user made
abstract sig Obj {}
one sig Own extends Obj {}
abstract sig Foreign extends Obj {}
one sig OtherDir, OtherFile, OtherLink extends Foreign {}

abstract sig Phase {}
one sig Idle, Opened, Checked, Refused, Attached, Failed extends Phase {}

one sig S {
  var at: lone Obj,
  var phase: one Phase,
  // what the launcher's fd stands for, and what the attach mounted
  var held, got: lone Obj
}

pred keepLauncher { S.phase' = S.phase and S.held' = S.held and S.got' = S.got }

// The other user makes the missing name
pred squat[o: Foreign] { no S.at and S.at' = o and keepLauncher }

// The other user removes or renames what is at the name and puts its own
// there: the sticky bit keeps it from the user's entry
pred swap[e: set Env, o: Foreign] {
  some S.at and S.at != o
  Sticky in e implies S.at != Own
  S.at' = o and keepLauncher
}

pred openSource {
  S.phase = Idle and S.phase' = Opened
  S.at' = (no S.at implies Own else S.at)
  S.held' = S.at' and S.got' = S.got
}

pred checkSource[g: set Guard] {
  S.phase = Opened
  S.phase' = (OwnerCheck in g and S.held != Own implies Refused else Checked)
  S.at' = S.at and S.held' = S.held and S.got' = S.got
}

pred attach {
  S.phase = Checked
  S.phase' = (some S.at implies Attached else Failed)
  S.got' = S.at and S.at' = S.at and S.held' = S.held
}

pred stutter { S.at' = S.at and keepLauncher }

pred system[g: set Guard, e: set Env] {
  S.phase = Idle and no S.held and no S.got
  always (stutter or openSource or checkSource[g] or attach or (some o: Foreign | squat[o] or swap[e, o]))
}

// L17. What the attach mounts for a create source is the user's own
// directory. Holds: an existing source of another owner, a link or a file
// refuses the launch, and in the sticky /tmp nobody else can replace the
// checked directory before the attach opens it again.
assert L17ownSource { system[Guard, Env] implies always (S.phase = Attached implies S.got = Own) }
check L17ownSource for 1..8 steps expect 0

// L17, revert: without OwnerCheck the attach mounts what the other user
// made at the name first.
assert L17revertCheck { system[none, Env] implies always (S.phase = Attached implies S.got = Own) }
check L17revertCheck for 1..8 steps expect 1

// L17, revert: a source in a directory without the sticky bit, or below
// a folder another user can rename, is swapped between the check and the
// attach, which opens it again by its path.
assert L17revertSticky { system[Guard, none] implies always (S.phase = Attached implies S.got = Own) }
check L17revertSticky for 1..8 steps expect 1

// L17, premises: the launch mounts the user's directory; a name the
// other user made first refuses the launch, which the model accepts.
run L17premise { system[Guard, Env] and eventually S.phase = Attached } for 1..8 steps expect 1
run L17squatRefused { system[Guard, Env] and eventually S.phase = Refused } for 1..8 steps expect 1
