/*
 * S5, S10, S11 and S14: mounts, their locks, the launcher's mounts and
 * the attach grants, in one state. The sandbox's processes are wherever
 * structure-attacker shows they can get (structure.als's `reach`).
 *
 * The kernel's mount facts, from fs/namespace.c and fs/pnode.c (Linux
 * 6.18), checked inside this sandbox with unshare on 2026-10-31:
 * - a mount namespace's copy keeps each mount's flags and MNT_LOCKED,
 *   and when the new namespace is owned by another user namespace
 *   lock_mnt_tree() locks every mount but the root (MNT_LOCKED) and the
 *   flags each has (MNT_LOCK_READONLY, _NODEV, _NOSUID);
 * - a mount propagated into a namespace owned by another user
 *   namespace gets the flag locks, not MNT_LOCKED (tried: a grant
 *   propagated after the nested namespace was made unmounts there; a
 *   read-only one can't be remounted read-write);
 * - a bind (open_tree, mount --bind) keeps the flag locks and drops
 *   MNT_LOCKED on its top;
 * - a mount made or attached by a process that holds CAP_SYS_ADMIN over
 *   its namespace has no locks there (tried: a read-only bind moved into
 *   a namespace remounts read-write in it).
 */
open structure

// HIDE: Pid StorePath Exec Socket Op

abstract sig How {}
// A namespace's root mount; a copy made with the namespace; a later
// propagation from a peer or master; a bind of another mount; a new
// mount (a filesystem, or a detached tree moved in).
one sig IsRoot, Copied, Propagated, Bound, Fresh extends How {}
one sig LockRO, LockNoDev, LockNoSuid extends MountFlag {}

sig SMount extends Mount { from: lone SMount, how: one How }
fact { Mount = SMount }

fun lockOf: MountFlag -> MountFlag {
  ReadOnly -> LockRO + NoDev -> LockNoDev + NoSuid -> LockNoSuid
}
fun lockable: set MountFlag { ReadOnly + NoDev + NoSuid }
fun locks: set MountFlag { LockRO + LockNoDev + LockNoSuid }

fact kernelMounts {
  all m: SMount {
    some m.from iff m.how in Copied + Propagated + Bound
    m not in m.^from
    m.how in Copied + Propagated implies {
      m.root = m.from.root and m.ns != m.from.ns
      m.ns.ownedBy in m.from.ns.ownedBy.*~parent
    }
    m.how = Copied implies m.from.flags in m.flags
    m.how = Propagated implies (m.from.flags & (lockable + locks)) in m.flags
    m.how = Bound implies {
      m.root in m.from.root.*~up and (m.from.flags - Locked) in m.flags
      Locked not in m.flags
    }
    m.how = Fresh implies no m.flags & (locks + Locked)
    m.how = Propagated implies Locked not in m.flags
    m.how = IsRoot implies no m.flags & (locks + Locked)
    // a namespace's copy of the old root is its own root
    m.how = Copied implies m.from.how != IsRoot
    // lock_mnt_tree() across user namespaces
    (m.how in Copied + Propagated and m.ns.ownedBy != m.from.ns.ownedBy) implies {
      all f: lockable & m.flags | lockOf[f] in m.flags
      m.how = Copied implies Locked in m.flags
    }
    // otherwise nothing sets a lock
    (m.how = Copied and m.ns.ownedBy = m.from.ns.ownedBy) implies m.flags = m.from.flags
    (m.how = Propagated and m.ns.ownedBy = m.from.ns.ownedBy) implies
      no m.flags & (locks - m.from.flags)
    all f: lockable | lockOf[f] in m.flags implies f in m.flags
  }
}

// mount_setattr(2) or remount clearing f: CAP_SYS_ADMIN over the
// namespace, from inside it, and f not locked.
pred canClear[p: Process, m: SMount, f: MountFlag] {
  p.mnt = m.ns and hasCapOver[p, m.ns, SysAdmin]
  f in m.flags and lockOf[f] not in m.flags
}

