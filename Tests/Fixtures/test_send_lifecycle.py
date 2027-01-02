"""Exhaustive send contract. See send-lifecycle.md for scope and Swift boundaries."""
import argparse
from collections import deque
import json
from pathlib import Path
from typing import NamedTuple
import unittest


class State(NamedTuple):
    policy: str
    phase: str = "draft"
    seconds: int = 0
    stopped: bool = False
    retried: bool = False
    # A distinct user instruction owns its own card and matching receipt.
    # A reply to a recovery prompt still refers to the original request.
    independent: bool = False
    # Independent receiver facts. These survive loss even when the sender is offline.
    posts: int = 0
    pending: int = 0  # Bit 1 first attempt, bit 2 retry. Same for effects.
    effects: int = 0


START = tuple(State(policy) for policy in ("routine", "explicit"))
BEFORE = {"draft", "timer", "manual", "ready", "reserved", "retry_prompt", "warned"}
SUSPENDED = {"asleep"}
INVESTIGATE = {"posted", "offline", "inspect", "unknown"}
OUTCOME = {"cancelled", "unknown", "warned", "retry_prompt", "failed", "delivered"}
STALE = {"old_answer", "old_tab", "old_timer", "old_ack", "wrong_receipt", "old_action"}
INTERRUPT = {"cancel", "stop", "escape", "keyboard_takeover", "outside_click", "display_changed",
             "stale_frame", "password", "os_control"}
# These observations never restart, veto or approve the current request. An explicit
# user withdrawal is its own event even when the draft is also being edited.
SAME_CONTEXT = {"repaint", "swap_7_9", "label_changed", "control_moved", "draft_changed",
                "recipient_changed", "same_app_window_changed", "app_changed", "voice_heard", "motion"}
# Fresh intent is an input, never inferred from a repaint, reconnect or stale response.
# The new instruction may begin in a different app from the old one.
SEND = {"fresh_same", "fresh_cross_app", "fresh_opaque", "fresh_cross_app_opaque"}
MANUAL = {"fresh_payment", "fresh_deletion"}
FRESH = SEND | MANUAL
REPLACEABLE = {"delivered", "cancelled", "failed", "posted", "inspect", "unknown", "warned", "retry_prompt"}
FAULTS = {"disconnect", "crash"}
EVENTS = sorted(STALE | INTERRUPT | FAULTS | FRESH | SAME_CONTEXT | {
    "no", "sleep", "wake",
    "validate", "tick", "tab", "yes", "typed_yes", "expire", "review_unavailable", "reserve",
    "post", "ack", "investigate", "recover", "commit", "reject", "receipt",
    "retry_commit", "retry_reject", "disclose_risk", "absence_proved", "inconclusive",
    "retry_by_user", "automatic_retry", "status",
})


