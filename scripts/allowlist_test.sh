#!/usr/bin/env bash
# Tests the allowlist matching in check_compliance.sh.
#
#   bash scripts/allowlist_test.sh
#
# Matching decides which actions are NOT checked against the curation server, so
# a false positive here silently skips policy enforcement. That makes the
# "does not match" cases the important ones.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Load the shipped lower/is_allowlisted definitions from between the marker
# comments, so this test cannot drift from the code it is testing.
eval "$(sed -n '/# allowlist:begin/,/# allowlist:end/p' "$here/check_compliance.sh")"

fail=0

# check DESC ALLOWLIST OWNER REPO REF WANT   (WANT: 0 = allowlisted, 1 = checked)
check() {
  local desc="$1" got
  # Mirrors the normalisation check_compliance.sh applies to INPUT_ALLOWLIST.
  ALLOWLIST="$(printf '%s' "$2" \
    | tr ',' '\n' \
    | sed 's/#.*//; s/^[[:space:]]*//; s/[[:space:]]*$//' \
    | grep -v '^$' || true)"

  if is_allowlisted "$3" "$4" "$5"; then got=0; else got=1; fi
  if [[ "$got" != "$6" ]]; then
    echo "FAIL: $desc"
    echo "  is_allowlisted($3, $4, $5) with allowlist [$2] = $got, want $6"
    fail=1
  else
    echo "ok: $desc"
  fi
}

# --- nothing is allowlisted by default --------------------------------------
check "empty allowlist allows nothing"      ""                 actions checkout v4 1
check "comment-only line ignored"           "# nothing here"   actions checkout v4 1

# --- owner/repo: every ref ---------------------------------------------------
check "exact repo, any ref"                 "actions/checkout" actions checkout v4     0
check "exact repo, sha ref"                 "actions/checkout" actions checkout abc123 0
check "sibling repo is not covered"         "actions/checkout" actions cache    v4     1
check "prefix of a repo name does not match" "actions/check"   actions checkout v4     1

# --- owner/repo@ref: one exact ref -------------------------------------------
check "repo@ref exact match"                "actions/checkout@v4" actions checkout v4 0
check "repo@ref rejects another ref"        "actions/checkout@v4" actions checkout v3 1
check "repo@sha exact match"                "hashicorp/setup-terraform@b9cd54a1" \
                                            hashicorp setup-terraform b9cd54a1 0

# --- owner/*: every action under an owner ------------------------------------
check "org wildcard covers any repo"        "actions/*" actions cache v4 0
check "org wildcard does not cross owners"  "actions/*" evil    cache v4 1

# --- case handling: GitHub owner/repo names are case-insensitive -------------
check "case insensitive owner and repo"     "actions/checkout"    Actions CheckOut v4 0
check "case insensitive ref"                "actions/checkout@V4" actions checkout v4 0

# --- input parsing -----------------------------------------------------------
check "comma separated list"                "a/b, actions/checkout, c/d" actions checkout v4 0
check "newline separated list"              "$(printf 'a/b\nactions/checkout\n')" \
                                            actions checkout v4 0
check "trailing comment stripped"           "actions/checkout # trusted"  actions checkout v4 0
check "surrounding whitespace trimmed"      "   actions/checkout   "      actions checkout v4 0

echo
if [[ "$fail" -eq 0 ]]; then
  echo "all allowlist tests passed"
else
  echo "allowlist tests FAILED"
fi
exit "$fail"
