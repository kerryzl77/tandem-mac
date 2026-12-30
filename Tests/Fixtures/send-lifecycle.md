# Send lifecycle contract

**At most one activation per authorized attempt.** Once Return or a click may have reached another app, investigate the destination. A successful click, a tool acknowledgement and model output each fall short of receiver evidence. If investigation stays inconclusive, tell the user the first message may still arrive and a retry may send a duplicate. Wait for fresh explicit authorization before another attempt. A late matching receipt closes the request and suppresses any retry still awaiting dispatch.

Run from this directory with Python 3.9+ and the standard library. Compare the derived test cases to the file used by the Swift session tests.

```sh
python3 -B -m unittest -v test_send_lifecycle
python3 -B test_send_lifecycle.py --check send-vectors.json
```

The first command checks all reachable transitions, boundary cases and 12 deliberately broken variants. The CLI derives the boundary cases from the model and compares them to fixed expectations. An optional input file must match the derived JSON. The CLI never calls Swift, a network service, the desktop or a private trace.

## Scope and evidence

The finite model follows one immutable request and one possible newly authorized retry. Each attempt is bound to a recipient, complete draft, intended target and revision. The initial policy has already been selected. A replacement starts a new instance. Prior callbacks are classified as stale relative to the current instance. Tests in Swift must verify that classification, the target binding and the policy choice themselves.

| Event | Required observation at the Swift boundary |
| --- | --- |
| `validate` | Verified ordinary review, explicit approval card, or a qualifying exact typed waiver. |
| `tick`, `tab`, `yes`, `expire` | A full visible second of the default five, eligible bare Tab, explicit button or typed Yes, and unanswered explicit expiry respectively. The model abstracts audio freshness, rendering and the 15-second explicit clock. |
| `cancel`, `stop`, target or draft change | Revoke before activation, including after a decision. After activation hold further attempts while preserving possible late effects. |
| `reserve`, `post` | Record the attempt before posting input. A loss in between goes to investigation even when the model knows no input occurred. Recheck the target before posting. |
| `ack`, `commit`, `receipt` | Local completion, independent receiver effect, and positive matching evidence. Receipt may precede acknowledgement. |
| `recover`, `investigate`, `inconclusive`, `absence_proved` | Reopen an unresolved reservation or inspect a post, then report uncertainty or definitive non-delivery. An empty field or delayed read alone cannot prove absence. |
| `disclose_risk`, `retry_by_user` | Explain possible duplication, then obtain a new explicit instruction specific to this retry. The bounded model also asks before retrying a posted attempt with proven non-delivery. |
| `retry_commit`, `retry_reject` | Independent outcome of the newly authorized attempt. A late first effect can still arrive. |

The exported rows contain `policy`, space-separated `events`, initial review result `allowed`, final `phase`, number of activations `posts`, and receiver count `effects`. The two-effect vector deliberately demonstrates the limit of an opaque UI. A second authorization after disclosure can produce two deliveries. A receiver with atomic idempotency could enforce a stronger guarantee.

## Proof boundary

Breadth-first search closes the reachable graph of 585 states and 19,890 event edges, including ignored events. The monitor checks ordered decisions, cancellation, stale callbacks, activation counts, retry authority and receipt-backed success. Each safety failure includes a shortest event prefix. Two fixed-point checks remove states whose enabled progress edges all reach settled states. A remaining dead end or cycle fails. Assume disruptions eventually cease, recovery runs, clocks advance and enabled progress eventually occurs. An unresolved handoff can settle without a user reply. With a reliable receiver and no interruption, ordinary and waived sends must reach evidenced delivery. The mutations include a frozen timer and a silent loss to challenge both progress checks.

This is a specification. A passing model gives no credit for missing native behavior. Compare `TandemApp/Controls.swift`, `TandemSession/Loop.swift` and `TandemSession/Renewal.swift` against the vectors. Require separate evidence of durable crash recovery, matching destination receipts, the duplicate warning and a fresh user decision. Live microphone cancellation, physical Tab and display focus remain signed Mac checks.