// umount2(2) or a move revealing what lies beneath: not a root.
pred canReveal[p: Process, m: SMount] { canUnmount[p, m] and m.how != IsRoot }

// p writes f, or an entry of directory f: a mount in its namespace
// shows f, and is read-write or can be made so.
pred writes[p: Process, f: File] {
  some m: SMount | m.ns = p.mnt and f in m.root.*~up
    and (ReadOnly not in m.flags or canClear[p, m, ReadOnly])
}

// ---------------------------------------------------------------------
// Host files. The grant directory, control.sock and the .flatpak
// instance dirs (bwrapinfo.json, info) are in $XDG_RUNTIME_DIR; the
// sandbox's home and store in the launcher's state dir, which lies in the
// state root with every other launcher's (hm/lib.nix stateRoot).

one sig FsRoot, RuntimeDir, GrantDir, FlatpakDir, StateRoot, StateDir,
  SandboxHome, SandboxNix extends File {}
// tmpfs and other filesystems made in a namespace: no host file in them
sig Anon extends File {}
// The host directories a launcher's `permissions.mounts` bind, and those an
// attach ceiling allows
sig UserBind in File {}
sig CeilingRoot in File {}

// An entry of `permissions.mounts`: a bind of the host file src, or a new
// tmpfs or sysfs, whose src (its path in the sandbox, by default) names a
// host file nothing mounts. A sysfs shows kernel objects, none of the
// model's host files.
abstract sig MountType {}
one sig TBind, TTmpfs, TSysfs extends MountType {}
sig Entry { type: one MountType, src: one File - Anon }
// Files the attacker can plant a symlink at: those under its rw binds. A
// link holds no entries
sig Link in File { target: one File }

fact hostFiles {
  no FsRoot.up
  all f: File - Anon - FsRoot | some f.up and f.up not in Anon
  all a: Anon | a.up in Anon
  (GrantDir + FlatpakDir).up = RuntimeDir
  StateDir.up = StateRoot
  (SandboxHome + SandboxNix).up = StateDir
  RuntimeDir not in StateRoot.*up and StateRoot not in RuntimeDir.*up
  no (UserBind + CeilingRoot) & Anon
}

// What may lie beneath a rw bind of the sandbox's: its home, store and
// the user's rw binds.
fun rwRoots: set File { SandboxHome + SandboxNix + UserBind }
fact links { Link in rwRoots.*~up - rwRoots and no Link.~up }

// The host's mount namespace: its mounts carry no locks (the host made
// them). M1: bwrap's binds of host mounts, the home and store rw, the store's closure and the grant directory read-only
// (hm/core.nix:147-161, hm/store.nix:52-68, hm/permissions-broker.nix:134-145), the user's binds, and the grants.
fact m1 {
  all m: SMount | m.ns = HostMnt implies (m.how in IsRoot + Fresh and m.root not in Anon)
  all m: SMount | m.ns = M1 implies {
    m.how = IsRoot implies m.root in Anon
    m.how = Bound implies {
      m.from.ns = HostMnt
      m.root in SandboxHome + SandboxNix + GrantDir + UserBind
      (m.root = GrantDir) iff ReadOnly in m.flags
    }
    m.how = Fresh implies m in Grant.tree
    m.how != Copied
    // A host mount made beneath a bind or a grant after it was attached
    // propagates in with the flags the host gave it. The user's mount: one
    // that aliases a denied directory isn't modelled, as at a ceiling root
    m.how = Propagated implies {
      m.from.ns = HostMnt
      not refused[m.root]
    }
  }
  // Only bwrap makes a mount namespace owned by U1 or init: nothing in
  // the sandbox holds CAP_SYS_ADMIN in either (S2). (clone-tree's
  // private one never shows the sandbox anything.)
  all n: MountNS - M1 - HostMnt | n.ownedBy not in U1 + InitUserNS
  // A bind from another namespace is bwrap's, in M1 only
  all m: SMount | (m.how = Bound and m.from.ns != m.ns) implies m.ns = M1
  // M2 and the namespaces below are copies, and the attacker's own
  all m: SMount | m.ns not in HostMnt + M1 implies {
    // bwrap's tmpfs root in M2, or a copy of it (as IsRoot)
    m.how = IsRoot implies m.root in Anon
    m.how in Copied + Propagated implies m.from.ns.ownedBy in U1.*~parent
    m.how = Fresh implies (m.root in Anon or m in Grant.tree)
  }
}

