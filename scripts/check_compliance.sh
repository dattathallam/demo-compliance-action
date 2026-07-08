#!/usr/bin/env bash
# Scans _work/_actions on the GitHub Actions runner and checks every action
# that is directly referenced in the calling workflow (except self) against
# the compliance mock server. Transitive dependencies pulled in by composite
# actions are skipped.
#
# Version routing:
#   SHA (40 hex chars) → POST /api/curation   (direct policy check on that commit)
#   tag (v4, v4.1.1)   → POST /api/versions   (server resolves + filters by policy)
#   branch (main, …)   → POST /api/versions   (server fetches last 10 commits + policy)
#
# A Markdown step summary is written to GITHUB_STEP_SUMMARY with:
#   - A top-level table showing each action's status at a glance
#   - Per-action detail sections showing resolved versions and rejection reasons
set -euo pipefail

MOCK_SERVER_URL="${INPUT_MOCK_SERVER_URL}"
GITHUB_TOKEN="${INPUT_GITHUB_TOKEN}"
FAIL_ON_VIOLATION="${INPUT_FAIL_ON_VIOLATION:-true}"
MIN_AGE_DAYS="${INPUT_MIN_AGE_DAYS:-7}"

# _work/_actions lives one level above RUNNER_WORKSPACE (/home/runner/work/repo)
ACTIONS_DIR="$(dirname "${RUNNER_WORKSPACE}")/_actions"

# Self-identification so we skip the compliance action itself.
SELF_OWNER=""
SELF_REPO=""
SELF_REF=""
if [[ -n "${GITHUB_ACTION_REPOSITORY:-}" ]]; then
  SELF_OWNER="${GITHUB_ACTION_REPOSITORY%%/*}"
  SELF_REPO="${GITHUB_ACTION_REPOSITORY#*/}"
  SELF_REF="${GITHUB_ACTION_REF:-}"
fi

VIOLATIONS_FOUND=false

# Two temp files that are assembled into GITHUB_STEP_SUMMARY at the end:
#   SUMMARY_TABLE  — one table row per action  (the at-a-glance overview)
#   SUMMARY_DETAIL — one collapsible section per action (resolved versions, reasons)
SUMMARY_TABLE=$(mktemp)
SUMMARY_DETAIL=$(mktemp)

trow()   { echo "$1" >> "$SUMMARY_TABLE";  }
detail() { echo "$1" >> "$SUMMARY_DETAIL"; }

# ── helpers ──────────────────────────────────────────────────────────────────

is_sha() {
  [[ "$1" =~ ^[0-9a-fA-F]{40}$ ]]
}

is_version_tag() {
  local stripped="${1#v}"
  [[ "$stripped" =~ ^[0-9] ]]
}

short_sha() { echo "${1:0:8}"; }

fmt_date() {
  # Turn RFC3339 "2024-01-15T10:30:00Z" into "2024-01-15"
  echo "${1%%T*}"
}

# Downloads a GitHub zipball and replaces the contents of action_dir with it.
# GitHub zips always contain a single top-level directory (owner-repo-sha/);
# we copy its contents into action_dir so the runner picks up the new code.
replace_action() {
  local action_dir="$1" download_url="$2" action_name="$3"
  local tmp_zip tmp_extract inner_dir

  echo "  replacing: $action_dir"

  tmp_zip=$(mktemp)
  tmp_extract=$(mktemp -d)

  if ! curl -s -L -f -o "$tmp_zip" \
      -H "Authorization: Bearer $GITHUB_TOKEN" \
      "$download_url"; then
    echo "::warning::[$action_name] Failed to download compliant version zip from $download_url"
    rm -f "$tmp_zip"; rm -rf "$tmp_extract"
    return 1
  fi

  if ! unzip -q "$tmp_zip" -d "$tmp_extract" 2>/dev/null; then
    echo "::warning::[$action_name] Failed to extract downloaded zip"
    rm -f "$tmp_zip"; rm -rf "$tmp_extract"
    return 1
  fi

  inner_dir=$(find "$tmp_extract" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -1)
  if [[ -z "$inner_dir" ]]; then
    echo "::warning::[$action_name] Unexpected zip structure — no inner directory found"
    rm -f "$tmp_zip"; rm -rf "$tmp_extract"
    return 1
  fi

  find "$action_dir" -mindepth 1 -delete
  cp -r "$inner_dir/." "$action_dir/"

  rm -f "$tmp_zip"; rm -rf "$tmp_extract"
  echo "  replaced successfully"
}

