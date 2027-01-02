"""Enumerate the typed and watch capture cuts in SPEC 6.2. Replay every leaf in Swift."""
import argparse
import json
from collections import deque
from pathlib import Path
from typing import NamedTuple


class State(NamedTuple):
    user: str = "absent"  # absent -> capturing -> responding -> done
    watch: str = "waiting"  # waiting -> capturing or pending -> checked
    callback: bool = False  # a preempted capture may still return
    checks: int = 0


def edges(s, timer, fault):
    change = s._replace
    busy = s.user in ("capturing", "responding")
    if s.user == "absent":
        # User arrival restores a check already taken from the board.
        owed = s.watch
        if owed == "capturing":
            owed = "lost" if timer and fault == "lose timer" else "pending"
        yield "type", change(user="capturing", watch=owed)
    if s.user == "capturing":
        yield "capture", change(user="responding")
    if s.user == "responding":
        yield "answer", change(user="done")
    if s.watch == "waiting":
        defer = busy and not (s.user == "capturing" and fault == "ignore queued text")
        yield "due", change(watch="pending" if defer else "capturing", callback=not defer)
    if s.callback:
        if s.watch == "capturing" or fault == "commit stale":
            yield "deliver", change(watch="checked", callback=False, checks=s.checks + 1)
        else:
            yield "stale", change(callback=False)
    if s.user == "done" and not s.callback and s.watch in ("pending", "checked", "lost"):
        # Two eligible polls without another change or timer.
        checks = s.checks + int(s.watch == "pending")
        yield "poll" if s.watch == "pending" else "quiet", change(watch="polled", checks=checks)
    if s.watch == "polled":
        yield "quiet", change(watch="finished", checks=s.checks + int(fault == "repeat"))


def schedules(trigger, fault=None):
    # Keep distinct paths that converge on the same state. The receiver observes order.
    queue = deque([(State(), ())])
    while queue:
        s, path = queue.popleft()
        if s.watch == "finished":
            yield path + ("next",)
            continue
        choices = list(edges(s, trigger == "timer", fault))
        if not choices:
            raise ValueError(f"stalled at {path}")
        for event, after in choices:
            trace = path + (event,)
            if after.user in ("capturing", "responding") and after.watch == "capturing":
                raise ValueError(f"watch took a reserved turn: {trace}")
            if event == "deliver" and s.watch != "capturing":
                raise ValueError(f"stale callback dispatched: {trace}")
            if after.watch in ("polled", "finished") and after.checks != 1:
                raise ValueError(f"expected one eligible check: {trace}")
            queue.append((after, trace))


def vectors():
    return [" ".join((trigger, edit) + path)
            for trigger in ("change", "timer") for path in schedules(trigger)
            for edit in ("revise", "cancel")]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", type=Path)
    args = parser.parse_args()
    rows = vectors()
    if args.check:
        if json.loads(args.check.read_text()) != rows:
            raise SystemExit("Watch schedules differ. Inspect the order and Swift receiver before updating.")
        print(f"Matched {len(rows)} watch schedules for Swift replay")
    else:
        print(json.dumps(rows, indent=2))