def step(s, event, fault=None):
    """One serialized observation. Unmatched, late and duplicate events stutter."""
    p = s.phase

    def move(phase, seconds=0, **changes):
        return s._replace(phase=phase, seconds=seconds, **changes)

    # Only an active countdown sleeps here. Receiver outcomes for an earlier
    # attempt may still settle independently during suspension.
    if event == "sleep" and p == "timer":
        if fault == "sleep_ignored":
            return s
        return move("asleep", stopped=True)
    if p == "asleep" and event == "wake":
        if fault == "wake_restart":
            return move("timer", seconds=5, stopped=False)
        return move("cancelled")
    if event in SAME_CONTEXT:
        if event == "motion" and fault == "motion_restart" and p == "timer":
            return move("timer", seconds=5)
        if fault == "veto_" + event and p == "reserved":
            return move("cancelled", stopped=True)
        return s
    if event in FRESH and p in REPLACEABLE and not s.retried:
        if fault == "repeat_tag" and s.stopped:
            return s
        if fault == "same_app" and "cross_app" in event:
            return s
        if fault == "readback" and "opaque" in event:
            return s
        if fault == "need_warning" and p == "unknown":
            return s
        manual = event in MANUAL and fault != "manual_timer"
        return move("manual" if manual else "timer", seconds=0 if manual else 5,
                    policy="explicit" if manual else "routine", stopped=False,
                    retried=True, independent=True)
    if event in STALE:
        if fault == "stale" and event == "old_timer" and p == "timer":
            return move("ready")
        return s
    if event in INTERRUPT:
        if fault == "ignore_click_on_card" and event == "outside_click" and p == "timer":
            return s
        if fault == "ignore_" + event and p == "reserved":
            return s
        if fault == "lose_cancel" and p == "reserved":
            return s
        if p in BEFORE:
            return move("cancelled", stopped=True)
        if p in INVESTIGATE:
            return s._replace(stopped=True)  # A click may already have happened.
    if event in FAULTS:
        if p in {"reserved", "posted", "inspect"}:
            if fault == "forget" and event == "crash" and p == "posted":
                return move("draft")
            return move("offline")
        if p in {"manual", "timer", "ready"}:
            if fault == "rearm" and event == "disconnect":
                return move("draft")
            return move("cancelled", stopped=True)
        if p == "draft" and (event == "crash" or s.retried):
            return move("cancelled", stopped=True)
    if p == "draft" and event == "validate":
        if fault == "silent_loss":
            return move("cancelled", stopped=True)
        if s.policy == "explicit":
            return move("manual")
        if fault == "bypass":
            return move("ready")
        return move("timer", seconds=10 if fault == "stretch" else 5)
    if p in {"manual", "timer"} and event == "review_unavailable":
        return move("cancelled", stopped=True)
    if p == "manual":
        if event in {"yes", "typed_yes"} or (fault == "manual_tab" and event == "tab"):
            return move("ready")
        if event == "expire" or (event == "no" and fault != "ignore_no"):
            return move("cancelled", stopped=True)
    if p == "timer":
        if event == "yes":  # A button event from another card cannot approve a timer.
            return move("cancelled", stopped=True)
        if event in {"tab", "typed_yes"}:
            return move("ready")
        if event == "tick":
            if fault == "freeze":
                return s
            if s.seconds == 1 or fault == "rush":
                return move("ready")
            return s._replace(seconds=s.seconds - 1)
    if p == "ready" and event == "reserve":
        return move("reserved")
    if event == "post" and (p == "reserved" or (fault == "double" and p == "posted")):
        attempt = 2 if s.retried else 1
        return move("posted", posts=s.posts + 1, pending=s.pending | attempt)
    # A late effect may still land after Stop, crash or a distinct authorization.
    for attempt, prefix in ((1, ""), (2, "retry_")):
        if s.pending & attempt:
            if event == prefix + "commit":
                return s._replace(pending=s.pending ^ attempt, effects=s.effects | attempt)
            if event == prefix + "reject":
                return s._replace(pending=s.pending ^ attempt)
    if p == "offline" and event == "recover":
        return move("unknown" if fault == "skip_investigation" else "inspect")
    if p == "posted" and event in {"ack", "investigate"}:
        if fault == "trust_ack" and event == "ack":
            return move("delivered")
        return move("inspect")
    # A delayed receipt of the original request cannot settle a different one.
    evidence = s.effects & 2 if s.independent and fault != "stale_receipt" else s.effects
    if p not in {"offline", "asleep"} and event == "receipt" and evidence:
        return move("delivered")
    if p in {"inspect", "unknown", "warned"}:
        if event == "absence_proved" and not s.pending and not s.effects:
            return move("failed" if s.retried or s.stopped else "retry_prompt")
        if p == "inspect" and event == "inconclusive":
            return move("unknown")
        if p == "unknown" and not s.stopped and not s.retried and event == "disclose_risk":
            return move("warned")
        if fault == "retry_blind" and event == "retry_by_user":
            return move("ready", retried=True)
    if p in {"retry_prompt", "warned"} and (event == "retry_by_user" or
                                            (fault == "retry_auto" and event == "automatic_retry")):
        # A new instruction does not inherit the previous decision.
        return move("ready" if fault == "retry_bypass" else "draft", retried=True)
    return s


