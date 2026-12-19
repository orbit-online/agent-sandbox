/*
 * The launcher's mounts attached by the host into the app's mount
 * namespace (README.md, L12-L16). The guards cite the code that enforces
 * them, the rest is bubblewrap 0.13.1 (bubblewrap.c) and the kernel.
 *
 * The FHS env's bwrap (mode parent) gets a --block-fd. Its child does its
 * own mounts, the last pivot_root and the privilege drop, then reads the
 * block fd (bubblewrap.c:3429-3436) before it execs the FHS env's init;
 * the read returns on a byte or on EOF alike, so the child goes on once
 * every write end is closed, whoever closed it and why. The wrapper's
 * helper in M1 holds the write end, sees the child blocked there, and
 * hands a pidfd of it over a socket the host binds into M1. The host
 * attaches the configured mounts into the child's mount namespace (each
 * a mount point made, then the source's tree moved onto it) and remounts
 * the root read-only, then answers; the helper writes the byte.
 *
 * Anything fails at any step: the host gives up (a refused link, ENOENT,
 * EPERM), the host or the helper dies (SIGKILL, OOM), closing what it
 * held. The sandbox has run nothing yet in this launch, so its moves are
 * what it left in the directories it writes (links at a source or at a
 * mount point, any time: a concurrent sandbox writes a shared read-write
 * bind's source too, and renames a mount point the host made there), and,
 * once the app runs, requests of its own on the host socket, which M2
 * sees under /run, with a pidfd of a process in namespaces it made.
 *
 * Three mounts stand for the cases: Shared, a read-write directory, its
 * source a directory other sandboxes write too; Guarded, a read-only file
 * below it, its mount point in Shared's source; Secret, a read-only
 * directory below bwrap's /etc tmpfs, its source below a directory the
 * sandbox writes.
 *
 * The link rule, one function for sources and mount points: every name
 * before the last must be a directory, and a link there fails the open;
 * the last name is taken as it is, a link as the link (open_tree clones
 * the link itself, move_mount puts a mount on top of a link and refuses a
 * directory onto a non-directory, Linux 6.18). The sandbox resolves a
 * link attached for it in its own namespace, as any link: the kernel
 * walks a link's target from the root of the process resolving it.
 */
module launch_attach

// HIDE: Guard Env Flag Req

abstract sig Guard {}
one sig
  ChildCheck,        // app-pid.sh, the FHS env's runScript: exits unless / is mounted read-only
  KillBeforeRelease, // the launcher's helper (holdChild): kills the held child through its pidfd before its end of the
                     // block pipe closes, on any answer but ok, the socket closing and a timeout
  RemountLast,       // internal/attach Helper: remounts / read-only only once every mount is attached and verified
  NoBwrapRemount,    // fhs.nix: the FHS env's bwrap gets no --remount-ro / (the claude-desktop check)
  DepthOrder,        // internal/attach Helper: a stable sort by the depth of the destination, parents first
  NoLinkSource,      // internal/nofollow Open on a source: a link before the last name fails, the last is taken as
                     // it is
  NoLinkDest,        // internal/nofollow Open on a mount point, from M2's root: a link before the last name fails,
                     // the last is taken as it is
  VerifyAfterMount,  // internal/attach place: after move_mount the destination is walked again and must be the new
                     // mount's root, and once more for every mount before the remount
  ServeOnce,         // subid-broker hold: one request per launch, refused or not
  OwnerCheck         // subid-broker authorizeHold: the host attaches only into a mount namespace owned by a user
                     // namespace whose parent is the sandbox's U1, which only M2 is: the app holds no capability in
                     // U2 to make another (L4). Whether the child still waits on its block fd can't be told apart
                     // from an app process blocked reading the same fd number, so the check is on the namespace
  extends Guard {}

// What the environment does besides the sandbox: Crashes lets the host
// and the helper die at any step
abstract sig Env {}
one sig Crashes extends Env {}

abstract sig Dest { up: lone Dest }
one sig Root, DA, DB, DE, DX extends Dest {}
fact { no Root.up and DA.up = Root and DB.up = DA and DE.up = Root and DX.up = DE }

