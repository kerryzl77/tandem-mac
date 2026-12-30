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
    # Independent receiver facts. These survive loss even when the sender is offline.
    posts: int = 0
    pending: int = 0  # Bit 1 first attempt, bit 2 retry. Same for effects.
    effects: int = 0


START = tuple(State(policy) for policy in ("routine", "explicit", "waiver"))
BEFORE = {"draft", "timer", "manual", "ready", "reserved", "retry_prompt", "warned"}
INVESTIGATE = {"posted", "offline", "inspect", "unknown"}
OUTCOME = {"cancelled", "unknown", "warned", "retry_prompt", "failed", "delivered"}
STALE = {"old_answer", "old_tab", "old_timer", "old_ack", "wrong_receipt", "old_action"}
INTERRUPT = {"cancel", "stop", "target_changed", "draft_changed"}
FAULTS = {"disconnect", "crash"}
EVENTS = sorted(STALE | INTERRUPT | FAULTS | {
    "validate", "tick", "tab", "yes", "expire", "review_unavailable", "reserve",
    "post", "ack", "investigate", "recover", "commit", "reject", "receipt",
    "retry_commit", "retry_reject", "disclose_risk", "absence_proved", "inconclusive",
    "retry_by_user", "automatic_retry", "status",
})


def step(s, event, fault=None):
    """One serialized observation. Unmatched, late and duplicate events stutter."""
    p = s.phase

    def move(phase, seconds=0, **changes):
        return s._replace(phase=phase, seconds=seconds, **changes)

    if event in STALE:
        if fault == "stale" and event == "old_timer" and p == "timer":
            return move("ready")
        return s
    if event in INTERRUPT:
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
        if p in BEFORE and p not in {"retry_prompt", "warned"}:
            if event == "crash" or s.retried:
                return move("cancelled", stopped=True)
            return move("draft")
    if p == "draft" and event == "validate":
        if fault == "silent_loss":
            return move("cancelled", stopped=True)
        if s.policy == "explicit":
            return move("manual")
        if s.policy == "waiver":
            return move("ready")
        return move("timer", seconds=5)
    if p in {"manual", "timer"} and event == "review_unavailable":
        return move("cancelled", stopped=True)
    if p == "manual":
        if event == "yes" or (fault == "manual_tab" and event == "tab"):
            return move("ready")
        if event == "expire":
            return move("cancelled", stopped=True)
    if p == "timer":
        if event == "tab":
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
    if p != "offline" and event == "receipt" and s.effects:
        # Matching evidence of either effect settles the request and prevents
        # dispatch of any retry that has not yet reached the receiver.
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
        return move("ready", retried=True)
    return s