# ── curation check (SHA) ─────────────────────────────────────────────────────

curation_check() {
  local action_name="$1" owner="$2" repo="$3" sha="$4" action_dir="$5" parent_note="${6:-}"
  local short; short=$(short_sha "$sha")
  local dep_suffix=""
  [[ -n "$parent_note" ]] && dep_suffix=" · $parent_note"

  echo "  type: SHA → POST /api/curation"

  # Fetch commit metadata so we can supply releaseDate to the curation API.
  local release_date
  if ! release_date=$(GH_TOKEN="$GITHUB_TOKEN" gh api \
      "repos/$owner/$repo/commits/$sha" \
      --jq '.commit.committer.date' 2>/dev/null); then
    echo "::error::[$action_name] Could not fetch commit info for $short…"
    trow "| \`$action_name\` | \`${short}…\` | SHA | ❌ Error | Could not fetch commit metadata${dep_suffix} |"
    detail ""
    detail "<details><summary><b><code>$action_name</code> @ <code>${short}…</code></b> — ❌ Error</summary>"
    detail ""
    detail "Could not retrieve commit metadata from GitHub. Check that the token has **read** access to the repository."
    detail ""
    detail "</details>"
    VIOLATIONS_FOUND=true
    return
  fi

  local download_url="https://api.github.com/repos/$owner/$repo/zipball/$sha"
  local payload
  payload=$(jq -n \
    --arg u "$download_url" \
    --arg v "$sha" \
    --arg d "$release_date" \
    '{downloadUrl: $u, version: $v, releaseDate: $d}')

  local tmp_body; tmp_body=$(mktemp)
  local status_code
  status_code=$(curl -s -o "$tmp_body" -w "%{http_code}" \
    -X POST "${MOCK_SERVER_URL}/api/curation" \
    -H "Content-Type: application/json" \
    -H "X-GitHub-Token: $GITHUB_TOKEN" \
    -H "X-Immaturity-Days: $MIN_AGE_DAYS" \
    -d "$payload")

  case "$status_code" in
    200)
      replace_action "$action_dir" "$download_url" "$action_name"
      echo "::notice::[$action_name@${short}…] approved"
      trow "| \`$action_name\` | \`${short}…\` | SHA | ✅ Approved | Committed $(fmt_date "$release_date")${dep_suffix} |"
      detail ""
      detail "<details><summary><b><code>$action_name</code> @ <code>${short}…</code></b> — ✅ Approved</summary>"
      detail ""
      detail "| Field | Value |"
      detail "|-------|-------|"
      detail "| Type | SHA (pinned commit) |"
      detail "| Commit date | \`$release_date\` |"
      detail "| Policy | Immaturity (min age ${MIN_AGE_DAYS}d) — **passed** |"
      detail "| Replaced with | \`${short}…\` (same SHA, verified compliant) |"
      [[ -n "$parent_note" ]] && detail "| Brought in by | $parent_note |"
      detail ""
      detail "</details>"
      ;;
    403)
      local reason
      reason=$(jq -r '.reason // "policy rejected"' "$tmp_body" 2>/dev/null || echo "policy rejected")
      echo "::error::[$action_name@${short}…] REJECTED — $reason"
      trow "| \`$action_name\` | \`${short}…\` | SHA | ❌ Rejected | $reason${dep_suffix} |"
      detail ""
      detail "<details open><summary><b><code>$action_name</code> @ <code>${short}…</code></b> — ❌ Rejected</summary>"
      detail ""
      detail "| Field | Value |"
      detail "|-------|-------|"
      detail "| Type | SHA (pinned commit) |"
      detail "| Commit date | \`$release_date\` |"
      detail "| Policy | Immaturity (min age ${MIN_AGE_DAYS}d) — **failed** |"
      detail "| Reason | $reason |"
      [[ -n "$parent_note" ]] && detail "| Brought in by | $parent_note |"
      detail ""
      detail "</details>"
      VIOLATIONS_FOUND=true
      ;;
    *)
      echo "::warning::[$action_name@${short}…] curation API returned HTTP $status_code"
      trow "| \`$action_name\` | \`${short}…\` | SHA | ⚠️ Error | Curation API HTTP $status_code${dep_suffix} |"
      detail ""
      detail "<details><summary><b><code>$action_name</code> @ <code>${short}…</code></b> — ⚠️ Error</summary>"
      detail ""
      detail "Curation API returned an unexpected HTTP **$status_code**."
      detail ""
      detail "</details>"
      ;;
  esac

  rm -f "$tmp_body"
}

