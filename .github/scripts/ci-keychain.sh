#!/bin/bash
# The macOS user's keychain search list, as a signing job on the Mac mini uses it.
#
# A signing job puts a throwaway keychain on that list so codesign can find the
# distribution identity, and takes it off at the end. The list is one setting per
# macOS user, and every runner on the mini is that user, so two signing jobs at once
# overwrite each other. On 2026-12-10 EchoFind run 48455722557 replaced the list under
# HaulCall run 48455626438, whose export then failed with errSecInternalComponent.
# EchoFind's own cleanup then failed on "restoring" HaulCall's keychain, which was gone
# by then; the lines after it never ran, so the App Store Connect API key stayed on
# disk and the login keychain fell off the list. `concurrency` groups do not reach
# across repositories.
#
# So this script never saves what it found and puts it back. It waits for another
# signing job, changes only its own entry and the login keychain's, and drops entries
# that are dead.
#
#   ci-keychain.sh wait               Block while another runner's job keychain is on the
#                                     list and that runner is running a job. After
#                                     CI_KEYCHAIN_WAIT_MAX seconds (default 900) it warns
#                                     and goes on: it must never deadlock a release.
#   ci-keychain.sh add <keychain>     List = <keychain>, what else is on it, System. The
#                                     login keychain is left out on purpose: it holds a
#                                     copy of the identity that a CI session cannot
#                                     unlock, and codesign would pick that copy.
#   ci-keychain.sh ensure <keychain>  Put <keychain> back if another job replaced the list.
#   ci-keychain.sh remove <keychain>  Take <keychain> off. The login keychain goes back on
#                                     unless another job's keychain is live on the list
#                                     (that job left login out on purpose and puts it
#                                     back itself). A default keychain that is <keychain>
#                                     or a missing file goes back to login.
#
# "What else is on it": entries whose file exists, other than login and System. One
# under a runner's _work/_temp counts only while that runner is running a job.
#
# The same file is in EchoFind, HaulCall, Synap and GhostCrab. Change all four together.
#
# `wait` and `remove` always exit 0: housekeeping must not turn a finished upload red.
# CI_KEYCHAIN_DRY_RUN=1 prints the `security` calls that would change something and
# makes none. CI_KEYCHAIN_POLL is the wait interval in seconds (default 15).
set -u

LOGIN="$HOME/Library/Keychains/login.keychain-db"
SYSTEM="/Library/Keychains/System.keychain"
cmd="${1:-}"
kc="${2:-}"

usage() {
  echo "usage: ci-keychain.sh wait | add <keychain> | ensure <keychain> | remove <keychain>" >&2
  exit 2
}

run() {
  if [ -n "${CI_KEYCHAIN_DRY_RUN:-}" ]; then echo "dry run: $*"; return 0; fi
  "$@"
}

unquote() { sed -e 's/^ *"//' -e 's/"$//'; }
current_list() { security list-keychains -d user 2>/dev/null | unquote; }

is_job_keychain() { case "$1" in */_work/_temp/*) return 0 ;; *) return 1 ;; esac; }

# True when the path is the job keychain of a runner that is running a job right now.
# A runner keeps its job files under <runner dir>/_work/_temp and has one Runner.Worker
# process, started from <runner dir>/bin*, for as long as a job runs. A keychain file
# left behind by a job that died is therefore not live.
live_job_keychain() {
  is_job_keychain "$1" || return 1
  [ -e "$1" ] || return 1
  pgrep -f "${1%%/_work/_temp/*}/bin[^ ]*/Runner.Worker" >/dev/null 2>&1
}

# Other jobs' live keychains on the list, one per line.
others() {
  current_list | while IFS= read -r k; do
    if [ -n "$k" ] && [ "$k" != "$kc" ] && live_job_keychain "$k"; then echo "$k"; fi
  done
}

# What else is on the list and stays there, one per line (see the header).
kept() {
  current_list | while IFS= read -r k; do
    [ -n "$k" ] || continue
    if [ "$k" = "$kc" ] || [ "$k" = "$LOGIN" ] || [ "$k" = "$SYSTEM" ]; then continue; fi
    [ -e "$k" ] || continue
    if is_job_keychain "$k" && ! live_job_keychain "$k"; then continue; fi
    echo "$k"
  done
}

# set_list [<first>]: <first> if given, what else is on the list, System.
set_list() {
  args=()
  [ -z "${1:-}" ] || args+=("$1")
  while IFS= read -r k; do
    [ -z "$k" ] || args+=("$k")
  done <<EOF
$(kept)
EOF
  args+=("$SYSTEM")
  run security list-keychains -d user -s "${args[@]}"
}

wait_for_others() {
  max="${CI_KEYCHAIN_WAIT_MAX:-900}"
  poll="${CI_KEYCHAIN_POLL:-15}"
  waited=0
  while :; do
    busy="$(others | tr '\n' ' ')"
    if [ -z "$busy" ]; then
      [ "$waited" -eq 0 ] || echo "The other signing job finished after ${waited}s."
      return 0
    fi
    if [ "$waited" -ge "$max" ]; then
      echo "::warning::Another signing job still has its keychain on the search list after ${waited}s (${busy% }). Going on; the two jobs can break each other's code signing."
      return 0
    fi
    [ $((waited % 60)) -ne 0 ] || echo "Another signing job is using the keychain search list (${busy% }); waiting, ${waited}s so far."
    sleep "$poll"
    waited=$((waited + poll))
  done
}

add_keychain() { set_list "$kc"; }

ensure_keychain() {
  if current_list | grep -Fxq "$kc"; then return 0; fi
  echo "::warning::$kc was no longer on the keychain search list: another job on this Mac replaced the list. Putting it back."
  add_keychain
}

remove_keychain() {
  if [ -n "$(others)" ]; then
    echo "Another signing job is live; it keeps its keychain on the list and the login keychain stays off."
    set_list || echo "::warning::Could not rewrite the keychain search list."
  else
    set_list "$LOGIN" || echo "::warning::Could not put the login keychain back on the search list."
  fi
  # A caller that made <keychain> the default deletes it next, so the default must not
  # stay on it. Another job's default is a file that exists and is left alone.
  def="$(security default-keychain -d user 2>/dev/null | unquote)"
  if [ -z "$def" ] || [ "$def" = "$kc" ] || [ ! -e "$def" ]; then
    run security default-keychain -d user -s "$LOGIN" ||
      echo "::warning::Could not point the default keychain back at the login keychain."
  fi
  echo "Keychain search list now: $(current_list | tr '\n' ' ')"
  return 0
}

case "$cmd" in
  wait) wait_for_others ;;
  add) [ -n "$kc" ] || usage; add_keychain ;;
  ensure) [ -n "$kc" ] || usage; ensure_keychain ;;
  remove) [ -n "$kc" ] || usage; remove_keychain ;;
  *) usage ;;
esac
