#!/bin/bash
# Tests ci-keychain.sh against a fake `security` and `pgrep`, so it runs anywhere
# (the real ones exist only on macOS and would change the user's keychain list).
#   bash .github/scripts/ci-keychain.test.sh
set -u

here="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
export HOME="$T/home"
export FAKE="$T/state"
mkdir -p "$HOME/Library/Keychains" "$FAKE" "$T/bin"
LOGIN="$HOME/Library/Keychains/login.keychain-db"
SYSTEM="/Library/Keychains/System.keychain"
: > "$LOGIN"

# The fake keeps the list in $FAKE/list (one path per line) and the default in
# $FAKE/default. Like the real tool it prints paths indented and quoted, and refuses
# a default keychain whose file does not exist. FAKE_FAIL=1 makes every change fail.
cat > "$T/bin/security" <<'EOF'
#!/bin/bash
what="$1"; shift
[ "$1" = "-d" ] && shift 2
if [ "${1:-}" = "-s" ]; then
  shift
  [ -z "${FAKE_FAIL:-}" ] || { echo "security: write permissions error" >&2; exit 1; }
  case "$what" in
    list-keychains) printf '%s\n' "$@" > "$FAKE/list" ;;
    default-keychain) [ -e "$1" ] || { echo "Will not set default: file $1 does not exist" >&2; exit 1; }
                      echo "$1" > "$FAKE/default" ;;
  esac
  exit 0
fi
case "$what" in
  list-keychains) sed -e 's/^/    "/' -e 's/$/"/' "$FAKE/list" ;;
  default-keychain) sed -e 's/^/    "/' -e 's/$/"/' "$FAKE/default" ;;
esac
EOF
# pgrep -f <pattern>: true when a line of $FAKE/workers matches.
cat > "$T/bin/pgrep" <<'EOF'
#!/bin/bash
grep -Eq -- "$2" "$FAKE/workers"
EOF
chmod +x "$T/bin/security" "$T/bin/pgrep"
export PATH="$T/bin:$PATH"

# A runner directory with a job keychain. job <name> [running] prints the keychain path.
job() {
  mkdir -p "$T/actions-runner-$1/_work/_temp"
  : > "$T/actions-runner-$1/_work/_temp/$1-ci.keychain-db"
  [ "${2:-}" != "running" ] || echo "$T/actions-runner-$1/bin.2.338.2/Runner.Worker spawnclient 1 2" >> "$FAKE/workers"
  echo "$T/actions-runner-$1/_work/_temp/$1-ci.keychain-db"
}
reset() {
  rm -rf "$T"/actions-runner-*
  : > "$FAKE/workers"
  printf '%s\n' "$LOGIN" "$SYSTEM" > "$FAKE/list"
  echo "$LOGIN" > "$FAKE/default"
}
list() { tr '\n' ' ' < "$FAKE/list" | sed 's/ $//'; }
ck() { bash "$here/ci-keychain.sh" "$@"; }

fails=0
check() {  # check <what> <actual> <expected>
  if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1"; echo "      got:  $2"; echo "      want: $3"; fails=$((fails + 1)); fi
}

reset; mine="$(job echofind running)"
ck add "$mine"
check "add: job keychain and System, login left out" "$(list)" "$mine $SYSTEM"
ck remove "$mine" > /dev/null
check "remove: back to login and System" "$(list)" "$LOGIN $SYSTEM"
check "remove: a good default is left alone" "$(cat "$FAKE/default")" "$LOGIN"

reset; mine="$(job echofind running)"
echo "$T/gone.keychain-db" > "$FAKE/default"
ck add "$mine"; ck remove "$mine" > /dev/null; rc=$?
check "remove: a default that points at a missing file goes back to login" "$(cat "$FAKE/default")" "$LOGIN"
check "remove: exit 0" "$rc" "0"

reset; mine="$(job echofind running)"; other="$(job haulcall running)"
printf '%s\n' "$other" "$SYSTEM" > "$FAKE/list"; echo "$other" > "$FAKE/default"
ck add "$mine"
check "add: another job's live keychain stays on the list" "$(list)" "$mine $other $SYSTEM"
ck remove "$mine" > /dev/null
check "remove: the other job keeps its list" "$(list)" "$other $SYSTEM"
check "remove: the other job keeps its default" "$(cat "$FAKE/default")" "$other"

