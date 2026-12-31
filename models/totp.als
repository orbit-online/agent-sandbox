module totp
open util/ordering[Step] as timeOrder

sig Request {}
sig Step {}
one sig Broker {
  var live: set Request,
  var used: set Step,
  var approved: Request -> Step
}

pred prepare[r: Request] {
  r not in Broker.live + Broker.approved.Step
  Broker.live' = Broker.live + r
  Broker.used' = Broker.used
  Broker.approved' = Broker.approved
}

pred expire {
  Broker.live' in Broker.live
  Broker.used' = Broker.used
  Broker.approved' = Broker.approved
}

pred accept[r: Request, s, now: Step] {
  r in Broker.live
  s in now + timeOrder/prev[now] + timeOrder/next[now]
  s not in Broker.used
  Broker.used' = Broker.used + s + timeOrder/prevs[s]
  Broker.live' = Broker.live - r
  Broker.approved' = Broker.approved + r->s
}

fact protocol {
  no Broker.live + Broker.used
  no Broker.approved
  always (expire or (some r: Request | prepare[r] or (some s, now: Step | accept[r,s,now])))
}

// totp.go consume: a verified time step is spent across requests.
check SingleUse { always all s: Step | lone Broker.approved.s } for 3 but 6 steps expect 0
run TwoRequests { eventually #Broker.approved = 2 } for 3 but 6 steps expect 1

// totp.go approve: only a live ticket can become an approval.
check LiveOnly { always (Broker.approved' - Broker.approved) in Broker.live -> Step } for 3 but 6 steps expect 0
run AfterExpiry { eventually (some Broker.live and after (no Broker.live and eventually some Broker.approved)) } for 3 but 6 steps expect 1

// totp.go consume: after a match, no earlier step can be approved.
check Increasing {
  always all r: Request, s: Step | r->s in (Broker.approved' - Broker.approved)
    implies Request.(Broker.approved) in timeOrder/prevs[s]
} for 3 but 6 steps expect 0
run Adjacent { eventually (some r: Request, s, now: Step | s != now and accept[r,s,now]) } for 3 but 6 steps expect 1
