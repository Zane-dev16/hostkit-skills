#!/usr/bin/env bash
# Verify the safety properties this repo claims. No network and no credential by default; the
# live checks run only when a credential is available, and the key reaches the child as an
# explicit mode-600 file rather than as inherited environment, so the suite passes wherever the
# credential lives and the key never rides in argv.
#
# usage: scripts/verify.sh [--live]      (--live insists on the live checks, credential or not)
set -uo pipefail
cd "$(dirname "$0")/.."

HK=skills/hostkit/scripts/hk.sh
RO=plugins/hostkit-readonly/skills/hostkit-readonly/scripts/hk.sh
PROJECTOR=skills/hostkit/scripts/hk_project.py
pass=0
fail=0
skips=0

ok() { printf 'ok   %s\n' "$*"; pass=$((pass + 1)); }
no() { printf 'FAIL %s\n' "$*" >&2; fail=$((fail + 1)); }
skip() { printf 'skip %s\n' "$*"; skips=$((skips + 1)); }

scratch=$(mktemp -d "${TMPDIR:-/tmp}/hostkit-verify.XXXXXX") || exit 1
trap 'rm -rf -- "$scratch"' EXIT
# Every child runs with a HOME of its own, so no check can pass by reading a stored credential.
probe_home=$scratch/home
mkdir -p "$probe_home"
# PATH carries tools, never a credential; keep the caller's so curl/date/python3 resolve.
child_path=${PATH:-/usr/bin:/bin:/usr/sbin:/sbin}

expect_exit() { # <want> <label> <command...>
  local want=$1 label=$2
  shift 2
  "$@" >/dev/null 2>&1
  local got=$?
  if [[ $got == "$want" ]]; then ok "$label (exit $got)"; else no "$label: expected exit $want, got $got"; fi
}

expect_diag() { # <want> <text in stderr> <label> <command...>
  local want=$1 needle=$2 label=$3
  shift 3
  local err got
  err=$("$@" 2>&1 >/dev/null)
  got=$?
  if [[ $got == "$want" && $err == *"$needle"* ]]; then
    ok "$label (exit $got)"
  else
    no "$label: expected exit $want with '$needle' on stderr, got exit $got"
  fi
}

# 1. Documentation carries no credential-bearing command and no key parameter.
if grep -qF 'APIKEY=' skills/hostkit/SKILL.md; then no "SKILL.md names an APIKEY parameter"; else ok "SKILL.md names no APIKEY parameter"; fi
if grep -rniE '\b(curl|wget)\b' --include='*.md' skills plugins README.md >/dev/null; then
  no "documentation names a command-line HTTP client"
else
  ok "documentation names no command-line HTTP client"
fi

# 2. Generated modes are current, the installer's scanner calls them safe, and the CLI reports the
#    version VERSION declares, so an install can be pinned by running it.
if ./scripts/build.sh --check >/dev/null 2>&1; then ok "build --check is clean"; else no "build --check reports drift or a gate failure"; fi
want_version=$(cat VERSION)
got_version=$(env -i PATH="$child_path" /bin/bash "$HK" --version 2>/dev/null)
if [[ $got_version == "$want_version" ]]; then
  ok "hk.sh --version prints the declared version ($got_version) from a bare environment"
else
  no "hk.sh --version printed '$got_version' where VERSION says '$want_version'"
fi

