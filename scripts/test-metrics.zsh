#!/bin/zsh
# Replay service-delegated voice and interrupted turns without credentials.
set -euo pipefail
unset OPENAI_API_KEY
cd "${0:A:h:h}"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cat >"$dir/delegated" <<'LOG'
{"uptime":0,"event":{"type":"start"}}
{"uptime":1,"event":{"type":"POST"}}
{"uptime":2,"event":{"type":"request","source":"mic"}}
{"uptime":3,"event":{"type":"session.delegation.created"}}
{"uptime":4,"event":{"type":"response.completed","usage":{"input_tokens":1000,"output_tokens":0}}}
{"uptime":61,"event":{"type":"end"}}
LOG
function verify_cost {
    jq -n -f scripts/m2-metrics.jq "$dir/delegated" | jq -e "$1" >/dev/null
}
verify_cost '.missing == 0 and .total == 0.071 and .runs[0].usd == .total'
sed 's/"source":"mic"/"source":"text"/; /session.delegation.created/i\
{"uptime":2.5,"event":{"type":"response.create"}}
' "$dir/delegated" >"$dir/typed"
jq -n -f scripts/m2-metrics.jq "$dir/typed" |
    jq -e '.missing == 0 and .total == 0.071 and .records == 1' >/dev/null
sed -i '' 's/"mic"/"wav"/' "$dir/delegated"
verify_cost '.missing == 0 and .total == 0.071'
sed -i '' '/"end"/d' "$dir/delegated"
cat >>"$dir/delegated" <<'LOG'
{"uptime":5,"event":{"type":"session.delegation.created"}}
{"uptime":6,"event":{"type":"response.cancelled","usage":{"input_tokens":2000,"output_tokens":0}}}
{"uptime":7,"event":{"type":"response.create"}}
{"uptime":8,"event":{"type":"response.failed"}}
{"uptime":61,"event":{"type":"end"}}
LOG
verify_cost '.missing == 1 and .records == 2 and .total == 0.0745'
sed -i '' '/"usage"/d' "$dir/delegated"
verify_cost '.records == 0 and .missing == 3 and .total == null and .runs[0].usd == null'
print 'PASS: delegated and interrupted usage'