def violation(s, event, t):
    """Reference properties checked on every edge, including ignored events."""
    if t.posts != s.posts and ((s.phase, event) != ("reserved", "post") or
                              t.posts != s.posts + 1 or t.posts > 1 + int(s.retried)):
        return "duplicate or unprotected dispatch"
    if t.effects & t.pending or bin(t.effects | t.pending).count("1") > t.posts:
        return "unposted effect"
    if event == "sleep" and s.phase == "timer" and t != s._replace(phase="asleep", seconds=0, stopped=True):
        return "countdown survived sleep"
    if s.phase == "asleep" and t.phase != ("cancelled" if event == "wake" else "asleep"):
        return "wake reused old attempt"
    if event in SAME_CONTEXT and t != s:
        return "same-context change altered action"
    if event in FRESH:
        expected = s
        if s.phase in REPLACEABLE and not s.retried:
            expected = s._replace(stopped=False, retried=True, independent=True)
            if event in SEND:
                expected = expected._replace(policy="routine", phase="timer", seconds=5)
            else:
                expected = expected._replace(policy="explicit", phase="manual", seconds=0)
        if t != expected:
            return "fresh instruction blocked or misrouted"
        return None
    if s.independent != t.independent or s.policy != t.policy:
        return "new instruction without user intent"
    if s.phase == "manual" and event == "no" and t.phase != "cancelled":
        return "ignored refusal"
    if t.retried != s.retried and not (t.retried and event == "retry_by_user" and
                                    s.phase in {"warned", "retry_prompt"}):
        return "automatic retry" if event != "retry_by_user" else "retry without investigation or warning"
    if t.phase == "unknown" and s.phase != "unknown" and (
            s.phase != "inspect" or event != "inconclusive"):
        return "skipped investigation"
    if event in STALE and t != s:
        return "stale response"
    if t.retried != s.retried and t.phase != "draft":
        return "retry bypassed fresh review"
    if t.phase == "timer":
        # A late effect of the first post may change receiver facts while
        # the retry counts down. It must not change the remaining time.
        if s.policy != "routine":
            return "explicit approval bypass"
        if s.phase != "timer":
            if (s.phase, event, t.seconds) != ("draft", "validate", 5):
                return "bad timer"
        elif t.seconds != s.seconds and (event != "tick" or t.seconds != s.seconds - 1):
            return "bad timer"
    if t.effects != s.effects:
        bit = {"commit": 1, "retry_commit": 2}.get(event, 0)
        if not s.pending & bit or t.effects != (s.effects | bit):
            return "effect without a pending post"
    if event in INTERRUPT and s.phase in BEFORE and t.phase != "cancelled":
        return "withdrawn before dispatch"
    if s.phase in {"cancelled", "failed", "delivered"} and t.phase in BEFORE:
        return "terminal reopened"
    if s.stopped and (not t.stopped or t.phase in BEFORE or t.posts != s.posts):
        return "restart after stop"
    if event in FAULTS and s.phase in {"manual", "timer", "ready"} and t.phase != "cancelled":
        return "disconnected card rearmed"
    if event in FAULTS and s.phase in {"reserved", "posted", "inspect"} and t.phase != "offline":
        return "lost reservation"
    if t.phase == "warned" and s.phase != "warned" and (
            s.phase != "unknown" or event != "disclose_risk" or s.retried or s.stopped):
        return "retry without investigation"
    if t.phase == "ready" and s.phase != "ready":
        if s.phase in INVESTIGATE:
            return "retry without investigation or warning"
        elif s.policy == "routine":
            if s.phase != "timer" or not (event in {"tab", "typed_yes"} or (event == "tick" and s.seconds == 1)):
                return "early decision"
        elif s.policy == "explicit" and (s.phase != "manual" or event not in {"yes", "typed_yes"}):
            return "explicit approval bypass"
    if t.phase == "reserved" and s.phase != "reserved" and (s.phase, event) != ("ready", "reserve"):
        return "missing approval"
    if t.phase == "retry_prompt" and s.phase != "retry_prompt" and (
            event != "absence_proved" or s.pending or s.effects or s.retried or s.stopped):
        return "retry without proof"
    if t.phase == "delivered" and s.phase != "delivered" and (
            event != "receipt" or not s.effects or (s.independent and not s.effects & 2)):
        return "missing receiver evidence"
    return None


