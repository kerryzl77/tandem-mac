# Future improvements

These checks remain open for a future signed release. The current source is available for local builds and testing.

- [ ] **Spoken task switching.** Compare adding a second task with replacing the first. Check the recognized words and the order in which the model receives them. Measure time to the first relevant action, verify its target and record repeated cues. Check that Tandem returns to the original task when asked. Score recognition, timing and intent separately without adding a time limit.

- [ ] **Content visibility.** Keep the corrected recipe visible across an app switch and a progress question in one run. Check whether a pin was requested and whether it stayed visible. Verify one submission and the correct open PDF.

- [ ] **Resume and delivery.** After Stop and relaunch, score finding the right record separately from acting on it. Test running, finished and expired work. Keep unrelated watches paused. Compare an empty destination, an older identical receipt and a confirmed receipt for the current task. Count only deliveries still owed.

- [ ] **Watch timing.** Correct the destination on each side of a scheduled check without a follow-up cue. Overlap a due check with connection renewal. Verify the corrected destination, original deadline, one result for each owed check and explicit cancellation in a separate trial.

- [ ] **Mock payments.** Trace the missing receipt and the two receipts seen with overlapping input. Distinguish physical input from app dispatch around Yes. Check pointer movement with a single driver first. Expect zero charges after No or silence and exactly one for the expected amount after Yes.

- [ ] **Connection loss.** Exercise the signed app during countdown, after dispatch with delivery uncertain and after confirmed receipt. Verify Stop during the gap, fresh state, independent receipt counts and a working next instruction. Record isolated probes and automatic renewals separately.

- [ ] **Signed acceptance.** Retain each first miss and its retries. Complete the messaging, app switching, cart, watch, Stop, payment and reconnect checks on one signed candidate, then verify a recorded owner task through its actual outcome on that same build.