abstract sig Mnt { dest: one Dest }
one sig Shared, Guarded, Secret extends Mnt {}
fact { Shared.dest = DA and Guarded.dest = DB and Secret.dest = DX }
fun readOnly: set Mnt { Guarded + Secret }
fun dirMnt: set Mnt { Shared + Secret }
// A link can sit in the source's path: it lies below a directory the sandbox writes
fun srcExposed: set Mnt { Secret }
// The mount point lies in a directory the sandbox (or another one) writes
fun pointExposed: set Mnt { Guarded }
// The mounts whose destination lies above m's
fun above[m: Mnt]: set Mnt { { p: Mnt | p.dest in m.dest.^up } }

// The namespace the host attaches into: the held child's (M2), or one the
// sandbox made once it runs
abstract sig Ns {
  var pointed, attached, wrongObj, misplaced, renamed, rwAgain: set Mnt,
  // The objects attached there
  var got: set Obj,
  // m in p.later: m was attached after p
  var later: Mnt -> Mnt
}
one sig ChildNs, SbxNs extends Ns {}

abstract sig CState {}
one sig Setup, Held, Running, Dead extends CState {}
one sig Child { var st: one CState }

// The helper's request, with the held child's pidfd, and the sandbox's,
// with a pidfd of an app process in M2 or of a process in namespaces it made
abstract sig Req {}
one sig HelperReq, SbxReqM2, SbxReqOwn extends Req {}
fun nsOf[r: Req]: Ns { r = SbxReqOwn implies SbxNs else ChildNs }

abstract sig Flag {}
one sig
  BwrapRo,    // bwrap remounted / read-only itself
  Done,       // the host answered done
  Failed,     // the host gave up and answered so
  HostDead,
  HelperDead, // the helper is gone: its end of the block pipe closed
  Byte        // the helper wrote the byte
  extends Flag {}
var sig On in Flag {}

var sig Pending in Req {}
var sig Served in Req {}
var lone sig Target in Ns {}
var sig Remounted in Ns {}

// The sandbox's links, present from the start or put there any time by a
// concurrent sandbox: in the middle of a path, or at its last name
var sig SrcMid, SrcLeaf, DestMid, DestLeaf in Mnt {}
fact { always (SrcMid + SrcLeaf in srcExposed and DestMid + DestLeaf in pointExposed) }

// What a mount can bring: the configured object, the link the sandbox put
// at the last name of a source, or Hidden, a host file the sandbox
// doesn't reach and no mount configures (~/.ssh), which any of its links
// names
abstract sig Obj {}
one sig Cfg, Link, Hidden extends Obj {}
// What the sandbox reaches through n's mounts: what is attached, and what
// a link attached there resolves to in n, where Hidden is only if
// attached
fun reach[n: Ns]: set Obj { n.got + (Link in n.got implies Hidden & n.got else none) }
// m's tree is a directory: with a link at the last name of its source, the
// tree is the link
fun dirTree: set Mnt { dirMnt - SrcLeaf }
pred follows[g: set Guard, m: Mnt] { m in SrcMid + SrcLeaf and NoLinkSource not in g }