// The one rule on what no sandbox may reach, the module's assertion on
// `permissions.mounts` (hm/core.nix sourceRefusal) and the check of the
// attach and of a grant (internal/denied): at or above the runtime dir
// or the state root, in the grant or .flatpak dirs, or in the state root
// outside the sandbox's own state dir.
pred refused[f: File] {
  f in (RuntimeDir + StateRoot).*up
    or f in (GrantDir + FlatpakDir).*~up
    or f in StateRoot.^~up - StateDir.*~up
}
// The module's assertion checks the src of a bind alone (hm/core.nix
// refusedBinds). SourceOnlyForBind: only a bind's src reaches the attach
// (hm/core.nix mounts, a source for a bind alone; internal/attach check
// refuses a tmpfs or sysfs with a source, clone makes one with fsopen).
fact userBinds {
  UserBind = (SourceOnlyForBind in Guards.on => (type.TBind).src else Entry.src)
}
pred defaultBinds { all e: type.TBind | not refused[e.src] }
fact { BindsAsserted in Guards.on implies defaultBinds }

// ---------------------------------------------------------------------
// Attach grants (permissions-broker). The daemon checks the source
// lexically against the ceiling and the one rule (internal/denied, ceiling.go
// CheckSource), clone-tree opens it with internal/nofollow Open: a link
// before the last name fails, the last name is taken as it is, a link as
// the link. It clones the tree there, the mounts beneath it included, and
// sets ro, nodev but on a device node, and nosuid on every mount of it
// (mounttree.Clone); move-tree attaches it in sb's mount namespace. With
// no link followed the model's paths are its files. A host mount that
// aliases a denied directory, at a ceiling root or beneath the source,
// isn't modelled (README, Not modelled).

sig Grant {
  ceiling: one CeilingRoot,
  // what the request names, and what the open resolves it to
  asked, source: one File,
  ro: lone Grant,
  // the clone of the source's mount, and of each host mount beneath it
  mnt: one SMount,
  subs: set SMount
}

fun tree: Grant -> SMount { Grant <: mnt + subs }

// Flags are as each mount was made; canClear is what can change them.

// Guards, so the revert checks can drop each.
one sig Guards { on: set Guard }
abstract sig Guard {}
one sig NoLinks, BindsAsserted, SourceOnlyForBind, PinnedNS extends Guard {}

fact grants {
  all g: Grant {
    g.ro in g
    // resolution: the object at the path, a link as the link, or through
    // planted links without the rule. A link holds no entries, so one at
    // the ceiling root is the source or fails the open
    g.source in g.asked + (NoLinks in Guards.on => none else g.asked.^(target + ~up))
    g.asked in g.ceiling.*~up
    // the one rule on the path
    not refused[g.asked]
    g.mnt.how = Fresh and g.mnt.root = g.source
    // open_tree with AT_RECURSIVE: a clone of each host mount beneath
    g.mnt not in g.subs
    g.subs.how in Fresh
    g.subs.root = { f: g.source.^~up | some h: SMount | h.ns = HostMnt and h.how = Fresh and h.root = f }
    all disj a, b: g.subs | a.root != b.root
    // attached in the mount namespace pinned when the daemon found the
    // sandbox (pinSandbox: owned by a child of the init user namespace,
    // with the pid in it, so M1); without the pin, wherever the
    // sandbox's pid is when the grant is made
    g.tree.ns = (PinnedNS in Guards.on => M1 else sb.mnt)
    // mount_setattr with AT_RECURSIVE: on every mount of the tree
    all m: g.tree {
      some g.ro iff ReadOnly in m.flags
      // nodev but on a device node, and nosuid; the model has no device nodes
      NoDev + NoSuid in m.flags
    }
  }
  all disj g, h: Grant | no g.tree & h.tree
}

