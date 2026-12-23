# jq -n -f scripts/m2-metrics.jq logs/m2/*.jsonl
# A local start begins each session. Empty preflight files have no timing.
def events($kind): [.[] | select(.event.type == $kind)];
def at($kind): events($kind)[0].uptime;
def money: . * 10000 | round / 10000;
def seconds: . * 1000000 | round / 1000000;
def tokens:
  (.input_tokens - (.input_tokens_details.cached_tokens // 0) * 0.95
   + (.input_tokens_details.cache_write_tokens // 0) * 0.25 + .output_tokens * 5) / 1e6;
# A client create can itself elicit a delegation. A new speech fragment
# or terminal event ends the opportunity to match that create.
def independent_delegations:
  reduce .[].event.type as $t ({waiting:false,n:0};
    if $t=="response.create" then .waiting=true
    elif $t=="session.delegation.created" then
      (if .waiting then . else .n+=1 end) | .waiting=false
    elif $t=="session.input_transcript.delta" or $t=="response.completed"
      or $t=="response.cancelled" or $t=="response.failed" or $t=="response.incomplete"
      then .waiting=false
    else . end) | .n;
def metrics:
  (at("request") // at("start")) as $start |
  (at("stop") // ([.[] | select(.direction=="local" and .event.type=="answer")][0].uptime)
    // at("end") // .[-1].uptime) as $finish |
  (if at("POST") then (at("end") // $finish) - at("POST") else 0 end) as $duration |
  (events("response.completed") + events("response.failed") + events("response.incomplete")
   + events("response.cancelled")) as $terminal |
  ($terminal | map(.event.usage | select(.input_tokens != null and .output_tokens != null) | tokens)) as $usage |
  ([independent_delegations,
    (if events("request")[0].event.source=="wav" then 1 else 0 end)] | max) as $voice |
  ([($terminal | length), ((events("response.create") | length) + $voice)] | max) as $expected |
  {id: .[0].id, start: .[0].at, task: (events("verification")[0].event.task // events("request")[0].event.text),
   source: (events("request")[0].event.source // "text"), time: (($finish - $start) | seconds),
   acts: (events("response.output_item.done") | map(select(.event.item.name=="act")) | length),
   duration: $duration, terra: ($usage | add // 0), records: ($usage | length),
   missing: ($expected - ($usage | length)),
   stop_ms: (if at("untagged_move") then ((at("stop")-at("untagged_move"))*1000|seconds) else null end)};
[inputs | . + {id: (input_filename | split("/") | last | .[0:8])}]
| group_by(.id) | map(select(at("start")) | metrics) | sort_by(.start)
| if length == 0 then error("No session starts") else . end
| map(.usd = (if .records == 0 then null
              else .duration*0.07/60 + .terra*(1+.missing/.records) end))
| (map(.terra) | add) as $terra
| (map(.records) | add) as $records
| (map(.missing) | add) as $missing
| (map(.duration) | add) as $duration
| {seconds: ($duration|seconds), longest: (map(.duration)|max|seconds), records: $records, missing: $missing,
   video: ($duration*0.07/60|money), terra: ($terra|money),
   total: (if any(.usd == null) then null else (map(.usd)|add|money) end),
   runs: map(if .usd != null then .usd |= money else . end | del(.terra,.duration))}