def explore(fault=None):
    """BFS to closure, retaining a shortest counterexample for every reached state."""
    paths = {s: (s.policy,) for s in START}
    queue = deque(START)
    graph = {}
    while queue:
        s = queue.popleft()
        graph[s] = {}
        for event in EVENTS:
            t = step(s, event, fault)
            problem = violation(s, event, t)
            if problem:
                raise AssertionError(f"{problem}: {' -> '.join(paths[s] + (event,))}")
            graph[s][event] = t
            if t not in paths:
                paths[t] = paths[s] + (event,)
                queue.append(t)
    stable = {"wake", "validate", "tick", "expire", "reserve", "post", "ack", "investigate",
              "recover", "commit", "reject", "receipt", "absence_proved", "inconclusive"}
    stable.update({"retry_commit", "retry_reject", "disclose_risk"})
    settling(graph, paths, stable, OUTCOME, "no fair progress")
    # With a reliable receiver and no intervention every ordinary send must arrive.
    reliable = stable - {"reject", "retry_reject", "inconclusive"}
    clean = {State("routine")}
    work = list(clean)
    while work:
        s = work.pop()
        for event in reliable:
            t = graph[s][event]
            if t not in clean:
                clean.add(t)
                work.append(t)
    settling({s: graph[s] for s in clean}, paths, reliable, {"delivered"}, "silent loss")
    return graph


def settling(graph, paths, events, outcomes, problem):
    # After the last disruption, eventually an enabled progress event fires.
    # Remove states all of whose progress edges lead to already settling states.
    # A dead end or a nonterminal cycle survives the fixed point.
    remaining = {s for s in graph if s.phase not in outcomes or
                 (s.phase == "unknown" and not s.stopped and not s.retried)}
    while remaining:
        settled = set()
        for s in remaining:
            successors = {graph[s][e] for e in events} - {s}
            if successors and successors.isdisjoint(remaining):
                settled.add(s)
        if not settled:
            witness = min((paths[s] for s in remaining), key=lambda p: (len(p), p))
            raise AssertionError(problem + ": " + " -> ".join(witness))
        remaining -= settled


def trace(graph, policy, events):
    state = State(policy)
    for event in events.split():
        state = graph[state][event]
    return state