pred guarded { Guards.on = Guard }

// ---------------------------------------------------------------------
// S5: every mount a nested mount namespace (owned below U2) copies from
// what M2 had when it was made is locked: the attacker, though it holds
// CAP_SYS_ADMIN over the namespace, can't unmount or move one to reveal
// what's beneath. Holds. Revert: without lock_mnt_tree()'s MNT_LOCKED on
// copies across user namespaces, counterexample found. Not covered: a
// U1 attacker that took U2's capabilities (structure-attacker,
// u1AttackerOwnsU2) can copy M2 into a namespace U2 owns, where the FHS
// env's own top binds aren't locked; beneath them are the FHS root's
// empty mountpoints.
assert S5copiesLocked {
  world implies no p: sandboxProcs, m: SMount |
    m.how = Copied and m.from.ns = M2 and m.from.how != Propagated
      and m.ns.ownedBy in U2.^~parent and canReveal[p, m]
}
check S5copiesLocked for 3 but 5 UserNS, 11 OwnedNS, 8 File, 6 Mount, 8 StorePath, 0 LaterExec, 1 steps expect 0

run S5nestedWithCaps {
  world and some p: sandboxProcs, m: SMount |
    m.how = Copied and m.from.ns = M2 and p.mnt = m.ns and hasCapOver[p, m.ns, SysAdmin]
} for 3 but 5 UserNS, 11 OwnedNS, 8 File, 6 Mount, 8 StorePath, 0 LaterExec, 1 steps expect 1

// S5 for mounts that reach a nested namespace later: a grant propagated
// into the attacker's namespace after it was made is not MNT_LOCKED
// there and unmounts (tried, see the header). What it reveals is the
// empty mountpoint the broker made in the grant directory, in the
// attacker's own namespace. Made private there, the propagated grant
// also keeps its access after the grant ends, until the processes
// holding it end, as any open file does: Linux has no general revoke()
// (docs/permissions.md). Known, accepted (README S5).
assert S5propagatedLocked {
  world implies no p: sandboxProcs, m: SMount |
    m.from.ns = M2 and m.how in Copied + Propagated and canReveal[p, m]
}
check S5propagatedLocked for 3 but 5 UserNS, 11 OwnedNS, 8 File, 6 Mount, 8 StorePath, 0 LaterExec, 1 steps expect 1

// S10: no sandbox process creates, renames or removes an entry of the
// grant directory, in any mount namespace. Holds with the default binds:
// M1's bind is read-only and nothing in the sandbox has CAP_SYS_ADMIN
// over M1 (S2); every copy and propagation of it is LOCK_READONLY; a
// grant can't hold it (refused). Revert: without the
// flag locks on copies, the attacker remounts its copy read-write
// (counterexample found); with a grant of the runtime dir allowed, a grant
// of it does (found).
assert S10grantDirReadOnly {
  (world and guarded and defaultBinds) implies no p: sandboxProcs | writes[p, GrantDir]
}
check S10grantDirReadOnly for 3 but 5 UserNS, 11 OwnedNS, 10 File, 5 Mount, 2 Grant, 8 StorePath, 0 LaterExec, 1 steps expect 0

// S14: nothing the sandbox writes is what the host reads as its
// identity: bwrapinfo.json and info (under the .flatpak dir). The
// daemon's config is a path in the host's Nix store, which no bind
// reaches. Holds with the default binds, as S10.
assert S14identityNotWritable {
  (world and guarded and defaultBinds) implies
    no p: sandboxProcs | writes[p, FlatpakDir]
}
check S14identityNotWritable for 3 but 5 UserNS, 11 OwnedNS, 10 File, 5 Mount, 2 Grant, 8 StorePath, 0 LaterExec, 1 steps expect 0