# 2b. Every manifest points at a directory that ships. The plugin name and the skill directory are
#     different strings, so a manifest can name a path that no install ever creates: it loads
#     clean and provides nothing. Resolve each path against the plugin's own build directory.
manifest_skills() { # <manifest> -> each skills path, one per line, unquoted
  tr ',' '\n' <"$1" | sed -n 's/^ *"skills": *\["\(.*\)"\]$/\1/p'
}
manifest_paths=0
manifest_missing=''
for manifest in plugins/hostkit/plugin.json plugins/hostkit-readonly/plugin.json; do
  while IFS= read -r rel; do
    [[ -n $rel ]] || continue
    manifest_paths=$((manifest_paths + 1))
    [[ -d $(dirname "$manifest")/${rel#./} ]] || manifest_missing="$manifest_missing $manifest=-\>$rel"
  done < <(manifest_skills "$manifest")
done
if [[ $manifest_paths -ge 2 && -z $manifest_missing ]]; then
  ok "every plugin.json skills path resolves to a shipped directory ($manifest_paths checked)"
else
  no "a plugin.json skills path does not resolve to a directory:${manifest_missing:- (fewer than two paths found)}"
fi

# 3. Usage and credential failures exit 2 without touching the network. The "not readable"
#    fixture lives in this run's scratch dir, so the check never depends on the caller's HOME.
node_key=$scratch/does-not-exist/hostkit-none
expect_exit 2 "no credential exits 2" env -i HOME=/nonexistent PATH="$child_path" /bin/bash "$HK" getLicense
expect_exit 2 "unknown endpoint exits 2" \
  env -i HOME="$probe_home" PATH="$child_path" HOSTKIT_API_KEY_FILE="$node_key" /bin/bash "$HK" frobnicate
expect_exit 2 "malformed date exits 2" \
  env -i HOME="$probe_home" PATH="$child_path" HOSTKIT_API_KEY_FILE="$node_key" /bin/bash "$HK" getReservations from_date=foo
expect_exit 2 "date_filter outside its enum exits 2" \
  env -i HOME="$probe_home" PATH="$child_path" HOSTKIT_API_KEY_FILE="$node_key" /bin/bash "$HK" getReservations 2026-11-01 2026-11-30 date_filter=bogus
expect_exit 2 "a list without a window exits 2" \
  env -i HOME="$probe_home" PATH="$child_path" HOSTKIT_API_KEY_FILE="$node_key" /bin/bash "$HK" getReservations

# 4. The write gate refuses before the credential lookup: no key is present here, and the
#    answer is still 3, not 2 — which is only possible if nothing tried to authenticate.
expect_exit 3 "a write without the unlock exits 3" \
  env -i HOME=/nonexistent PATH="$child_path" /bin/bash "$HK" addGuest rcode=X name=Y
expect_exit 3 "an unlock for another endpoint exits 3" \
  env -i HOME=/nonexistent PATH="$child_path" HOSTKIT_ALLOW_WRITES=getLicense /bin/bash "$HK" addGuest rcode=X name=Y

# 5. The read-only build is a boundary in code: the same call with the unlock still refuses.
expect_exit 3 "the read-only build refuses an unlocked write" \
  env -i HOME=/nonexistent PATH="$child_path" HOSTKIT_ALLOW_WRITES=1 /bin/bash "$RO" addGuest rcode=X name=Y

# 6. Reads are gated in: get*/validate* are the only endpoints that pass the gate without a key.
expect_exit 2 "a read passes the write gate (fails later on the credential)" \
  env -i HOME=/nonexistent PATH="$child_path" /bin/bash "$HK" getReservations 2026-11-01 2026-11-30

# 7. No second store. A ~/.config/hostkit/api_key sitting in HOME is never read, with or without
#    HOSTKIT_ALLOW_STORED_KEY: the environment on Hermes and HOSTKIT_API_KEY_FILE for a bare CI run
#    are the only sources. The decoy carries a character Hostkit keys never carry, so any code path
#    that read it would answer differently.
store_home=$scratch/store-home
mkdir -p "$store_home/.config/hostkit"
printf 'decoy-key-store"\n' >"$store_home/.config/hostkit/api_key"
chmod 600 "$store_home/.config/hostkit/api_key"
expect_diag 2 "no credential" "a ~/.config/hostkit/api_key in HOME is never read" \
  env -i HOME="$store_home" PATH="$child_path" /bin/bash "$HK" getLicense
expect_diag 2 "no credential" "HOSTKIT_ALLOW_STORED_KEY is not a credential route" \
  env -i HOME="$store_home" PATH="$child_path" HOSTKIT_ALLOW_STORED_KEY=1 /bin/bash "$HK" getLicense

# 8. Projection behaviour, offline: no row is invisible, no timestamp needs re-converting, and a
#    refusal that arrives with HTTP 200 is still an exit 4.
py=$(command -v python3 2>/dev/null || true)
if [[ -z $py ]]; then
  skip "-- projection checks: empty window (no python3 on PATH)"
  skip "-- projection checks: ISO companion (no python3 on PATH)"
  skip "-- projection checks: --fields is exact (no python3 on PATH)"
  skip "-- projection checks: named companion (no python3 on PATH)"
  skip "-- projection checks: 200 error body (no python3 on PATH)"
  skip "-- projection checks: localised field without tzdata (no python3 on PATH)"
  skip "-- projection checks: epoch-only request without tzdata (no python3 on PATH)"
else
  body=$scratch/body.json err=$scratch/proj.err
  printf '[]\n' >"$body"
  out=$("$py" "$PROJECTOR" --endpoint getReservations --status 200 --body "$body" 2>"$err")
  got=$?
  if [[ $got == 0 && -z $out ]] && grep -q 'empty list, 0 rows' "$err"; then
    ok "an empty window prints an explicit empty-state line (stderr) and no rows"
  else
    no "an empty window is indistinguishable from a silent projection (exit $got)"
  fi
  printf '[{"rcode":"X","arrival":"1793491200","departure":"1793577600"}]\n' >"$body"
  out=$("$py" "$PROJECTOR" --endpoint getReservations --status 200 --body "$body" 2>/dev/null)
  if [[ $out == *'"arrival":"1793491200"'* && $out == *'"arrival_iso":"2026-11-01T00:00:00'* ]]; then
    ok "an epoch field keeps its value and gains an ISO companion"
  else
    no "the projection did not emit an ISO companion beside an epoch field"
  fi
  printf '[{"rcode":"X","in_date":"1793491200","out_date":"1793577600","name":"Y"}]\n' >"$body"
  keys() { # <json row> -> its keys in output order
    printf '%s' "$1" | "$py" -c 'import json,sys; print(",".join(json.load(sys.stdin)))'
  }
  out=$("$py" "$PROJECTOR" --endpoint getReservations --status 200 --body "$body" --fields rcode,in_date,out_date 2>/dev/null)
  got=$(keys "$out")
  if [[ $got == rcode,in_date,out_date ]]; then
    ok "--fields returns exactly the names it was given (no ISO companion slipped in)"
  else
    no "--fields grew the row: asked for rcode,in_date,out_date, got '$got'"
  fi
  out=$("$py" "$PROJECTOR" --endpoint getReservations --status 200 --body "$body" \
    --fields rcode,in_date,in_date_iso,out_date,out_date_iso 2>/dev/null)
  got=$(keys "$out")
  if [[ $got == rcode,in_date,in_date_iso,out_date,out_date_iso && $out == *'"in_date_iso":"'* ]]; then
    ok "--fields keeps a companion the caller names, computed from the field beside it"
  else
    no "a named ISO companion was dropped or invented (got '$got')"
  fi
  printf '{"error":"invalid format for APIKEY provided"}\n' >"$body"
  out=$("$py" "$PROJECTOR" --endpoint getLicense --status 200 --body "$body" 2>"$err")
  got=$?
  if [[ $got == 4 && -z $out ]] && grep -q 'invalid format for APIKEY provided' "$err"; then
    ok "an error body that arrived with HTTP 200 exits 4 and prints no payload"
  else
    no "a 200 error body did not exit 4 (exit $got)"
  fi

  # 8b. The property timezone is Lisbon or it is an error. A stub importable as `zoneinfo` fails
  #     the way a minimal container without tzdata does, so nothing has to be uninstalled: a
  #     localised field must fail loudly, and an epoch-only request must not pay for the zone.
  no_tz=$scratch/no-tzdata
  mkdir -p "$no_tz"
  printf 'raise ImportError("simulated: this host has no timezone database")\n' >"$no_tz/zoneinfo.py"
  printf '[{"rcode":"X","arrival":"1793491200","departure":"1793577600"}]\n' >"$body"
  out=$(env PYTHONPATH="$no_tz" "$py" "$PROJECTOR" --endpoint getReservations --status 200 \
    --body "$body" 2>"$err")
  got=$?
  if [[ $got == 2 && -z $out ]] && grep -q 'tzdata' "$err" && grep -q 'epoch field' "$err"; then
    ok "a localised field without tzdata fails loudly instead of printing a +00:00 value"
  else
    no "a host without tzdata answered a localised field with '$out' (exit $got)"
  fi
  out=$(env PYTHONPATH="$no_tz" "$py" "$PROJECTOR" --endpoint getReservations --status 200 \
    --body "$body" --fields rcode,arrival 2>"$err")
  got=$?
  if [[ $got == 0 && $out == *'"arrival":"1793491200"'* && $out != *_iso* && ! -s $err ]]; then
    ok "an epoch-only request still works on a host without tzdata"
  else
    no "an epoch-only request failed on a host without tzdata (exit $got): $(cat "$err")"
  fi
fi

# 9. Live checks, only with a credential. The child is handed an explicit mode-600 file: the key
#    stays out of argv and out of the inherited environment, so it does not matter whether the
#    caller's credential came from the Hermes environment or from a standalone file. Verification
#    follows the same order the CLI does: environment, then an explicit file.
export HOSTKIT_API_KEY="${HOSTKIT_API_KEY:-}"
live_key_file=''
if [[ -n ${HOSTKIT_API_KEY:-} ]]; then
  live_key_file=$scratch/live-key
  (umask 077 && printf '%s\n' "$HOSTKIT_API_KEY" >"$live_key_file")
  chmod 600 "$live_key_file"
elif [[ -n ${HOSTKIT_API_KEY_FILE:-} && -r ${HOSTKIT_API_KEY_FILE:-} ]]; then
  live_key_file=$HOSTKIT_API_KEY_FILE
fi

live() { # <endpoint> [args...] — env -i, plus one explicit key file
  env -i HOME="$probe_home" PATH="$child_path" HOSTKIT_API_KEY_FILE="$live_key_file" /bin/bash "$HK" "$@"
}

if [[ -n $live_key_file || ${1:-} == --live ]]; then
  out=$(live getLicense 2>/dev/null)
  got=$?
  if [[ $got == 0 && $out == *'"plan"'* ]]; then
    ok "live getLicense returns a license object"
  else
    no "live getLicense failed (exit $got)"
  fi

  out=$(live getReservations 2026-11-01 2026-11-30 2>/dev/null)
  got=$?
  if [[ $got == 0 ]]; then ok "live getReservations returns"; else no "live getReservations failed (exit $got)"; fi

  expect_exit 4 "an unlocked write reaches the API and returns its validation error (HTTP 200, exit 4)" \
    env -i HOME="$probe_home" PATH="$child_path" HOSTKIT_ALLOW_WRITES=1 \
    HOSTKIT_API_KEY_FILE="$live_key_file" /bin/bash "$HK" addGuest rcode=verify-shape

  # 10. The no-fallback proof. The environment key alone is canonical: with a decoy store sitting
  #     in HOME and no file route named, the call must still succeed on the environment key. The
  #     decoy carries a character Hostkit keys never carry, so any code path that read the store
  #     instead would exit 2 rather than 0.
  if [[ -n ${HOSTKIT_API_KEY:-} ]]; then
    decoy_home=$scratch/decoy-home
    mkdir -p "$decoy_home/.config/hostkit"
    printf 'decoy-key-store"\n' >"$decoy_home/.config/hostkit/api_key"
    chmod 600 "$decoy_home/.config/hostkit/api_key"
    out=$(
      HOME="$decoy_home" PATH="$child_path" HOSTKIT_API_KEY_FILE='' \
        /bin/bash "$HK" getLicense 2>/dev/null
    )
    got=$?
    if [[ $got == 0 && $out == *'"plan"'* ]]; then
      ok "no silent fallback: the environment key is used while a decoy store sits in HOME"
    else
      no "the environment key was not enough on its own (exit $got)"
    fi
  fi
else
  skip "live getLicense returns a license object (no credential; pass --live to insist)"
  skip "live getReservations returns (no credential; pass --live to insist)"
  skip "an unlocked write reaches the API and returns its validation error (no credential; pass --live to insist)"
fi

printf '\n%s passed, %s failed, %s skipped\n' "$pass" "$fail" "$skips"
((fail == 0))
