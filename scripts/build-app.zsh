#!/bin/zsh
set -eu
cd "$0:A:h:h"
unset OPENAI_API_KEY
mode=${1:-debug}
[[ $mode == debug || $mode == release ]] || exit 2
unset TANDEM_DISTRIBUTION
if [[ $mode == release ]]; then export TANDEM_DISTRIBUTION=1; fi
# SwiftPM's own nested sandbox cannot start under the offline policy.
function build_offline {
    sandbox-exec -p '(version 1) (allow default) (deny network*)' \
        swift build --disable-sandbox -c "$mode" --product "$1"
}
build_offline TandemApp
if [[ $mode == debug ]]; then build_offline tandem-fixture; fi
bin=".build/$mode"
mkdir -p build
# iCloud adds FinderInfo to frameworks inside a synced Desktop, including
# after signing. Keep the signed tree local and publish one stable launch path.
root=$PWD/build
if [[ "$PWD" == "$HOME/Desktop/"* || "$PWD" == "$HOME/Documents/"* ]]; then
    project=$(printf '%s' "$PWD" | shasum -a 256 | cut -c1-16)
    root="$HOME/Library/Developer/Tandem/Builds/$project"
    mkdir -p "$root"
fi
product="$root/Tandem.app"
launch="$PWD/build/Tandem.app"
for prior in "$product" "$launch"; do
    if [[ -e $prior && ! -L $prior ]]; then
        if [[ $(plutil -extract CFBundleIdentifier raw "$prior/Contents/Info.plist") != dev.tandem.app ]]; then
            print -u2 "Refusing to replace unrelated product: $prior"
            exit 1
        fi
    fi
done

stage=$(mktemp -d "$root/app.XXXXXXXX")
app="$stage/Tandem.app"
published=0
linked=0
complete=0
function cleanup {
    if (( ! complete )); then
        print -u2 'Build failed. Rolling back Tandem publication.'
        if (( linked )); then unlink "$launch"; fi
        if (( published )); then mv "$product" "$stage/rejected"; fi
        if [[ -e $stage/previous || -L $stage/previous ]]; then mv "$stage/previous" "$product"; fi
        if [[ -e $stage/link || -L $stage/link ]]; then mv "$stage/link" "$launch"; fi
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
mkdir -p "$app/Contents/"{Frameworks,MacOS}
cp "$bin/TandemApp" "$app/Contents/MacOS/"
cp scripts/AppInfo.plist "$app/Contents/Info.plist"
plutil -insert TandemBuildMode -string "$mode" "$app/Contents/Info.plist"
ditto --noextattr --norsrc "$bin/LiveKitWebRTC.framework" "$app/Contents/Frameworks/LiveKitWebRTC.framework"
install_name_tool -add_rpath '@executable_path/../Frameworks' "$app/Contents/MacOS/TandemApp"
codesign -fs - --timestamp=none "$app/Contents/Frameworks/LiveKitWebRTC.framework"
codesign -fs - --timestamp=none "$app"
codesign --verify --deep --strict "$app"

# Move directory entries themselves, including dangling launch links.
if [[ -e $product || -L $product ]]; then mv "$product" "$stage/previous"; fi
mv "$app" "$product"
published=1
if [[ $product != $launch ]]; then
    if [[ -e $launch || -L $launch ]]; then mv "$launch" "$stage/link"; fi
    ln -s "$product" "$launch"
    linked=1
fi
if [[ $mode == release ]]; then
    scripts/check-release.zsh
else
    codesign --verify --deep --strict "$launch"
fi
complete=1
echo "Built build/Tandem.app ($mode)"