# ── versions check (tag or branch) ───────────────────────────────────────────

versions_check() {
  local action_name="$1" ref="$2" kind="$3" action_dir="$4" parent_note="${5:-}"
  local dep_suffix=""
  [[ -n "$parent_note" ]] && dep_suffix=" · $parent_note"

  echo "  type: $kind → POST /api/versions"

  local payload
  payload=$(jq -n \
    --arg a "$action_name" \
    --arg v "$ref" \
    '{action: $a, version: $v}')

  local tmp_body; tmp_body=$(mktemp)
  local status_code
  status_code=$(curl -s -o "$tmp_body" -w "%{http_code}" \
    -X POST "${MOCK_SERVER_URL}/api/versions" \
    -H "Content-Type: application/json" \
    -H "X-GitHub-Token: $GITHUB_TOKEN" \
    -H "X-Immaturity-Days: $MIN_AGE_DAYS" \
    -d "$payload")

  if [[ "$status_code" != "200" ]]; then
    echo "::error::[$action_name@$ref] versions API returned HTTP $status_code"
    trow "| \`$action_name\` | \`$ref\` | $kind | ❌ Error | Versions API HTTP $status_code |"
    detail ""
    detail "<details><summary><b><code>$action_name</code> @ <code>$ref</code></b> — ❌ Error</summary>"
    detail ""
    detail "Versions API returned HTTP **$status_code**. The server may be unreachable or the action repository could not be found."
    detail ""
    detail "</details>"
    VIOLATIONS_FOUND=true
    rm -f "$tmp_body"
    return
  fi

  local count versions_json
  count=$(jq '.versions | length' "$tmp_body" 2>/dev/null || echo 0)
  versions_json=$(cat "$tmp_body")
  rm -f "$tmp_body"

  local current_version current_date
  current_version=$(echo "$versions_json" | jq -r '.currentLatest.version // ""')
  current_date=$(echo "$versions_json" | jq -r '.currentLatest.releaseDate // ""')

  local latest_version latest_date latest_url
  latest_version=$(echo "$versions_json" | jq -r '.versions[0].version // ""')
  latest_date=$(echo "$versions_json" | jq -r '.versions[0].releaseDate // ""')
  latest_url=$(echo "$versions_json" | jq -r '.versions[0].downloadUrl // ""')

  local kind_label
  if [[ "$kind" == "tag" ]] && [[ "$ref" =~ \. ]]; then
    kind_label="Specific tag"
  elif [[ "$kind" == "tag" ]]; then
    kind_label="Floating tag"
  else
    kind_label="Branch"
  fi

  if [[ "$count" -eq 0 ]]; then
    echo "::error::[$action_name@$ref] REJECTED — no policy-compliant versions found"
    local cur_note=""
    [[ -n "$current_version" ]] && cur_note=" (runner had: \`$current_version\` — $(fmt_date "$current_date"))"
    trow "| \`$action_name\` | \`$ref\` | $kind_label | ❌ Rejected | No compliant version found${cur_note}${dep_suffix} |"

    detail ""
    detail "<details open><summary><b><code>$action_name</code> @ <code>$ref</code></b> ($kind_label) — ❌ Rejected</summary>"
    detail ""
    detail "> **No versions passed the immaturity policy (minimum age: ${MIN_AGE_DAYS} days).**"
    detail "> All versions resolved from \`$ref\` were released too recently."

    if [[ "$kind" == "tag" ]]; then
      detail ">"
      detail "> Consider pinning to an older release that has aged past the ${MIN_AGE_DAYS}-day threshold."
    else
      detail ">"
      detail "> None of the 10 most recent commits on branch \`$ref\` are old enough."
      detail "> Consider pinning to a specific tag or SHA instead of a branch."
    fi

    detail ""
    detail "</details>"
    VIOLATIONS_FOUND=true
    return
  fi

  local notes_col resolved_label
  if [[ "$kind" == "tag" && ! "$ref" =~ \. ]]; then
    if [[ "$current_version" != "$latest_version" && -n "$current_version" ]]; then
      notes_col="Runner had: \`$current_version\` ($(fmt_date "$current_date")) → Pinned to: \`$latest_version\` ($(fmt_date "$latest_date"))"
    else
      notes_col="Runner had: \`$current_version\` → Compliant: \`$latest_version\` ($(fmt_date "$latest_date"))"
    fi
    resolved_label="Floating tag \`$ref\` resolved to \`$latest_version\` as the latest policy-compliant release ($(fmt_date "$latest_date"))."
  elif [[ "$kind" == "tag" ]]; then
    notes_col="Runner had: \`$current_version\` ($(fmt_date "$current_date")) — Compliant ✅"
    resolved_label="Specific tag \`$ref\` is policy-compliant. Released $(fmt_date "$latest_date") (min age: ${MIN_AGE_DAYS}d)."
  else
    local short_cur="${current_version:0:8}" short_pin="${latest_version:0:8}"
    if [[ "$current_version" != "$latest_version" && -n "$current_version" ]]; then
      notes_col="Runner had: \`${short_cur}…\` ($(fmt_date "$current_date")) → Pinned to: \`${short_pin}…\` ($(fmt_date "$latest_date"))"
    else
      notes_col="Runner had: \`${short_cur}…\` → Compliant: \`${short_pin}…\` ($(fmt_date "$latest_date"))"
    fi
    resolved_label="Branch \`$ref\` resolved to commit \`$latest_version\` as the latest policy-compliant commit ($(fmt_date "$latest_date"))."
  fi

  replace_action "$action_dir" "$latest_url" "$action_name"
  echo "::notice::[$action_name@$ref] approved — $notes_col"
  trow "| \`$action_name\` | \`$ref\` | $kind_label | ✅ Approved | ${notes_col}${dep_suffix} |"

  detail ""
  detail "<details><summary><b><code>$action_name</code> @ <code>$ref</code></b> ($kind_label) — ✅ Approved</summary>"
  detail ""
  detail "$resolved_label"
  detail ""
  detail "| Field | Value |"
  detail "|-------|-------|"
  detail "| Runner had (latest) | \`$current_version\` ($(fmt_date "$current_date")) |"
  detail "| Pinned to (compliant) | \`$latest_version\` ($(fmt_date "$latest_date")) |"
  detail "| Policy | Immaturity (min age ${MIN_AGE_DAYS}d) — **passed** |"
  detail "| Replaced with | \`$latest_version\` ✅ |"
  [[ -n "$parent_note" ]] && detail "| Brought in by | $parent_note |"
  detail ""
  detail "</details>"
}