// S10 and S14 with any `permissions.mounts` the module accepts, a tmpfs or
// sysfs at any path included: its assertion is the rule grants are checked
// by. Holds.
assert S14anyBinds {
  (world and guarded) implies
    no p: sandboxProcs | writes[p, GrantDir] or writes[p, FlatpakDir]
}
check S14anyBinds for 3 but 5 UserNS, 11 OwnedNS, 10 File, 5 Mount, 2 Grant, 8 StorePath, 0 LaterExec, 1 steps expect 0

// S14, revert: without the assertion a bind holding the state root or
// $XDG_RUNTIME_DIR passes (a rw bind of $XDG_RUNTIME_DIR exposes
// bwrapinfo.json and the grant directory).
assert S14anyBindsRevert {
  (world and Guards.on = Guard - BindsAsserted) implies
    no p: sandboxProcs | writes[p, GrantDir] or writes[p, FlatpakDir]
}
check S14anyBindsRevert for 3 but 5 UserNS, 11 OwnedNS, 10 File, 5 Mount, 2 Grant, 8 StorePath, 0 LaterExec, 1 steps expect 1

// S14, revert: the assertion skips a tmpfs or sysfs, so with its src bound
// all the same a tmpfs at a path the rule refuses exposes the grant
// directory.
assert S14revertSourceOnlyForBind {
  (world and Guards.on = Guard - SourceOnlyForBind) implies
    no p: sandboxProcs | writes[p, GrantDir] or writes[p, FlatpakDir]
}
check S14revertSourceOnlyForBind for 3 but 5 UserNS, 11 OwnedNS, 10 File, 5 Mount, 2 Grant, 8 StorePath, 0 LaterExec, 1 steps expect 1

// S14, premise: a tmpfs or sysfs whose src the rule refuses passes.
run S14mountWithoutSource {
  world and guarded and some e: Entry | e.type != TBind and refused[e.src]
} for 3 but 5 UserNS, 11 OwnedNS, 10 File, 5 Mount, 2 Grant, 8 StorePath, 0 LaterExec, 1 steps expect 1

// S11: a granted source is beneath its ceiling root, is no denied
// directory, beneath or above one, and every mount of its tree is beneath
// it. A link at the last name of the path is the source, and shows the
// sandbox only itself, which it resolves in its own namespace. Holds:
// with no link followed, the source is the path the lexical check saw.
// Revert: without NoLinks a link beneath the root leads to a state dir or
// out of the ceiling. A host mount aliasing a denied directory isn't
// modelled: that's the user's configuration.
assert S11sourceInCeiling {
  (world and guarded) implies all g: Grant {
    g.source in g.ceiling.*~up
    not refused[g.source]
    g.tree.root in g.source.*~up
  }
}
check S11sourceInCeiling for 3 but 5 UserNS, 11 OwnedNS, 13 File, 5 Mount, 2 Grant, 8 StorePath, 0 LaterExec, 1 steps expect 0
assert S11revertNoLinks {
  (world and Guards.on = Guard - NoLinks) implies all g: Grant {
    g.source in g.ceiling.*~up
    not refused[g.source]
  }
}
check S11revertNoLinks for 3 but 5 UserNS, 11 OwnedNS, 13 File, 5 Mount, 2 Grant, 8 StorePath, 0 LaterExec, 1 steps expect 1

// S11 with a link at the last name: the grant mounts the link, which
// shows the sandbox nothing but itself.
run S11linkGranted {
  world and guarded and some g: Grant | g.source in Link and g.mnt.root.*~up = g.source
} for 3 but 5 UserNS, 11 OwnedNS, 13 File, 5 Mount, 2 Grant, 8 StorePath, 0 LaterExec, 1 steps expect 1

// S11 with a glob in the ceiling: its matches are ceiling roots the
// sandbox makes where it writes the name the * stands for, beneath its
// rw roots. CeilingRoot is any host file, so S11sourceInCeiling covers
// those too: a link there fails the open unless it is the source.
run S11sandboxMadeRoot {
  world and guarded and some g: Grant | g.ceiling in rwRoots.^~up
} for 3 but 5 UserNS, 11 OwnedNS, 13 File, 5 Mount, 2 Grant, 8 StorePath, 0 LaterExec, 1 steps expect 1

