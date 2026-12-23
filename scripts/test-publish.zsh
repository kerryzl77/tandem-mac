#!/bin/zsh
# Exercise the actual publisher in a disposable, unsynced checkout. Reuse
# the debug compilation so no product in the source checkout is rebuilt.
set -eu
unset OPENAI_API_KEY
cd "${0:A:h:h}"
bin=${1:-$PWD/.build/debug}
[[ -x $bin/TandemApp ]] || { print -u2 "Run swift build first"; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp"/{scripts,build,.build,bin}
cp scripts/{build-app.zsh,check-release.zsh,AppInfo.plist} "$tmp/scripts"
ln -s "${bin:A}" "$tmp/.build/debug"
print -l '#!/bin/zsh' 'exit 0' > "$tmp/bin/swift"
chmod +x "$tmp/bin/swift"
cd "$tmp"
export PATH="$tmp/bin:$PATH"
failures=0
fail() { print -u2 "FAIL: $1"; (( ++failures )); }
scripts/build-app.zsh debug
if scripts/check-release.zsh; then fail "accepted debug as release"; fi
mv build/Tandem.app original.app
ln -s "$tmp/original.app" build/Tandem.app
if ! scripts/build-app.zsh debug || [[ -L build/Tandem.app || ! -d original.app ]]; then
    fail "ordinary checkout did not replace only the launch link"
fi
stages=(build/app.*(N))
(( $#stages == 0 )) || fail "abandoned a stage after link replacement"
if [[ -L build/Tandem.app ]]; then unlink build/Tandem.app; mv original.app build/Tandem.app; fi
print previous >build/Tandem.app/marker
# Force a post-publication failure, after the prior product moved aside.
print -l '#!/bin/zsh' 'exit 42' > scripts/check-release.zsh
ln -s "${bin:A}" "$tmp/.build/release"
if scripts/build-app.zsh release; then fail "ignored failure"; fi
[[ -f build/Tandem.app/marker ]] || fail "previous product stranded"
stages=(build/app.*(N))
(( $#stages == 0 )) || fail "abandoned stage after rollback"
(( failures == 0 )) || exit 1
print 'PASS: debug rejection, symlink replacement, failed publish rollback'