class SendLifecycle(unittest.TestCase):
    def test_typing_precedes_completed_answer(self):
        for remaining in range(1, 6):
            s = State("routine", phase="timer", seconds=remaining)
            for event in ("keyboard_takeover", "typed_yes", "reserve", "post"):
                s = step(s, event)
            self.assertEqual((s.phase, s.posts), ("cancelled", 0))

    def test_contract(self):
        graph = explore()
        self.assertEqual({s.policy for s in graph}, {"routine", "explicit"})
        self.assertEqual({s.phase for s in graph}, BEFORE | INVESTIGATE | OUTCOME | SUSPENDED)
        self.assertTrue(any(s.phase == "offline" and s.pending for s in graph))
        self.assertTrue(any(s.phase == "unknown" and s.effects for s in graph))
        self.assertTrue(any(s.phase == "delivered" and s.posts == 2 for s in graph))
        print(f"Send contract: {len(graph)} states, {len(graph) * len(EVENTS)} edges")

    def test_fresh_instruction(self):
        graph = explore()
        histories = ["validate " + "tick " * i + stop
                     for i in range(5) for stop in ("stop", "keyboard_takeover", "escape", "disconnect", "outside_click", "sleep wake")]
        histories += ["validate tab reserve keyboard_takeover",
                      "validate tab reserve post disconnect recover inconclusive"]
        for history in histories:
            prior = trace(graph, "routine", history)
            self.assertIn(prior.phase, {"cancelled", "unknown"})
            idle = history + " recover automatic_retry validate old_timer old_tab old_action tick reserve post"
            self.assertEqual(trace(graph, "routine", idle), prior)
            for action in sorted(FRESH):
                with self.subTest(history=history, action=action):
                    review = idle + " " + action + " repaint old_timer old_tab old_answer"
                    if action in SEND:
                        before = trace(graph, "routine", review + " tick" * 4 + " reserve post")
                        self.assertEqual((before.phase, before.seconds, before.posts), ("timer", 1, prior.posts))
                        approve = review + " tick" * 5
                    else:
                        wait = review + " tab" + " tick" * 5
                        self.assertEqual(trace(graph, "routine", wait).phase, "manual")
                        refused = trace(graph, "routine", wait + " no yes reserve post")
                        self.assertEqual((refused.phase, refused.posts), ("cancelled", prior.posts))
                        approve = wait + " yes"
                    sent = trace(graph, "routine", approve + " reserve post retry_commit receipt")
                    self.assertEqual((sent.phase, sent.posts, sent.effects), ("delivered", prior.posts + 1, 2))

    def test_motion_click_and_sleep(self):
        graph = explore()
        four = "validate" + " tick" * 4
        for route in ("motion tick reserve", "tick motion reserve", "tick reserve motion",
                      "tab motion reserve", "tab reserve motion"):
            with self.subTest(route=route):
                sent = trace(graph, "routine", f"{four} {route} post post commit receipt")
                self.assertEqual((sent.phase, sent.posts, sent.effects), ("delivered", 1, 1))
        for route in (four + " outside_click", "validate tick tick tick sleep tick old_timer wake"):
            idle = route + " tick old_timer old_tab old_action reserve post commit receipt"
            stopped = trace(graph, "routine", idle)
            self.assertEqual((stopped.phase, stopped.posts, stopped.effects), ("cancelled", 0, 0))
            fresh = trace(graph, "routine", idle + " fresh_same")
            self.assertEqual((fresh.phase, fresh.seconds, fresh.posts), ("timer", 5, 0))

    def test_sleep_preserves_late_delivery(self):
        graph = explore()
        retry = "validate tab reserve post ack inconclusive disclose_risk retry_by_user validate"
        sent = trace(graph, "routine", retry + " sleep commit wake receipt old_timer reserve post")
        self.assertEqual((sent.phase, sent.posts, sent.effects), ("delivered", 1, 1))

    def test_fresh_after_unknown_needs_no_prompt_callback(self):
        graph = explore()
        lost = "validate tab reserve post disconnect recover inconclusive"
        for event in ("retry_by_user", "automatic_retry", "old_timer"):
            self.assertEqual(trace(graph, "routine", lost + " " + event).phase, "unknown")
        for event in ("fresh_same", "fresh_cross_app"):
            fresh = trace(graph, "routine", lost + " " + event)
            self.assertEqual((fresh.phase, fresh.seconds, fresh.posts), ("timer", 5, 1))

    def test_fresh_after_confirmed_delivery(self):
        graph = explore()
        delivered = "validate tab reserve post commit receipt"
        for event in SEND:
            again = delivered + " " + event
            approved = trace(graph, "routine", again)
            self.assertEqual((approved.phase, approved.seconds, approved.posts), ("timer", 5, 1))
            sent = trace(graph, "routine", again + " tick" * 5 + " reserve post retry_commit receipt")
            self.assertEqual((sent.phase, sent.posts, sent.effects), ("delivered", 2, 3))

    def test_same_context_across_review(self):
        graph = explore()
        changes = " ".join(sorted(SAME_CONTEXT))
        for policy, decision in (("routine", "tick tick tick tick tick"), ("explicit", "yes")):
            with self.subTest(policy=policy):
                events = f"{changes} validate {changes} {decision} {changes} reserve {changes}"
                self.assertEqual(trace(graph, policy, events + " post").posts, 1)
                for interrupt in sorted(INTERRUPT):
                    withdrawn = trace(graph, policy, events + " " + interrupt + " post")
                    self.assertEqual((withdrawn.phase, withdrawn.posts), ("cancelled", 0))

    def test_boundaries(self):
        self.assertEqual(len(derive_vectors()), len(VECTORS))

    def test_bad_models_are_detected(self):
        for fault, reason in (
            ("sleep_ignored", "countdown survived sleep"), ("wake_restart", "wake reused old attempt"),
            ("motion_restart", "same-context change altered action"),
            ("ignore_click_on_card", "withdrawn before dispatch"),
            ("stale", "stale response"), ("lose_cancel", "withdrawn before dispatch"),
            ("manual_tab", "explicit approval bypass"), ("rush", "early decision"),
            ("bypass", "early decision"), ("stretch", "bad timer"),
            ("retry_bypass", "retry bypassed fresh review"),
            ("forget", "lost reservation"), ("trust_ack", "missing receiver evidence"),
            ("skip_investigation", "skipped investigation"),
            ("retry_blind", "retry without investigation or warning"), ("retry_auto", "automatic retry"),
            ("double", "duplicate or unprotected dispatch"), ("freeze", "no fair progress"),
            ("silent_loss", "silent loss"), ("ignore_no", "ignored refusal"),
            *(("veto_" + event, "same-context change altered action") for event in sorted(SAME_CONTEXT)),
            *(("ignore_" + event, "withdrawn before dispatch") for event in sorted(INTERRUPT)),
            ("stale_receipt", "missing receiver evidence"),
            ("repeat_tag", "fresh instruction blocked or misrouted"),
            ("same_app", "fresh instruction blocked or misrouted"),
            ("readback", "fresh instruction blocked or misrouted"),
            ("need_warning", "fresh instruction blocked or misrouted"),
            ("manual_timer", "fresh instruction blocked or misrouted"),
            ("rearm", "disconnected card rearmed"),
        ):
            with self.subTest(fault=fault):
                with self.assertRaisesRegex(AssertionError, reason):
                    explore(fault)