run S11grantVisibleToApp {
  world and guarded and sbPinned and some g: Grant, m: SMount |
    some g.ro and m.from = g.mnt and m.ns = M2 and m.how = Propagated
} for 3 but 5 UserNS, 11 OwnedNS, 10 File, 5 Mount, 2 Grant, 8 StorePath, 0 LaterExec, 1 steps expect 1

// S11 with a host mount beneath the source: its clone comes along.
run S11submountGranted {
  world and guarded and some g: Grant | some g.ro and some g.subs
} for 3 but 5 UserNS, 11 OwnedNS, 13 File, 5 Mount, 2 Grant, 8 StorePath, 0 LaterExec, 1 steps expect 1

// S11's flags: on every mount of a grant's tree as cloned, a read-only
// grant stays read-only, and every grant nodev and nosuid, wherever the
// sandbox sees it. Holds with the sandbox's pid in M1: there nothing in
// the sandbox has CAP_SYS_ADMIN, and the copies in M2 and below are
// flag-locked. Revert: without lock_mnt_tree()'s flag locks, or with
// the flags on the top mount alone, counterexample found.
assert S11flagsStay {
  (world and guarded and sbPinned) implies no p: sandboxProcs, g: Grant, m: SMount |
    some g.tree & m.*from and (canClear[p, m, NoDev] or canClear[p, m, NoSuid]
      or (some g.ro and canClear[p, m, ReadOnly]))
}
check S11flagsStay for 3 but 5 UserNS, 11 OwnedNS, 10 File, 5 Mount, 2 Grant, 8 StorePath, 0 LaterExec, 1 steps expect 0

// Outside S11's flags: a host mount made beneath a read-only grant after
// the clone propagates into M1 with the host's flags, read-write. The
// kernel's mount propagation, accepted.
run S11laterMountLive {
  world and guarded and sbPinned and some g: Grant, m: SMount |
    some g.ro and m.ns = M1 and m.how = Propagated and ReadOnly not in m.flags and m.root in g.source.^~up
} for 3 but 5 UserNS, 11 OwnedNS, 10 File, 5 Mount, 2 Grant, 8 StorePath, 0 LaterExec, 1 steps expect 1

// The same under the README's attacker, which counts bwrap's init in.
// Run as the sandbox's pid, it unshares a user and mount namespace of
// its own. Holds: the daemon pins the sandbox's mount and user
// namespaces when it finds it (pinSandbox, cmd/permissions-broker/
// sandbox.go), refusing a mount namespace whose owner isn't a child of
// its own user namespace or doesn't hold the pid, and its helpers join
// the pinned M1 by fd (inM1, helpers.go) after check() refuses once the
// pid has left the pinned namespaces. The grant is attached in M1 and
// reaches the attacker's namespace only as a flag-locked copy or
// propagation. Revert: without the pin (the namespaces read afresh from
// /proc/<pid>/ns for every grant, as before the fix), move-tree attaches
// the tree in the attacker's namespace, unlocked, and the attacker
// remounts a read-only grant read-write (counterexample found).
assert S11flagsUnderHijack {
  (world and guarded) implies no p: sandboxProcs, g: Grant, m: SMount |
    some g.tree & m.*from and some g.ro and canClear[p, m, ReadOnly]
}
check S11flagsUnderHijack for 3 but 5 UserNS, 11 OwnedNS, 10 File, 5 Mount, 2 Grant, 8 StorePath, 0 LaterExec, 1 steps expect 0

assert S11flagsUnderHijackRevert {
  (world and Guards.on = Guard - PinnedNS) implies no p: sandboxProcs, g: Grant, m: SMount |
    some g.tree & m.*from and some g.ro and canClear[p, m, ReadOnly]
}
check S11flagsUnderHijackRevert for 3 but 5 UserNS, 11 OwnedNS, 10 File, 5 Mount, 2 Grant, 8 StorePath, 0 LaterExec, 1 steps expect 1
