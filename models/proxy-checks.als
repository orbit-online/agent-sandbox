/*
 * The D-Bus proxy's properties (README.md, D1, D2, D4 and D5) over the system in
 * proxy.als. Each claim has a `run` for its premise, so a check can't
 * hold vacuously, and a revert check per guard that enforces it: the
 * same claim without the guard, which must fail (`expect 1`).
 */
open proxy

// HIDE: Guard

// D1. Nothing reaches a name or method outside the rules: a call
// reaches its destination only when the rules let the client call that
// method there, by the name or by its owner's unique name as the proxy
// saw it own the name (Verdict: verdict and judgeClient).
assert D1rules { system[Guard] implies always no Overreached }
check D1rules for 3 but 2 Client, 1 Peer, 2 Name, 1 Method, 2 Serial, 1..6 steps expect 0

// D1, revert: without Verdict a call passes to any name.
assert D1revertVerdict { system[Guard - Verdict] implies always no Overreached }
check D1revertVerdict for 3 but 2 Client, 1 Peer, 2 Name, 1 Method, 2 Serial, 1..6 steps expect 1

// D1's premise: a call the rules allow reaches its name's owner by the
// owner's unique name, which the proxy learned when the name changed
// hands.
run D1premise {
  system[Guard]
  eventually some c: Client, s: Serial, p: Peer, m: Method |
    m in allowed[c, p] and call[Guard, c, s, p, m] and after s -> p in c.pend
} for 3 but 2 Client, 1 Peer, 2 Name, 1 Method, 2 Serial, 1..8 steps expect 1

// D2. A reply only answers a call let through: no two calls the proxy let
// through await replies on one serial (SerialReuse: expectFromBus ends
// the connection), a reply reaches a client only for a serial awaiting
// one (ReplyAwaited: judgeBus's awaitBus) and, for a call to the bus,
// only from the bus (BusSender: judgeBus), and a client's reply reaches
// only a peer whose call to it awaits one (PeerAwaited: judgeClient's
// awaitPeer).
assert D2replies {
  system[Guard] implies always {
    all c: Client, s: Serial | lone c.awaiting[s]
    no Misanswered + Fooled
  }
}
check D2replies for 3 but 2 Client, 1 Peer, 2 Name, 1 Method, 2 Serial, 1..6 steps expect 0

// D2, reverts: without SerialReuse a second call on a pending serial
// overwrites the first, and the bus's reply to one is read as the
// other's; without ReplyAwaited an unasked reply passes; without
// BusSender a peer answers a call to the bus; without PeerAwaited a
// client answers a call it never got.
assert D2revertSerial { system[Guard - SerialReuse] implies always all c: Client, s: Serial | lone c.awaiting[s] }
check D2revertSerial for 3 but 2 Client, 1 Peer, 2 Name, 1 Method, 2 Serial, 1..6 steps expect 1
assert D2revertAwaited { system[Guard - ReplyAwaited] implies always no Misanswered }
check D2revertAwaited for 3 but 2 Client, 1 Peer, 2 Name, 1 Method, 2 Serial, 1..6 steps expect 1
assert D2revertBusSender { system[Guard - BusSender] implies always no Misanswered }
check D2revertBusSender for 3 but 2 Client, 1 Peer, 2 Name, 1 Method, 2 Serial, 1..6 steps expect 1
assert D2revertPeer { system[Guard - PeerAwaited] implies always no Fooled }
check D2revertPeer for 3 but 2 Client, 1 Peer, 2 Name, 1 Method, 2 Serial, 1..6 steps expect 1

// D2's premise: replies reach clients from a peer and from the bus, and
// a client's reply reaches the peer that called it.
run D2premise {
  system[Guard]
  eventually some p: Peer, c: Client, s: Serial | c.pend[s] in Name + Party and reply[Guard, p, c, s]
  eventually some c: Client, s: Serial | c.pend[s] = Bus and reply[Guard, Bus, c, s]
  eventually some p: Peer, c: Client, s: Serial | clientReply[Guard, c, p, s]
} for 3 but 2 Client, 1 Peer, 2 Name, 1 Method, 2 Serial, 1..8 steps expect 1

// D4. No eavesdropping: a client gets no call addressed to another
// (NoEavesdrop: readsOthersTraffic refuses eavesdropping match rules and
// BecomeMonitor, whatever the rules).
assert D4noEavesdrop { system[Guard] implies always no Overheard }
check D4noEavesdrop for 3 but 2 Client, 1 Peer, 2 Name, 1 Method, 2 Serial, 1..6 steps expect 0

// D4, revert: without NoEavesdrop a client's match rule gets it another's
// calls.
assert D4revert { system[Guard - NoEavesdrop] implies always no Overheard }
check D4revert for 3 but 2 Client, 1 Peer, 2 Name, 1 Method, 2 Serial, 1..6 steps expect 1

// D4's premise: a call reaches a peer while another client is registered.
run D4premise {
  system[Guard]
  eventually some c: Registered - Closed, s: Serial, n: Name, m: Method |
    some Registered - Closed - c and n.owner in Peer and call[Guard, c, s, n, m] and m in allowed[c, n]
} for 3 but 2 Client, 1 Peer, 2 Name, 1 Method, 2 Serial, 1..6 steps expect 1

// D5. A method no rule lists reaches no one: while the rules of no name
// list m, no call of m by any client reaches a party, by a well-known or
// a unique name, however name ownership changes (Verdict). m stands for
// the portal's OpenURI with the open-uri feature off: the body of that
// feature holds the only rule that lists it (nix/home/sandbox/dbus.nix).
// It is the call that makes the host open, and fetch, a URI the sandbox
// chooses.
assert D5unlisted {
  all m: Method | system[Guard] and no Rules.calls.m implies always no Client.reached[m]
}
check D5unlisted for 3 but 2 Client, 1 Peer, 2 Name, 2 Method, 2 Serial, 1..6 steps expect 0

// D5, revert: without Verdict the call passes.
assert D5revertVerdict {
  all m: Method | system[Guard - Verdict] and no Rules.calls.m implies always no Client.reached[m]
}
check D5revertVerdict for 3 but 2 Client, 1 Peer, 2 Name, 2 Method, 2 Serial, 1..6 steps expect 1

// The limit of D5: the method has to be gone from the rules of every
// name. A method missing from the rules of one name still reaches the
// owner of that name while the rules of another name it owns list it, by
// its unique name or by the other name (the proxy holds a unique name to
// the rules of every name it owned). So the switch closes OpenURI only
// while no rule of the launcher's own lists it under a name the portal
// process holds.
assert D5oneNameOnly {
  all n: Name, m: Method |
    system[Guard] and m not in n.(Rules.calls) implies always no n.owner & Client.reached[m]
}
check D5oneNameOnly for 3 but 2 Client, 1 Peer, 2 Name, 2 Method, 2 Serial, 1..6 steps expect 1

// The premise of D5: a method the rules list reaches the owner of its
// name, while another method goes unlisted.
run D5premise {
  system[Guard]
  some m: Method | no Rules.calls.m
  eventually some m: Method, n: Name | n -> m in Rules.calls and some n.owner & Client.reached[m]
} for 3 but 2 Client, 1 Peer, 2 Name, 2 Method, 2 Serial, 1..6 steps expect 1