# A caller that makes its keychain the default (Synap, GhostCrab) deletes it after
# `remove`, so the default must leave it even while another job is live.
reset; mine="$(job synap running)"; other="$(job haulcall running)"
printf '%s\n' "$other" "$SYSTEM" > "$FAKE/list"
ck add "$mine"; echo "$mine" > "$FAKE/default"
ck remove "$mine" > /dev/null
check "remove: own default goes back to login even with another job live" "$(cat "$FAKE/default")" "$LOGIN"
check "remove: and that job still keeps its list" "$(list)" "$other $SYSTEM"

# A keychain that is nobody's job keychain (ClusterOrbit creates one by name in
# ~/Library/Keychains) is not ours to drop.
reset; mine="$(job echofind running)"
: > "$HOME/Library/Keychains/build.keychain-db"
printf '%s\n' "$HOME/Library/Keychains/build.keychain-db" "$LOGIN" "$T/missing.keychain-db" "$SYSTEM" > "$FAKE/list"
ck add "$mine"
check "add: a keychain outside any runner stays, a missing file goes" "$(list)" "$mine $HOME/Library/Keychains/build.keychain-db $SYSTEM"
ck remove "$mine" > /dev/null
check "remove: login first, the outside keychain still there" "$(list)" "$LOGIN $HOME/Library/Keychains/build.keychain-db $SYSTEM"

reset; mine="$(job echofind running)"; dead="$(job haulcall)"
printf '%s\n' "$dead" "$T/never-existed/_work/_temp/x.keychain-db" "$SYSTEM" > "$FAKE/list"
out="$(CI_KEYCHAIN_WAIT_MAX=60 CI_KEYCHAIN_POLL=1 ck wait)"
check "wait: a keychain whose runner has no job does not block" "$out" ""
ck add "$mine"
check "add: dead entries are dropped" "$(list)" "$mine $SYSTEM"
ck remove "$mine" > /dev/null
check "remove: dead entries do not come back" "$(list)" "$LOGIN $SYSTEM"

reset; other="$(job haulcall running)"
printf '%s\n' "$other" "$SYSTEM" > "$FAKE/list"
( sleep 2; : > "$FAKE/workers" ) &
out="$(CI_KEYCHAIN_WAIT_MAX=60 CI_KEYCHAIN_POLL=1 ck wait)"; rc=$?
wait
case "$out" in *"waiting, 0s so far."*"The other signing job finished after "*) ok=yes ;; *) ok="no: $out" ;; esac
check "wait: blocks until the other job ends" "$ok" "yes"
check "wait: exit 0" "$rc" "0"

reset; other="$(job haulcall running)"
printf '%s\n' "$other" "$SYSTEM" > "$FAKE/list"
out="$(CI_KEYCHAIN_WAIT_MAX=2 CI_KEYCHAIN_POLL=1 ck wait)"; rc=$?
case "$out" in *"::warning::Another signing job still has its keychain"*) ok=yes ;; *) ok="no: $out" ;; esac
check "wait: warns and goes on at the cap" "$ok" "yes"
check "wait: exit 0 at the cap" "$rc" "0"

reset; mine="$(job echofind running)"
ck add "$mine"
out="$(ck ensure "$mine")"
check "ensure: silent while the keychain is on the list" "$out" ""
printf '%s\n' "$LOGIN" "$SYSTEM" > "$FAKE/list"
out="$(ck ensure "$mine")"
case "$out" in "::warning::"*) ok=yes ;; *) ok="no: $out" ;; esac
check "ensure: warns when another job replaced the list" "$ok" "yes"
check "ensure: puts the keychain back" "$(list)" "$mine $SYSTEM"

reset; mine="$(job echofind running)"
CI_KEYCHAIN_DRY_RUN=1 ck add "$mine" > /dev/null
check "dry run: add changes nothing" "$(list)" "$LOGIN $SYSTEM"

reset; mine="$(job echofind running)"
ck add "$mine"
FAKE_FAIL=1 ck remove "$mine" > /dev/null 2>&1; rc=$?
check "remove: exit 0 even when security fails" "$rc" "0"
FAKE_FAIL=1 ck add "$mine" > /dev/null 2>&1; rc=$?
check "add: fails when the list cannot be set" "$rc" "1"

ck bogus > /dev/null 2>&1; rc=$?
check "unknown command: exit 2" "$rc" "2"

if [ "$fails" -ne 0 ]; then echo "$fails failed"; exit 1; fi
echo "all passed"