pred keepChild { Child.st' = Child.st }
pred keepReqs { Pending' = Pending and Served' = Served and Target' = Target }
pred keepMounts {
  pointed' = pointed and attached' = attached and wrongObj' = wrongObj and misplaced' = misplaced
  renamed' = renamed and later' = later and rwAgain' = rwAgain and Remounted' = Remounted and got' = got
}

pred init {
  Child.st = Setup and no On and no Pending and no Served and no Target and no Remounted
  no pointed and no attached and no wrongObj and no misplaced and no renamed and no later and no rwAgain and no got
}

// bwrap's own mounts, pivot_root and privilege drop, then the read on the
// block fd
pred setup[g: set Guard] {
  Child.st = Setup and Child.st' = Held
  On' = On + (NoBwrapRemount in g implies none else BwrapRo)
  keepReqs and keepMounts
}

// The helper hands the held child's pidfd to the host
pred send {
  Child.st = Held and HelperDead not in On and HelperReq not in Pending + Served
  Pending' = Pending + HelperReq
  Served' = Served and Target' = Target and keepChild and On' = On and keepMounts
}

// A request of the sandbox's, once the app runs: replayed, or with a pidfd
// of a process in namespaces it made
pred sbxSend[r: Req] {
  Child.st = Running and r in SbxReqM2 + SbxReqOwn and r not in Pending
  Pending' = Pending + r
  Served' = Served and Target' = Target and keepChild and On' = On and keepMounts
}

pred serve[g: set Guard, r: Req] {
  r in Pending and HostDead not in On
  ServeOnce in g implies no Served
  OwnerCheck in g implies nsOf[r] = ChildNs
  Pending' = Pending - r and Served' = Served + r
  Target' = nsOf[r]
  On' = On - Done - Failed
  keepChild and keepMounts
}

pred serving { some Target and HostDead not in On and no (Done + Failed) & On }

// A mount point for m. A link in the middle of its path fails the walk,
// one at its last name is the mount point; or, without the rule, either is
// followed
pred mkpoint[g: set Guard, m: Mnt] {
  serving
  let t = Target {
    m not in t.pointed
    DepthOrder in g implies above[m] in t.attached
    // The root is read-only once remounted: no mount point on it then
    not (m.dest.up = Root and t in Remounted)
    (m in DestMid and NoLinkDest in g) implies {
      On' = On + Failed and pointed' = pointed and misplaced' = misplaced
    } else {
      On' = On and pointed' = pointed + t -> m
      misplaced' = misplaced + (m in DestMid + DestLeaf and NoLinkDest not in g implies t -> m else none -> none)
    }
  }
  attached' = attached and wrongObj' = wrongObj and renamed' = renamed and later' = later
  rwAgain' = rwAgain and Remounted' = Remounted and got' = got and keepChild and keepReqs
}

// A concurrent sandbox renames a mount point the host made in a directory
// it writes, and puts a directory of its own in its place
pred rename[m: Mnt] {
  m in pointExposed and some Target
  let t = Target { m in t.pointed - t.attached and renamed' = renamed + t -> m }
  pointed' = pointed and attached' = attached and wrongObj' = wrongObj and misplaced' = misplaced
  later' = later and rwAgain' = rwAgain and Remounted' = Remounted and got' = got
  keepChild and keepReqs and On' = On
}

// The source's tree moved onto the mount point (move_mount onto its fd:
// where the point went, the mount goes). With the rule, a link in the
// middle of the source's path fails its open, and one at its last name is
// the tree; without it the host follows either to what the link names
pred move[g: set Guard, m: Mnt] {
  serving
  let t = Target {
    m in t.pointed - t.attached
    ((m in SrcMid and NoLinkSource in g) or (m in t.renamed and VerifyAfterMount in g)
      // The kernel: a directory onto the link at a mount point's last name
      or (m in DestLeaf and NoLinkDest in g and m in dirTree)) implies {
      On' = On + Failed and attached' = attached and wrongObj' = wrongObj and misplaced' = misplaced
      later' = later and got' = got
    } else {
      On' = On and attached' = attached + t -> m
      wrongObj' = wrongObj + (follows[g, m] implies t -> m else none -> none)
      misplaced' = misplaced + (m in t.renamed implies t -> m else none -> none)
      later' = later + t -> t.attached -> m
      got' = got + t -> (follows[g, m] implies Hidden else (m in SrcLeaf implies Link else Cfg))
    }
  }
  pointed' = pointed and renamed' = renamed and rwAgain' = rwAgain and Remounted' = Remounted
  keepChild and keepReqs
}

pred remount[g: set Guard] {
  serving
  let t = Target { t not in Remounted and (RemountLast in g implies Mnt in t.attached) and Remounted' = Remounted + t }
  pointed' = pointed and attached' = attached and wrongObj' = wrongObj and misplaced' = misplaced
  renamed' = renamed and later' = later and rwAgain' = rwAgain and got' = got
  keepChild and keepReqs and On' = On
}

pred done {
  serving and Mnt in Target.attached and Target in Remounted
  On' = On + Done
  keepChild and keepReqs and keepMounts
}

// The host gives up at any point of an attach
pred fail { serving and On' = On + Failed and keepChild and keepReqs and keepMounts }

pred hostCrash { HostDead not in On and On' = On + HostDead and keepChild and keepReqs and keepMounts }

pred helperByte {
  HelperDead not in On and Done in On and Byte not in On
  On' = On + Byte and keepChild and keepReqs and keepMounts
}

// Any answer but done, or the host's socket closing once the request is
// sent: the helper ends, its end of the pipe with it
pred helperFail[g: set Guard] {
  HelperDead not in On and HelperReq in Pending + Served and Done not in On
  some (Failed + HostDead) & On
  Child.st' = (KillBeforeRelease in g and Child.st = Held implies Dead else Child.st)
  On' = On + HelperDead and keepReqs and keepMounts
}

pred helperCrash { HelperDead not in On and On' = On + HelperDead and keepChild and keepReqs and keepMounts }

// The read on the block fd returns, on the byte or on EOF; the child
// execs the FHS env's init
pred release[g: set Guard] {
  Child.st = Held and some (Byte + HelperDead) & On
  Child.st' = (ChildCheck in g and not (BwrapRo in On or ChildNs in Remounted) implies Dead else Running)
  On' = On and keepReqs and keepMounts
}

// The sandbox, holding every capability in the namespaces it made, makes
// what the host attached there writable again
pred sbxRemount {
  Child.st = Running and some SbxNs.attached & readOnly
  rwAgain' = rwAgain + SbxNs -> (SbxNs.attached & readOnly)
  pointed' = pointed and attached' = attached and wrongObj' = wrongObj and misplaced' = misplaced
  renamed' = renamed and later' = later and Remounted' = Remounted and got' = got
  keepChild and keepReqs and On' = On
}

pred stutter { keepChild and keepReqs and keepMounts and On' = On }

pred system[g: set Guard, e: set Env] {
  init
  always (
    stutter or setup[g] or send or remount[g] or done or fail or helperByte or helperFail[g] or release[g]
    or sbxRemount
    or (Crashes in e and (hostCrash or helperCrash))
    or (some r: Req | serve[g, r] or sbxSend[r])
    or (some m: Mnt | mkpoint[g, m] or rename[m] or move[g, m])
  )
}

// m, in the child's namespace, as configured: attached, the configured
// source's tree at the configured destination, and nothing attached above
// it later to hide it
pred asConfigured[m: Mnt] {
  m in ChildNs.attached - ChildNs.wrongObj - ChildNs.misplaced
  no p: above[m] | p in m.(ChildNs.later)
}

// ---------------------------------------------------------------------
// Properties. Scope: the three mounts, both requests.

// L12. The app never runs without every configured mount as configured
// (ChildCheck: a child released early, on EOF after a crash or after a
// failure, exits; RemountLast: a read-only root means every mount is
// attached; NoBwrapRemount: nothing else makes the root read-only;
// DepthOrder; the link and rename guards).
assert L12allMounts { system[Guard, Env] implies always (Child.st = Running implies all m: Mnt | asConfigured[m]) }
check L12allMounts for 3 but 1..18 steps expect 0

// L12, reverts. Without ChildCheck the helper's or the host's crash
// closes the pipe and the child runs without its mounts: killing it first
// can't be done by a process that is gone, so KillBeforeRelease alone
// doesn't hold L12. Without RemountLast the root turns read-only before
// the last mount, and a crash then passes the check. Without
// NoBwrapRemount the root is read-only from bwrap's setup, so the check
// passes on any early release.
assert L12revertCheck { system[Guard - ChildCheck, Env] implies always (Child.st = Running implies all m: Mnt | asConfigured[m]) }
check L12revertCheck for 3 but 1..18 steps expect 1
assert L12revertLast { system[Guard - RemountLast, Env] implies always (Child.st = Running implies all m: Mnt | asConfigured[m]) }
check L12revertLast for 3 but 1..18 steps expect 1
assert L12revertBwrap { system[Guard - NoBwrapRemount, Env] implies always (Child.st = Running implies all m: Mnt | asConfigured[m]) }
check L12revertBwrap for 3 but 1..18 steps expect 1
// Without DepthOrder Shared lands on Guarded's mount point after it and
// hides it.
assert L12revertDepth { system[Guard - DepthOrder, Env] implies always (Child.st = Running implies all m: Mnt | asConfigured[m]) }
check L12revertDepth for 3 but 1..18 steps expect 1

// L12 without KillBeforeRelease: ChildCheck alone holds it. And without
// ChildCheck, KillBeforeRelease holds it only where nothing crashes.
assert L12withoutKill { system[Guard - KillBeforeRelease, Env] implies always (Child.st = Running implies all m: Mnt | asConfigured[m]) }
check L12withoutKill for 3 but 1..18 steps expect 0
assert L12killNoCrash { system[Guard - ChildCheck, none] implies always (Child.st = Running implies all m: Mnt | asConfigured[m]) }
check L12killNoCrash for 3 but 1..18 steps expect 0

// L12, premise: the app runs with every mount.
run L12premise { system[Guard, Env] and eventually Child.st = Running } for 3 but 1..18 steps expect 1
// L12, premise: a failed attach ends with the child dead, the app never run.
run L12failPremise { system[Guard, Env] and eventually (Failed in On and Child.st = Dead) } for 3 but 1..18 steps expect 1

// L13. The host serves one request per launch, the helper's, and
// attaches only into M2 (ServeOnce, OwnerCheck: either is enough, as the
// app never runs before the helper's request is served, L12).
assert L13heldOnce { system[Guard, Env] implies always (Target in ChildNs and lone Served) }
check L13heldOnce for 3 but 1..18 steps expect 0
// L13, reverts: without ServeOnce the app's request with a pidfd in M2 is
// served again, and the host stacks the mounts again over the running app;
// without both, its request with a pidfd of its own namespaces is served.
// Without OwnerCheck alone it holds.
assert L13revertOnce { system[Guard - ServeOnce, Env] implies always (Target in ChildNs and lone Served) }
check L13revertOnce for 3 but 1..18 steps expect 1
assert L13revertOwner { system[Guard - OwnerCheck, Env] implies always (Target in ChildNs and lone Served) }
check L13revertOwner for 3 but 1..18 steps expect 0
assert L13revertBoth { system[Guard - ServeOnce - OwnerCheck, Env] implies always Target in ChildNs }
check L13revertBoth for 3 but 1..18 steps expect 1

// L14. The root is read-only before the app runs (RemountLast, and
// ChildCheck when the child is released without it).
assert L14rootRo { system[Guard, Env] implies always (Child.st = Running implies ChildNs in Remounted) }
check L14rootRo for 3 but 1..18 steps expect 0
assert L14revertCheck { system[Guard - ChildCheck, Env] implies always (Child.st = Running implies ChildNs in Remounted) }
check L14revertCheck for 3 but 1..18 steps expect 1

// L15. Nothing is attached but the object at the configured path, found
// without following a link, and only at the configured path: a link the
// sandbox put in the middle of a source's or a mount point's path fails
// the attach, one at the last name of a source is attached as the link,
// one at the last name of a mount point gets the mount on top of it, and a
// mount point a concurrent sandbox renamed fails the attach (NoLinkSource,
// NoLinkDest, VerifyAfterMount).
assert L15noLinks { system[Guard, Env] implies always all n: Ns | no n.wrongObj + n.misplaced }
check L15noLinks for 3 but 1..18 steps expect 0
assert L15revertSource { system[Guard - NoLinkSource, Env] implies always all n: Ns | no n.wrongObj + n.misplaced }
check L15revertSource for 3 but 1..18 steps expect 1
assert L15revertDest { system[Guard - NoLinkDest, Env] implies always all n: Ns | no n.wrongObj + n.misplaced }
check L15revertDest for 3 but 1..18 steps expect 1
assert L15revertVerify { system[Guard - VerifyAfterMount, Env] implies always all n: Ns | no n.wrongObj + n.misplaced }
check L15revertVerify for 3 but 1..18 steps expect 1

// L15, what a link gives: a link at the last name of a source, attached
// as the link, gives the sandbox nothing it doesn't reach already, Hidden
// least of all. Revert: without NoLinkSource the host follows the link
// and attaches Hidden.
assert L15reach { system[Guard, Env] implies always all n: Ns | Hidden not in reach[n] }
check L15reach for 3 but 1..18 steps expect 0
assert L15reachRevert { system[Guard - NoLinkSource, Env] implies always all n: Ns | Hidden not in reach[n] }
check L15reachRevert for 3 but 1..18 steps expect 1

// L15, premises: the app runs with a link at the last name of Secret's
// source attached as the link, and with Guarded on top of a link at its
// mount point's last name.
run L15leafSource { system[Guard, Env] and eventually (Child.st = Running and Link in ChildNs.got) }
  for 3 but 1..18 steps expect 1
run L15leafDest { system[Guard, Env] and eventually (Child.st = Running and Guarded in DestLeaf) } for 3 but 1..18 steps expect 1

// L16. A mount configured read-only stays read-only: the host never
// attaches into namespaces the sandbox holds capabilities in (L13), and
// the app holds none in M2 (L4).
assert L16roStays { system[Guard, Env] implies always no rwAgain }
check L16roStays for 3 but 1..18 steps expect 0
assert L16revertBoth { system[Guard - ServeOnce - OwnerCheck, Env] implies always no rwAgain }
check L16revertBoth for 3 but 1..18 steps expect 1
