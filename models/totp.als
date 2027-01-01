module totp
open util/ordering[Step] as timeOrder

sig Request {}
sig Step {}
one sig Broker {
  var desktop: set Request,
  var live: set Request,
  var used: set Step,
  var approved: Request -> Step
}

pred request[r: Request] {
  r not in Broker.live + Broker.approved.Step + Broker.desktop
  Broker.desktop' = Broker.desktop
  Broker.live' = Broker.live + r
  Broker.used' = Broker.used
  Broker.approved' = Broker.approved
}

pred desktopAnswer[r: Request] {
  r in Broker.live
  Broker.live' = Broker.live - r
  Broker.used' = Broker.used
  Broker.approved' = Broker.approved
  Broker.desktop' = Broker.desktop + r
}

pred expire {
  Broker.desktop' = Broker.desktop
  Broker.live' in Broker.live
  Broker.used' = Broker.used
  Broker.approved' = Broker.approved
}

pred accept[r: Request, s, now: Step] {
  r in Broker.live
  s in now + timeOrder/prev[now] + timeOrder/next[now]
  s not in Broker.used
  Broker.used' = Broker.used + s + timeOrder/prevs[s]
  Broker.desktop' = Broker.desktop
  Broker.live' = Broker.live - r
  Broker.approved' = Broker.approved + r->s
}

fact protocol {
  no Broker.live + Broker.used + Broker.desktop
  no Broker.approved
  always (expire or (some r: Request | request[r] or desktopAnswer[r] or (some s, now: Step | accept[r,s,now])))
}

// totp.go consume: a verified time step is spent across requests.
check SingleUse { always all s: Step | lone Broker.approved.s } for 3 but 6 steps expect 0
run TwoRequests { eventually #Broker.approved = 2 } for 3 but 6 steps expect 1

// consent.go: only a live ticket can become an approval.
check LiveOnly { always (Broker.approved' - Broker.approved) in Broker.live -> Step } for 3 but 6 steps expect 0
run AfterExpiry { eventually (some Broker.live and after (no Broker.live and eventually some Broker.approved)) } for 3 but 6 steps expect 1

// totp.go consume: after a match, no earlier step can be approved.
check Increasing {
  always all r: Request, s: Step | r->s in (Broker.approved' - Broker.approved)
    implies Request.(Broker.approved) in timeOrder/prevs[s]
} for 3 but 6 steps expect 0
run Adjacent { eventually (some r: Request, s, now: Step | s != now and accept[r,s,now]) } for 3 but 6 steps expect 1

// pending.resolve in consent.go: either desktop answer excludes a code and vice versa.
check OneAnswer { always no (Broker.desktop & Broker.approved.Step) } for 3 but 6 steps expect 0
run BothRoutes { eventually (some Broker.desktop and some Broker.approved) } for 3 but 6 steps expect 1