# ── per-action dispatcher ────────────────────────────────────────────────────

check_action() {
  local owner="$1" repo="$2" ref="$3" action_dir="$4" parent_note="${5:-}"
  local action_name="$owner/$repo"

  echo ""
  echo "Checking: $action_name @ $ref"

  if is_sha "$ref"; then
    curation_check "$action_name" "$owner" "$repo" "$ref" "$action_dir" "$parent_note"
  elif is_version_tag "$ref"; then
    versions_check "$action_name" "$ref" "tag" "$action_dir" "$parent_note"
  else
    versions_check "$action_name" "$ref" "branch" "$action_dir" "$parent_note"
  fi
}

# ── direct-action set ────────────────────────────────────────────────────────
# Fetch the calling workflow file from the GitHub API and extract every
# "uses: owner/repo@ref" line.  Entries not in this set are transitive
# dependencies; they are still evaluated but annotated with their parent.
#
# GITHUB_WORKFLOW_REF = "owner/repo/.github/workflows/file.yml@refs/heads/main"
build_direct_action_set() {
  local wf_ref="${GITHUB_WORKFLOW_REF:-}"
  if [[ -z "$wf_ref" ]]; then
    echo ""
    return
  fi

  local wf_repo wf_path wf_git_ref
  wf_repo="$(echo "$wf_ref"    | awk -F'/' '{print $1"/"$2}')"
  wf_path="$(echo "$wf_ref"    | sed 's|^[^/]*/[^/]*/||; s|@.*$||')"
  wf_git_ref="$(echo "$wf_ref" | awk -F'@' '{print $2}')"

  GH_TOKEN="$GITHUB_TOKEN" gh api \
    "repos/${wf_repo}/contents/${wf_path}?ref=${wf_git_ref}" \
    --jq '.content' 2>/dev/null \
    | base64 -d \
    | grep -E '^\s+uses:\s+[^#]' \
    | sed 's/.*uses:[[:space:]]*//' \
    | tr -d '"'"'" \
    | grep -v '^$' \
    | sort -u
}