# Swift conformance vectors. Structural event names and receiver counts only.
VECTORS = (
    ("routine", "validate tick tick tick tick", ("timer", 0, 0)),
    ("routine", "validate tick tick tick tick tick reserve post commit receipt ack", ("delivered", 1, 1)),
    ("routine", "validate tab tick tab reserve post ack commit receipt", ("delivered", 1, 1)),
    ("routine", "validate cancel old_answer old_tab tick reserve post", ("cancelled", 0, 0)),
    ("routine", "validate tab reserve draft_changed post", ("posted", 1, 0)),
    ("routine", "validate tab reserve cancel post", ("cancelled", 0, 0)),
    ("routine", "validate tab reserve app_changed post", ("posted", 1, 0)),
    ("routine", "validate tab reserve voice_heard post", ("posted", 1, 0)),
    ("routine", "validate tab reserve voice_heard stop post", ("cancelled", 0, 0)),
    ("routine", "validate tab reserve display_changed post", ("cancelled", 0, 0)),
    ("routine", "validate tick tick tick tick tick reserve keyboard_takeover post", ("cancelled", 0, 0)),
    ("routine", "validate tick tick tick tick tick reserve swap_7_9 control_moved label_changed recipient_changed same_app_window_changed post commit receipt", ("delivered", 1, 1)),
    ("explicit", "validate yes reserve swap_7_9 post commit receipt", ("delivered", 1, 1)),
    ("routine", "validate tab reserve disconnect recover inconclusive retry_by_user", ("unknown", 0, 0)),
    ("routine", "validate tab reserve post crash commit recover receipt", ("delivered", 1, 1)),
    ("routine", "validate tab reserve post disconnect recover inconclusive automatic_retry retry_by_user commit receipt", ("delivered", 1, 1)),
    ("routine", "validate tab reserve post reject investigate absence_proved automatic_retry", ("retry_prompt", 1, 0)),
    ("routine", "validate tab reserve post reject investigate absence_proved retry_by_user validate tick tick tick tick tick reserve post retry_commit receipt", ("delivered", 2, 1)),
    ("routine", "validate tab reserve post crash recover inconclusive disclose_risk automatic_retry", ("warned", 1, 0)),
    ("routine", "validate tab reserve post crash recover inconclusive disclose_risk retry_by_user validate tab reserve commit receipt post", ("delivered", 1, 1)),
    ("routine", "validate tab reserve post crash recover inconclusive disclose_risk retry_by_user validate tab reserve post retry_commit receipt commit", ("delivered", 2, 2)),
    ("routine", "validate tab reserve post stop commit receipt", ("delivered", 1, 1)),
    ("explicit", "validate tab tick expire yes reserve post", ("cancelled", 0, 0)),
    ("explicit", "validate yes reserve post commit receipt", ("delivered", 1, 1)),
    ("routine", "validate reserve post commit receipt", ("timer", 0, 0)),
    ("routine", "validate yes reserve post", ("cancelled", 0, 0)),
    # Direct submission of an existing answer. Keyboard input is a separate event.
    ("routine", "validate tick typed_yes reserve post commit receipt", ("delivered", 1, 1)),
    ("explicit", "validate typed_yes reserve post commit receipt", ("delivered", 1, 1)),
    ("routine", "validate cancel typed_yes reserve post", ("cancelled", 0, 0)),
    ("routine", "validate tick tick tick tick cancel tick reserve post", ("cancelled", 0, 0)),
    ("routine", "validate tab reserve post reject investigate absence_proved retry_by_user reserve post", ("draft", 1, 0)),
    ("routine", "validate tab reserve post investigate inconclusive disclose_risk retry_by_user validate tick commit receipt tab reserve post", ("delivered", 1, 1)),
    ("explicit", "validate yes reserve post reject investigate absence_proved retry_by_user validate tab expire reserve post", ("cancelled", 1, 0)),
)