def violation(s, event, t):
    """Reference properties checked on every edge, including ignored events."""
    if t.posts != s.posts and ((s.phase, event) != ("reserved", "post") or
                              t.posts != s.posts + 1 or t.posts > 1 + int(s.retried)):
        return "duplicate or unprotected dispatch"
    if t.effects & t.pending or bin(t.effects | t.pending).count("1") > t.posts:
        return "unposted effect"
    if t.retried != s.retried and not (t.retried and event == "retry_by_user" and
                                    s.phase in {"warned", "retry_prompt"}):
        return "automatic retry" if event != "retry_by_user" else "retry without investigation or warning"
    if t.phase == "unknown" and s.phase != "unknown" and (
            s.phase != "inspect" or event != "inconclusive"):
        return "skipped investigation"
    if event in STALE and t != s:
        return "stale response"
    if t.phase == "timer" and t != s:
        if not ((s.phase == "draft" and event == "validate" and t.seconds == 5) or
                (s.phase == "timer" and event == "tick" and t.seconds == s.seconds - 1)):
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
    if event in FAULTS and s.phase in {"reserved", "posted", "inspect"} and t.phase != "offline":
        return "lost reservation"
    if t.phase == "warned" and s.phase != "warned" and (
            s.phase != "unknown" or event != "disclose_risk" or s.retried or s.stopped):
        return "retry without investigation"
    if t.phase == "ready" and s.phase != "ready":
        if s.phase in {"retry_prompt", "warned"}:
            if event != "retry_by_user" or not t.retried:
                return "automatic retry"
        elif s.phase in INVESTIGATE:
            return "retry without investigation or warning"
        elif s.policy == "routine":
            if s.phase != "timer" or not (event == "tab" or (event == "tick" and s.seconds == 1)):
                return "early decision"
        elif s.policy == "explicit" and (s.phase, event) != ("manual", "yes"):
            return "explicit approval bypass"
        elif s.policy == "waiver" and (s.phase, event) != ("draft", "validate"):
            return "invalid waiver"
    if t.phase == "reserved" and s.phase != "reserved" and (s.phase, event) != ("ready", "reserve"):
        return "missing approval"
    if t.phase == "retry_prompt" and s.phase != "retry_prompt" and (
            event != "absence_proved" or s.pending or s.effects or s.retried or s.stopped):
        return "retry without proof"
    if t.phase == "delivered" and s.phase != "delivered" and (event != "receipt" or not s.effects):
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
    stable = {"validate", "tick", "expire", "reserve", "post", "ack", "investigate",
              "recover", "commit", "reject", "receipt", "absence_proved", "inconclusive"}
    stable.update({"retry_commit", "retry_reject", "disclose_risk"})
    settling(graph, paths, stable, OUTCOME, "no fair progress")
    # With a reliable receiver and no intervention every ordinary send must arrive.
    reliable = stable - {"reject", "retry_reject", "inconclusive"}
    clean = {s for s in START if s.policy != "explicit"}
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
    def test_contract(self):
        graph = explore()
        self.assertEqual({s.phase for s in graph}, BEFORE | INVESTIGATE | OUTCOME)
        self.assertTrue(any(s.phase == "offline" and s.pending for s in graph))
        self.assertTrue(any(s.phase == "unknown" and s.effects for s in graph))
        self.assertTrue(any(s.phase == "delivered" and s.posts == 2 for s in graph))
        print(f"Send contract: {len(graph)} states, {len(graph) * len(EVENTS)} edges")

    def test_boundaries(self):
        self.assertEqual(len(derive_vectors()), len(VECTORS))

    def test_bad_models_are_detected(self):
        for fault, reason in (
            ("stale", "stale response"), ("lose_cancel", "withdrawn before dispatch"),
            ("manual_tab", "explicit approval bypass"), ("rush", "early decision"),
            ("forget", "lost reservation"), ("trust_ack", "missing receiver evidence"),
            ("skip_investigation", "skipped investigation"),
            ("retry_blind", "retry without investigation or warning"), ("retry_auto", "automatic retry"),
            ("double", "duplicate or unprotected dispatch"), ("freeze", "no fair progress"),
            ("silent_loss", "silent loss"),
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
    ("routine", "validate tab reserve draft_changed post", ("cancelled", 0, 0)),
    ("routine", "validate tab reserve disconnect recover inconclusive retry_by_user", ("unknown", 0, 0)),
    ("routine", "validate tab reserve post crash commit recover receipt", ("delivered", 1, 1)),
    ("routine", "validate tab reserve post disconnect recover inconclusive automatic_retry retry_by_user commit receipt", ("delivered", 1, 1)),
    ("routine", "validate tab reserve post reject investigate absence_proved automatic_retry", ("retry_prompt", 1, 0)),
    ("routine", "validate tab reserve post reject investigate absence_proved retry_by_user reserve post retry_commit receipt", ("delivered", 2, 1)),
    ("routine", "validate tab reserve post crash recover inconclusive disclose_risk automatic_retry", ("warned", 1, 0)),
    ("routine", "validate tab reserve post crash recover inconclusive disclose_risk retry_by_user reserve commit receipt post", ("delivered", 1, 1)),
    ("routine", "validate tab reserve post crash recover inconclusive disclose_risk retry_by_user reserve post retry_commit receipt commit", ("delivered", 2, 2)),
    ("routine", "validate tab reserve post stop commit receipt", ("delivered", 1, 1)),
    ("explicit", "validate tab tick expire yes reserve post", ("cancelled", 0, 0)),
    ("explicit", "validate yes reserve post commit receipt", ("delivered", 1, 1)),
    ("waiver", "validate reserve post commit receipt", ("delivered", 1, 1)),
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
