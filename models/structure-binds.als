/*
 * L10, the binds' sources: the module leaves out a read-write bind that adds nothing to another one
 * (`redundantBind`, nix/home/sandbox/core.nix) and refuses any other bind whose source lies beneath a read-write
 * bind's source (`nestedBinds`): the sandbox writes that directory, so it can put a link at the source, which bwrap
 * follows at the next launch (CVE-2024-42472 in Flatpak). Two claims:
 *
 * - leaving the redundant bind out changes nothing the sandbox sees: each sandbox path shows the same host file,
 *   read-write or read-only as before;
 * - a configuration the module accepts has no bind source beneath a read-write bind's source once they are left out.
 *
 * Alone in this file: it needs none of the mount and namespace model. A path is an atom of a tree with a name each,
 * the host's (`Dir`) and the sandbox's (`SDir`). A bind maps the sandbox paths beneath its destination to the host
 * paths beneath its source, keeping names, as the kernel does.
 */
module structure_binds

sig Name {}
sig Dir { up: lone Dir, name: one Name }
sig SDir { sup: lone SDir, sname: one Name }

fact trees {
  no d: Dir | d in d.^up
  no s: SDir | s in s.^sup
  all d: Dir | all disj a, b: up.d | a.name != b.name
  all s: SDir | all disj a, b: sup.s | a.sname != b.sname
}

sig Bind {
  src: one Dir,
  dest: one SDir,
  // the host path each sandbox path beneath dest shows
  map: SDir -> lone Dir
}
sig Rw in Bind {}

fact binds {
  // keyed by their destinations
  all disj a, b: Bind | a.dest != b.dest
  all b: Bind {
    b.map[b.dest] = b.src
    all s: SDir | some b.map[s] iff s in b.dest.*~sup
    all s: b.dest.^~sup | b.map[s].up = b.map[s.sup] and b.map[s].name = s.sname
  }
}

// What a sandbox path shows with a set of binds: the deepest bind holding it, as nixpak mounts them (shallowest
// first). The host path, and whether it is writable.
fun mounts[bs: set Bind, s: SDir]: set Bind { bs & { b: Bind | s in b.dest.*~sup } }
fun top[bs: set Bind, s: SDir]: set Bind {
  { b: mounts[bs, s] | no m: mounts[bs, s] | m.dest in b.dest.^~sup }
}
fun shows[bs: set Bind, s: SDir]: set Dir { top[bs, s].map[s] }
pred writable[bs: set Bind, s: SDir] { top[bs, s] in Rw }
pred sameView[a, b: set Bind] {
  all s: SDir | shows[a, s] = shows[b, s] and (some top[a, s] iff some top[b, s]) and (writable[a, s] iff writable[b, s])
}

// `b` shows what `w` shows at its destination
pred same[w, b: Bind] { b.dest in w.dest.^~sup and b.src = w.map[b.dest] }

// core.nix `redundantBind`: a read-write bind, with a read-write bind holding its destination that shows its source
// there, and no bind between them that shows anything else or is read-only. Each parameter says what the claim
// needs, for the revert checks.
pred redundant[bs: set Bind, b: Bind, needRw, needWRw, needBetween: set univ] {
  (some needRw implies b in Rw)
  some w: bs - b | {
    (some needWRw implies w in Rw)
    same[w, b]
    (some needBetween implies all m: bs - w - b |
      (m.dest in w.dest.^~sup and b.dest in m.dest.^~sup) implies (m in Rw and same[w, m]))
  }
}
fun dropped[bs: set Bind]: set Bind { { b: bs | redundant[bs, b, Name, Name, Name] } }

// What the module refuses: a bind whose source lies beneath a read-write bind's and isn't redundant.
pred nested[b: Bind] { some w: Rw - b | b.src in w.src.^~up }
pred accepted { all b: Bind | nested[b] implies b in dropped[Bind] }

// L10: leaving the redundant ones out, the sandbox shows the same files as before. Holds.
// Revert: a read-only bind counted as redundant, one beneath a read-only bind, or one with a differing bind between
// it and the bind that shows it: a counterexample each.
assert L10sameView { sameView[Bind, Bind - dropped[Bind]] }
check L10sameView for 6 but 4 Bind, 3 Name expect 0

assert L10revertRo {
  sameView[Bind, Bind - { b: Bind | redundant[Bind, b, none, Name, Name] }]
}
check L10revertRo for 6 but 4 Bind, 3 Name expect 1

assert L10revertWriter {
  sameView[Bind, Bind - { b: Bind | redundant[Bind, b, Name, none, Name] }]
}
check L10revertWriter for 6 but 4 Bind, 3 Name expect 1

assert L10revertBetween {
  sameView[Bind, Bind - { b: Bind | redundant[Bind, b, Name, Name, none] }]
}
check L10revertBetween for 6 but 4 Bind, 3 Name expect 1

// L10: with what the module accepts, no source that stays lies beneath a read-write bind's, one that is left out
// included. Holds.
assert L10noNestedSource {
  accepted implies no k: Bind - dropped[Bind] | some w: Rw | k.src in w.src.^~up
}
check L10noNestedSource for 6 but 4 Bind, 3 Name expect 0

// The accepted configurations aren't empty of what the claims are about: a bind left out, beneath one that stays.
run L10leavesOneOut {
  accepted and some dropped[Bind] and some Bind - dropped[Bind]
} for 6 but 3 Bind, 3 Name expect 1
