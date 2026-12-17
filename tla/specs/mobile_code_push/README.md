# Code notification recovery

This companion to [MobilePush](../mobile_push/README.md) models the independent
Code inbox. Pick one phone and any committed turn. The model separates owner
reads, app presentation, transfer attempts and responses. A second turn can
arrive between any two of these operations. An uncertain outcome can be
corrected while an owner read is still in transit.

The holds check requires recovery of all committed turns, exact read revisions,
a durable limit on paid transport attempts, and a current pairing before
selecting the sender. A waiting socket alone cannot satisfy delivery. Only
the engine's work has weak fairness. A platform can drop every push, so the
inbox can remain unread even after the attempts end.

The six mechanism checks each remove one protection. The witnesses cover a
retry after a lost answer, an unread correction and an unread notice whose
verification attempts ended before a transport could be selected. The lease models one task
on one phone. Native client display and vendor execution are outside this model.

## Checks

The base check enumerated 5,937 distinct states with two turns, one permitted
crash, three preflight deferrals and three transport attempts per revision.
The larger local run enumerated 41,874 distinct states with three turns,
two crashes and four of each attempt. The larger limits apply only to the model.

All six mechanism checks failed their target property with that protection
disabled. All three witnesses were reachable at both sizes. With
`BoundDeferrals` off, the verifier can keep leasing and deferring an unread
notice forever. With the limit on, a third failed preflight ends scheduled
delivery for that revision. It leaves the inbox entry unread and spends
no transport attempt. A verified correction starts a fresh pair of budgets.

These bounded checks make no claim about delivery by an operating system.