DIRECT_ACTIONS="$(build_direct_action_set)"

is_direct_action() {
  local owner="$1" repo="$2" ref="$3"
  echo "$DIRECT_ACTIONS" | grep -qF "${owner}/${repo}@${ref}"
}

# Search each direct action's downloaded action.yml for a "uses: owner/repo@"
# reference.  Returns the first matching direct action's owner/repo@ref, which
# is the parent that pulled in the transitive dependency.
find_parent() {
  local dep_owner="$1" dep_repo="$2"

  while IFS= read -r direct_ref; do
    [[ -z "$direct_ref" ]] && continue
    local d_owner d_rest d_repo d_ref
    d_owner="${direct_ref%%/*}"
    d_rest="${direct_ref#*/}"
    d_repo="${d_rest%@*}"
    d_ref="${d_rest##*@}"

    local action_yml="${ACTIONS_DIR}/${d_owner}/${d_repo}/${d_ref}/action.yml"
    if [[ -f "$action_yml" ]] && \
       grep -qE "uses:[[:space:]]+['\"]?${dep_owner}/${dep_repo}@" "$action_yml" 2>/dev/null; then
      echo "$direct_ref"
      return
    fi
  done <<< "$DIRECT_ACTIONS"
}

# ── main ─────────────────────────────────────────────────────────────────────

if [[ ! -d "$ACTIONS_DIR" ]]; then
  echo "::warning::Actions directory not found at $ACTIONS_DIR — nothing to check"
  echo "violations_found=false" >> "$GITHUB_OUTPUT"
  {
    echo "## 🔍 Action Compliance Report"
    echo ""
    echo "> ⚠️ No actions directory found at \`$ACTIONS_DIR\`. Nothing to check."
  } >> "$GITHUB_STEP_SUMMARY"
  exit 0
fi

echo "Scanning: $ACTIONS_DIR"
echo "Self:     ${SELF_OWNER:-<unknown>}/${SELF_REPO:-<unknown>}@${SELF_REF:-<unknown>}"
echo "Policy:   immaturity — minimum age ${MIN_AGE_DAYS} days"
echo "Server:   $MOCK_SERVER_URL"