def derive_vectors():
    graph = explore()
    rows = []
    for policy, events, expected in VECTORS:
        state = trace(graph, policy, events)
        effects = bin(state.effects).count("1")
        actual = (state.phase, state.posts, effects)
        if actual != expected:
            raise AssertionError(f"{policy} {events}: {actual} != {expected}")
        # The initial review can succeed even if the later dispatch is revoked.
        decision = trace(graph, policy, events.split(" reserve", 1)[0])
        rows.append(dict(policy=policy, events=events, phase=state.phase, posts=state.posts,
                         effects=effects, allowed=decision.phase == "ready"))
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--export", type=Path, metavar="FILE", help="write derived JSON vectors")
    parser.add_argument("--check", nargs="?", const=True, metavar="FILE",
                        help="verify derivation and optionally compare an exported file")
    args = parser.parse_args()
    if args.export is None and args.check is None:
        unittest.main()
        return
    rows = derive_vectors()
    canonical = json.dumps(rows, sort_keys=True, indent=2) + "\n"
    if isinstance(args.check, str):
        actual = json.loads(Path(args.check).read_text(encoding="utf-8"))
        if json.dumps(actual, sort_keys=True, indent=2) + "\n" != canonical:
            parser.error("conformance vectors differ from the checked derivation")
    if args.export:
        args.export.write_text(canonical, encoding="utf-8")
    print(f"Verified {len(rows)} derived send vectors")


if __name__ == "__main__":
    main()
