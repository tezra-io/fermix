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

The five mechanism checks each remove one protection. The witnesses cover a
retry after a lost answer and an unread correction. The lease models one task
on one phone. Native client display and vendor execution are outside this model.

## Checks

The base check enumerated 1,875 distinct states with two turns, one permitted
crash and three attempts per revision. The larger local run enumerated
10,026 distinct states with three turns, two crashes and four attempts.
All five mechanism checks failed their target property when their named
protection was disabled, and both witnesses were reachable in both runs.
The larger cap is a model parameter only. The engine limit stays at three.
These bounded checks make no claim about delivery by an operating system.