while IFS= read -r action_dir; do
  rel="${action_dir#"${ACTIONS_DIR}"/}"
  IFS='/' read -ra parts <<< "$rel"
  [[ "${#parts[@]}" -lt 3 ]] && continue

  owner="${parts[0]}"
  repo="${parts[1]}"
  ref="${parts[2]}"

  # Primary exclusion: env-var identity set by GitHub from the uses: field.
  if [[ "$owner" == "$SELF_OWNER" && "$repo" == "$SELF_REPO" && "$ref" == "$SELF_REF" ]]; then
    echo "Skipping self (identity): $owner/$repo@$ref"
    continue
  fi

  # Fallback exclusion: compare filesystem paths.
  # GITHUB_ACTION_REPOSITORY/REF can be unset inside composite shell steps;
  # GITHUB_ACTION_PATH is always set and resolves to the action's root directory,
  # which is the same path that find returns for this action's entry.
  if [[ -n "${GITHUB_ACTION_PATH:-}" ]]; then
    self_path="$(realpath "${GITHUB_ACTION_PATH}" 2>/dev/null || echo "${GITHUB_ACTION_PATH}")"
    this_path="$(realpath "${action_dir}"          2>/dev/null || echo "${action_dir}")"
    if [[ "$self_path" == "$this_path" || "$self_path" == "$this_path/"* ]]; then
      echo "Skipping self (path): $owner/$repo@$ref"
      continue
    fi
  fi

  # Detect transitive dependencies and find their parent action.
  parent_note=""
  if [[ -n "$DIRECT_ACTIONS" ]] && ! is_direct_action "$owner" "$repo" "$ref"; then
    parent="$(find_parent "$owner" "$repo")"
    if [[ -n "$parent" ]]; then
      parent_note="transitive dep of \`$parent\`"
    else
      parent_note="transitive dep (parent unknown)"
    fi
    echo "  [transitive] $owner/$repo@$ref — $parent_note"
  fi

  check_action "$owner" "$repo" "$ref" "$action_dir" "$parent_note"

done < <(find "$ACTIONS_DIR" -mindepth 3 -maxdepth 3 -type d 2>/dev/null | sort)

echo ""

# ── write GITHUB_STEP_SUMMARY ────────────────────────────────────────────────

overall_icon="✅"
overall_label="All actions approved"
if [[ "$VIOLATIONS_FOUND" == "true" ]]; then
  overall_icon="❌"
  overall_label="Policy violations detected"
fi

{
  echo "## ${overall_icon} Action Compliance Report"
  echo ""
  echo "| Setting | Value |"
  echo "|---------|-------|"
  echo "| Policy | Immaturity — minimum age **${MIN_AGE_DAYS} days** |"
  echo "| Server | \`${MOCK_SERVER_URL}\` |"
  echo "| Workflow run | [#${GITHUB_RUN_NUMBER}](${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}) |"
  echo ""
  echo "### At a Glance"
  echo ""
  echo "| Action | Version | Type | Status | Notes |"
  echo "|--------|---------|------|--------|-------|"
  cat "$SUMMARY_TABLE"
  echo ""
  echo "### Details"
  echo ""
  cat "$SUMMARY_DETAIL"
  echo ""
  echo "---"
  echo "_${overall_label}_"
} >> "$GITHUB_STEP_SUMMARY"

rm -f "$SUMMARY_TABLE" "$SUMMARY_DETAIL"

# ── final exit ────────────────────────────────────────────────────────────────

if [[ "$VIOLATIONS_FOUND" == "true" ]]; then
  echo "violations_found=true" >> "$GITHUB_OUTPUT"
  if [[ "$FAIL_ON_VIOLATION" == "true" ]]; then
    echo "::error::Compliance check failed — one or more actions were rejected by policy."
    exit 1
  else
    echo "::warning::Compliance violations detected (fail_on_violation=false, continuing)."
  fi
else
  echo "violations_found=false" >> "$GITHUB_OUTPUT"
  echo "All actions passed compliance checks."
fi
