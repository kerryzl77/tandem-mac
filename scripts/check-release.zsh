#!/bin/zsh
set -eu
cd "${0:A:h:h}"
app=${1:-build/Tandem.app}
plist="$app/Contents/Info.plist"
[[ $(plutil -extract CFBundleIdentifier raw "$plist") == dev.tandem.app &&
   $(plutil -extract TandemBuildMode raw "$plist") == release ]] || {
    print -u2 'Expected a release build of Tandem.'; exit 1
}
binary="$app/Contents/MacOS/TandemApp"
if LC_ALL=C grep -aqE 'TANDEM_TEST_ROOT|OPENAI_API_KEY|tandem-rehearsal-confinement|tandem-capture-probe' "$binary"; then
    print -u2 'This app includes development hooks.'; exit 1
fi
# Settings navigation must never also queue a desktop permission alert.
imports=$(nm -u "$binary")
if grep -Eq '_(CGRequest(ScreenCapture|PostEvent|ListenEvent)Access|AXIsProcessTrustedWithOptions)$' <<< "$imports"; then
    print -u2 'Unexpected desktop permission request in TandemApp.'
    exit 1
fi
codesign --verify --deep --strict "$app"
# Verify the published artifact after the file provider has had time to run.
sleep 3
codesign --verify --deep --strict "$app"
