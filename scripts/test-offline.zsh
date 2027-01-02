#!/bin/zsh
# Build and test with no network and no API key, inside a time limit.
# A run that exceeds the limit is killed and counts as a failure.
#   scripts/test-offline.zsh [extra swift test arguments]
#   scripts/test-offline.zsh --groups OUT   the whole suite as several processes, because one process runs every case
#     on one main actor. Logs, event streams and the combined OUT/suite.jsonl go to OUT. Fails unless every group passes.
#   LANES=groups at a time (default: processors minus one, 2 to 4)
#   LIMIT=seconds (default 900)   SCRATCH=build folder (default .build)
set -o pipefail
cd "${0:A:h}/.."
unset OPENAI_API_KEY
limit=${LIMIT:-900}
flags=(--disable-sandbox)
[[ -n "$SCRATCH" ]] && flags+=(--scratch-path "$SCRATCH")
# A Mac with only the Command Line Tools has no Xcode toolchain, so SwiftPM cannot
# find the Swift Testing macro plugin or framework on its own. Point it at them.
if ! xcode-select -p 2>/dev/null | grep -q "\.app/"; then
  tools=/Library/Developer/CommandLineTools
  frameworks=$tools/Library/Developer/Frameworks
  export DYLD_FRAMEWORK_PATH=$frameworks
  flags+=(--build-system native -Xswiftc -F -Xswiftc $frameworks
          -Xswiftc -load-plugin-library -Xswiftc $tools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib
          -Xlinker -F -Xlinker $frameworks -Xlinker -rpath -Xlinker $frameworks)
fi
deny='(version 1) (allow default) (deny network*)'
# within LIMIT NAME COMMAND: a command that runs longer is stopped, and that is a failure.
within() {
  local seconds=$1 name=$2; shift 2
  sandbox-exec -p "$deny" "$@" &
  local job=$! code
  ( sleep $seconds; kill -0 $job 2>/dev/null && { print -u2 "TIMED OUT after ${seconds}s: $name"; pkill -P $job; kill $job; } ) &
  local watch=$!
  wait $job; code=$?
  pkill -P $watch 2>/dev/null; kill $watch 2>/dev/null
  return $code
}
if [[ $1 != --groups ]]; then
  within $limit 'swift build' swift build $flags || exit $?
  within $limit 'swift test' swift test $flags "$@"
  exit $?
fi

# A test id is Module.function(labels:)/File.swift:line:column. The largest groups start first.
out=${2:?folder for the results}; mkdir -p "$out"; out=${out:A}
typeset -A take
take[watches]='/(WatchTests|TakeoverTests)[.]swift'
take[sends]='/(OrdinarySend|CardProgress|BrowserSend|Repaint|LedgerResend|EventAuthority)Tests[.]swift'
take[recovery]='/(RecoveryHostile|UnansweredWords|RandomSession)Tests[.]swift'
take[journeys]='/OwnerJourneyTests[.]swift'
take[loop]='/LoopTests[.]swift'
take[requests]='/(RequestNumber|Renewal|RenewalTimer)Tests[.]swift'
take[timing]='/(OneSession|ActionTiming|CaptureTiming)Tests[.]swift'
# Every test that no line above names, in two halves, so a new file is never left out.
others=${(j:|:)take}
first='TandemLiveTests[.][a-e]'
group() {
  local name=$1 code; local -a which=(--filter "${take[$name]:-.}")
  [[ $name == first ]] && which=(--filter "$first" --skip "$others")
  [[ $name == others ]] && which+=(--skip "$others" --skip "$first")
  mkdir -p "$out/tmp-$name"
  TMPDIR="$out/tmp-$name/" within $limit "swift test, group $name" swift test --skip-build --ignore-lock $flags $which \
    --event-stream-output-path "$out/$name.jsonl" > "$out/$name.log" 2>&1
  code=$?
  print $code > "$out/$name.exit"
}
rm -f -- "$out"/*.exit(N) "$out"/*.jsonl(N)
within $limit 'swift build' swift build --build-tests $flags || exit $?
lanes=${LANES:-$(( $(sysctl -n hw.ncpu) - 1 ))}; (( lanes = lanes < 2 ? 2 : lanes > 4 ? 4 : lanes ))
begun=$SECONDS started=0
for name in first others sends recovery journeys watches loop requests; do
  while ended=("$out"/*.exit(N)); (( started - $#ended >= lanes )); do sleep 0.5; done
  group $name &
  (( ++started ))
done
wait
group timing    # These compare real time, so nothing runs beside them.
failed=0 total=0
for name in first others sends recovery journeys watches loop requests timing; do
  cat "$out/$name.log"
  count=$(grep -Eo 'Test run with [0-9]+ tests?' "$out/$name.log" | tail -1 | grep -Eo '[0-9]+')
  (( total += ${count:-0} ))
  if [[ $(<"$out/$name.exit") != 0 ]] || (( ${count:-0} == 0 )); then (( ++failed )); print "✘ Group $name failed"; fi
  cat "$out/$name.jsonl" >> "$out/suite.jsonl"
done
if (( failed )); then print "✘ Test run with $total tests in all groups failed after $(( SECONDS - begun )) seconds."; exit 1; fi
print "✔ Test run with $total tests in all groups passed after $(( SECONDS - begun )) seconds."
