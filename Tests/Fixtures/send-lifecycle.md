# Send and watch regression cases

Run these checks from this directory using Python 3.9 or later.

```sh
python3 -B -m unittest -v test_send_lifecycle
python3 -B test_send_lifecycle.py --check send-vectors.json
python3 -B watch_model.py --check watch-vectors.json
```

The send model follows a request through its review, cancellation, dispatch, receipt and a separately authorized retry. It checks that one attempt can cause at most one activation. After an uncertain dispatch, a successful tool return alone cannot prove delivery. Check the destination before asking for a retry.

The watch model enumerates the order of a typed request, a scheduled check and returning screen captures. The Swift tests use the same cases to verify that the correction belongs to the user turn and that an owed check survives interruption.

Run `scripts/test-offline.zsh` from the repository root for the Swift replays. The fixtures exercise simulated events. Live acceptance also requires checking the destination and the next turn on the signed app.
