#!/bin/zsh
# Build and test with no network and no API key, inside a time limit.
# A run that exceeds the limit is killed and counts as a failure.
#   scripts/test-offline.zsh [extra swift test arguments]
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
for command in build test; do
  extra=(); [[ $command == test ]] && extra=("$@")
  sandbox-exec -p "$deny" swift $command $flags $extra &
  job=$!
  ( sleep $limit; kill -0 $job 2>/dev/null && { print -u2 "TIMED OUT after ${limit}s: swift $command"; pkill -P $job; kill $job; } ) &
  watch=$!
  wait $job; code=$?
  kill $watch 2>/dev/null
  (( code == 0 )) || exit $code
done
