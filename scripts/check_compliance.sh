#!/usr/bin/env bash
# Scans _work/_actions on the GitHub Actions runner and checks every action
# that is directly referenced in the calling workflow (except self) against
# the compliance mock server. Transitive dependencies pulled in by composite
# actions are skipped.
#
# All version resolution now happens server-side. This action classifies each
# ref only to pick the right endpoint, then trusts the server's verdict and,
# for tags/branches, the tarball it streams back for the compliant version:
#
#   SHA (40 hex chars) → HEAD /artifactory/api/vcs/downloadCommit/…   (200/403 verdict)
#   tag (v4, v4.1.1)   → GET  /artifactory/api/vcs/downloadTag/…      (tarball of compliant release)
#   branch (main, …)   → GET  /artifactory/api/vcs/downloadBranch/…   (tarball of compliant commit)
#
# The server echoes the version it resolved to in the X-Resolved-Version /
# X-Resolved-Date response headers, and any rejection reason in
# X-Compliance-Reason. A pinned SHA that passes needs no replacement — the
# runner already has that exact commit — so only tag/branch refs are re-downloaded.
#
# A Markdown step summary is written to GITHUB_STEP_SUMMARY with:
#   - A top-level table showing each action's status at a glance
#     (Action | Version | Type | Parent | Status | Notes)
#   - Per-action detail sections showing the resolved version and rejection reasons
set -euo pipefail

MOCK_SERVER_URL="${INPUT_MOCK_SERVER_URL}"
GITHUB_TOKEN="${INPUT_GITHUB_TOKEN}"
FAIL_ON_VIOLATION="${INPUT_FAIL_ON_VIOLATION:-true}"
MIN_AGE_DAYS="${INPUT_MIN_AGE_DAYS:-7}"

# Allowlist patterns, normalised to one trimmed entry per line. Accepts either
# newline- or comma-separated input; `#` starts a comment. Each match skips a
# server round trip, and on a hosted runner that time is billed to the customer.
ALLOWLIST="$(printf '%s' "${INPUT_ALLOWLIST:-}" \
  | tr ',' '\n' \
  | sed 's/#.*//; s/^[[:space:]]*//; s/[[:space:]]*$//' \
  | grep -v '^$' || true)"

# The Artifactory VCS endpoints take a repository key that the mock server
# ignores; {userOrg}/{repo} carries the action identity. Any value works here.
REPO_KEY="github-remote"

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

# Counters behind the "cost" line in the report. The saving from the allowlist is
# only meaningful if it is measured, so the report states how many actions were
# checked, how many were skipped, and how long the loop took.
CHECKED_COUNT=0
ALLOWLISTED_COUNT=0
START_TS=$(date +%s)

# Two temp files that are assembled into GITHUB_STEP_SUMMARY at the end:
#   SUMMARY_TABLE  — one table row per action  (the at-a-glance overview)
#   SUMMARY_DETAIL — one collapsible section per action (resolved version, reasons)
SUMMARY_TABLE=$(mktemp)
SUMMARY_DETAIL=$(mktemp)

trow()   { echo "$1" >> "$SUMMARY_TABLE";  }
detail() { echo "$1" >> "$SUMMARY_DETAIL"; }

# ── helpers ──────────────────────────────────────────────────────────────────

is_sha() {
  [[ "$1" =~ ^[0-9a-fA-F]{40}$ ]]
}

# allowlist:begin — scripts/allowlist_test.sh loads everything between these
# markers, so the test exercises the shipped logic rather than a copy of it.
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# is_allowlisted reports whether owner/repo@ref matches any allowlist pattern.
# Matching is case-insensitive because GitHub treats owner and repo names that
# way, so `Actions/Checkout` in a workflow must match an `actions/checkout` entry.
#
#   owner/repo        every ref of that action
#   owner/repo@ref    one exact ref
#   owner/*           every action under that owner
is_allowlisted() {
  local owner="$1" repo="$2" ref="$3"
  [[ -z "$ALLOWLIST" ]] && return 1

  local target_repo target_ref pat lc_pat
  target_repo="$(lower "${owner}/${repo}")"
  target_ref="${target_repo}@$(lower "$ref")"

  # A here-string keeps the loop in the current shell, so `return` exits the
  # function rather than only a subshell.
  while IFS= read -r pat; do
    lc_pat="$(lower "$pat")"
    case "$lc_pat" in
      */\*) [[ "${target_repo%%/*}" == "${lc_pat%/*}" ]] && return 0 ;;
      *@*)  [[ "$target_ref" == "$lc_pat" ]]             && return 0 ;;
      *)    [[ "$target_repo" == "$lc_pat" ]]            && return 0 ;;
    esac
  done <<< "$ALLOWLIST"
  return 1
}
# allowlist:end

is_version_tag() {
  local stripped="${1#v}"
  [[ "$stripped" =~ ^[0-9] ]]
}

short_sha() { echo "${1:0:8}"; }

fmt_date() {
  # Turn RFC3339 "2024-01-15T10:30:00Z" into "2024-01-15"
  echo "${1%%T*}"
}

# header_value extracts a response header (case-insensitive) from a curl -D dump.
# Trailing `|| true` keeps an absent header from failing the pipeline under
# `set -o pipefail` (grep exits non-zero on no match), which would otherwise
# abort the whole script via `set -e`.
header_value() {
  local file="$1" name="$2"
  grep -i "^${name}:" "$file" 2>/dev/null | tail -1 \
    | sed "s/^[^:]*:[[:space:]]*//" | tr -d '\r' || true
}

# Parent column cell: action name or em-dash when top-level.
parent_cell() {
  if [[ -n "${1:-}" ]]; then
    echo "\`$1\`"
  else
    echo "—"
  fi
}

# Extracts a GitHub source tarball (.tar.gz) over the current action directory.
# GitHub tarballs contain a single top-level directory (owner-repo-sha/); its
# contents replace action_dir so the runner picks up the compliant code.
replace_action_from_tarball() {
  local action_dir="$1" tmp_tar="$2" action_name="$3"
  local tmp_extract inner_dir

  echo "  replacing: $action_dir"

  tmp_extract=$(mktemp -d)
  if ! tar -xzf "$tmp_tar" -C "$tmp_extract" 2>/dev/null; then
    echo "::warning::[$action_name] Failed to extract downloaded tarball"
    rm -rf "$tmp_extract"
    return 1
  fi

  inner_dir=$(find "$tmp_extract" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -1)
  if [[ -z "$inner_dir" ]]; then
    echo "::warning::[$action_name] Unexpected tarball structure — no inner directory found"
    rm -rf "$tmp_extract"
    return 1
  fi

  find "$action_dir" -mindepth 1 -delete
  cp -r "$inner_dir/." "$action_dir/"

  rm -rf "$tmp_extract"
  echo "  replaced successfully"
}

# ── commit check (SHA) ───────────────────────────────────────────────────────

# A pinned SHA is already what the runner downloaded, so a passing check needs
# no replacement — we only need the server's yes/no verdict via a HEAD request.
commit_check() {
  local action_name="$1" owner="$2" repo="$3" sha="$4" parent="${5:-}"
  local short; short=$(short_sha "$sha")
  local parent_col; parent_col=$(parent_cell "$parent")

  echo "  type: SHA → HEAD /artifactory/api/vcs/downloadCommit"

  local hdr; hdr=$(mktemp)
  local status_code
  status_code=$(curl -s -o /dev/null -D "$hdr" -w "%{http_code}" -I \
    "${MOCK_SERVER_URL}/artifactory/api/vcs/downloadCommit/${REPO_KEY}/${owner}/${repo}/${sha}" \
    -H "X-GitHub-Token: $GITHUB_TOKEN" \
    -H "X-Immaturity-Days: $MIN_AGE_DAYS")

  local commit_date reason
  commit_date=$(header_value "$hdr" "X-Resolved-Date")
  reason=$(header_value "$hdr" "X-Compliance-Reason")
  rm -f "$hdr"

  case "$status_code" in
    200)
      echo "::notice::[$action_name@${short}…] approved"
      trow "| \`$action_name\` | \`${short}…\` | SHA | $parent_col | ✅ Approved | Pinned commit is compliant; no replacement needed |"
      detail ""
      detail "<details><summary><b><code>$action_name</code> @ <code>${short}…</code></b> — ✅ Approved</summary>"
      detail ""
      detail "| Field | Value |"
      detail "|-------|-------|"
      detail "| Type | SHA (pinned commit) |"
      detail "| Commit date | \`${commit_date:-unknown}\` |"
      detail "| Policy | Immaturity (min age ${MIN_AGE_DAYS}d) — **passed** |"
      [[ -n "$parent" ]] && detail "| Parent | \`$parent\` |"
      detail ""
      detail "</details>"
      ;;
    403)
      : "${reason:=policy rejected}"
      echo "::error::[$action_name@${short}…] REJECTED — $reason"
      trow "| \`$action_name\` | \`${short}…\` | SHA | $parent_col | ❌ Rejected | Version blocked due to policy violations |"
      detail ""
      detail "<details open><summary><b><code>$action_name</code> @ <code>${short}…</code></b> — ❌ Rejected</summary>"
      detail ""
      detail "| Field | Value |"
      detail "|-------|-------|"
      detail "| Type | SHA (pinned commit) |"
      detail "| Commit date | \`${commit_date:-unknown}\` |"
      detail "| Policy | Immaturity (min age ${MIN_AGE_DAYS}d) — **failed** |"
      detail "| Reason | $reason |"
      [[ -n "$parent" ]] && detail "| Parent | \`$parent\` |"
      detail ""
      detail "</details>"
      VIOLATIONS_FOUND=true
      ;;
    *)
      echo "::warning::[$action_name@${short}…] downloadCommit API returned HTTP $status_code"
      trow "| \`$action_name\` | \`${short}…\` | SHA | $parent_col | ⚠️ Error | downloadCommit API HTTP $status_code |"
      detail ""
      detail "<details><summary><b><code>$action_name</code> @ <code>${short}…</code></b> — ⚠️ Error</summary>"
      detail ""
      detail "downloadCommit API returned an unexpected HTTP **$status_code**."
      detail ""
      detail "</details>"
      ;;
  esac
}

# ── download check (tag or branch) ───────────────────────────────────────────

# Calls a download endpoint that resolves the ref, applies policy, and streams
# the tarball of the compliant version. The action performs no resolution of
# its own — it extracts whatever the server returns.
download_check() {
  local action_name="$1" owner="$2" repo="$3" ref="$4" \
        endpoint="$5" kind_label="$6" action_dir="$7" parent="${8:-}"
  local parent_col; parent_col=$(parent_cell "$parent")

  echo "  type: $kind_label → GET /artifactory/api/vcs/$endpoint"

  local tmp_tar hdr status_code
  tmp_tar=$(mktemp); hdr=$(mktemp)
  status_code=$(curl -s -o "$tmp_tar" -D "$hdr" -w "%{http_code}" \
    "${MOCK_SERVER_URL}/artifactory/api/vcs/${endpoint}/${REPO_KEY}/${owner}/${repo}/${ref}" \
    -H "X-GitHub-Token: $GITHUB_TOKEN" \
    -H "X-Immaturity-Days: $MIN_AGE_DAYS")

  local resolved resolved_date reason current_latest current_latest_date
  resolved=$(header_value "$hdr" "X-Resolved-Version")
  resolved_date=$(header_value "$hdr" "X-Resolved-Date")
  reason=$(header_value "$hdr" "X-Compliance-Reason")
  current_latest=$(header_value "$hdr" "X-Current-Latest")
  current_latest_date=$(header_value "$hdr" "X-Current-Latest-Date")
  rm -f "$hdr"

  case "$status_code" in
    200)
      replace_action_from_tarball "$action_dir" "$tmp_tar" "$action_name"

      local notes_col resolved_display latest_display
      if [[ "$endpoint" == "downloadBranch" ]]; then
        resolved_display="\`SHA:$(short_sha "$resolved")…\`"
        latest_display="\`SHA:$(short_sha "$current_latest")…\`"
        notes_col="Downloaded compliant commit ${resolved_display}"
      else
        resolved_display="\`$resolved\`"
        latest_display="\`$current_latest\`"
        notes_col="Downloaded compliant version ${resolved_display}"
      fi

      # When the compliant version isn't the latest available, surface the gap.
      local newer=false
      if [[ -n "$current_latest" && "$current_latest" != "$resolved" ]]; then
        newer=true
        notes_col="${notes_col}<br>Latest available is ${latest_display}"
      fi

      echo "::notice::[$action_name@$ref] approved — $notes_col"
      trow "| \`$action_name\` | \`$ref\` | $kind_label | $parent_col | ✅ Approved | ${notes_col} |"
      detail ""
      detail "<details><summary><b><code>$action_name</code> @ <code>$ref</code></b> ($kind_label) — ✅ Approved</summary>"
      detail ""
      if [[ "$newer" == "true" ]]; then
        detail "\`$ref\` resolved to compliant ${resolved_display} ($(fmt_date "$resolved_date")); its latest available is ${latest_display} ($(fmt_date "$current_latest_date"))."
      else
        detail "\`$ref\` resolved to compliant ${resolved_display} ($(fmt_date "$resolved_date"))."
      fi
      detail ""
      detail "| Field | Value |"
      detail "|-------|-------|"
      [[ -n "$current_latest" ]] && detail "| Latest available | ${latest_display} ($(fmt_date "$current_latest_date")) |"
      detail "| Resolved to (compliant) | ${resolved_display} ($(fmt_date "$resolved_date")) |"
      detail "| Policy | Immaturity (min age ${MIN_AGE_DAYS}d) — **passed** |"
      [[ -n "$parent" ]] && detail "| Parent | \`$parent\` |"
      detail ""
      detail "</details>"
      ;;
    403)
      : "${reason:=all resolved versions were released too recently}"
      echo "::error::[$action_name@$ref] REJECTED — $reason"
      trow "| \`$action_name\` | \`$ref\` | $kind_label | $parent_col | ❌ Rejected | No compliant version found for \`$ref\` |"
      detail ""
      detail "<details open><summary><b><code>$action_name</code> @ <code>$ref</code></b> ($kind_label) — ❌ Rejected</summary>"
      detail ""
      detail "> **No versions passed the immaturity policy (minimum age: ${MIN_AGE_DAYS} days).**"
      detail "> $reason"
      detail ">"
      if [[ "$endpoint" == "downloadBranch" ]]; then
        detail "> None of the recent commits on branch \`$ref\` are old enough."
        detail "> Consider pinning to a specific tag or SHA instead of a branch."
      else
        detail "> Consider pinning to an older release that has aged past the ${MIN_AGE_DAYS}-day threshold."
      fi
      detail ""
      detail "</details>"
      VIOLATIONS_FOUND=true
      ;;
    404)
      echo "::error::[$action_name@$ref] not found on server"
      trow "| \`$action_name\` | \`$ref\` | $kind_label | $parent_col | ❌ Error | \`$ref\` not found for this action |"
      detail ""
      detail "<details><summary><b><code>$action_name</code> @ <code>$ref</code></b> ($kind_label) — ❌ Error</summary>"
      detail ""
      detail "The server could not find \`$ref\` for \`$action_name\` (HTTP 404). Check the ref exists in the repository."
      detail ""
      detail "</details>"
      VIOLATIONS_FOUND=true
      ;;
    *)
      echo "::warning::[$action_name@$ref] $endpoint API returned HTTP $status_code"
      trow "| \`$action_name\` | \`$ref\` | $kind_label | $parent_col | ⚠️ Error | $endpoint API HTTP $status_code |"
      detail ""
      detail "<details><summary><b><code>$action_name</code> @ <code>$ref</code></b> ($kind_label) — ⚠️ Error</summary>"
      detail ""
      detail "$endpoint API returned HTTP **$status_code**. The server may be unreachable or the request was malformed."
      detail ""
      detail "</details>"
      ;;
  esac

  rm -f "$tmp_tar"
}

# ── per-action dispatcher ────────────────────────────────────────────────────

check_action() {
  local owner="$1" repo="$2" ref="$3" action_dir="$4" parent="${5:-}" display_name="${6:-}"
  local action_name="${display_name:-$owner/$repo}"

  echo ""
  echo "Checking: $action_name @ $ref"

  if is_sha "$ref"; then
    commit_check "$action_name" "$owner" "$repo" "$ref" "$parent"
  elif is_version_tag "$ref"; then
    local label
    if [[ "$ref" =~ \. ]]; then label="Semver"; else label="Floating"; fi
    download_check "$action_name" "$owner" "$repo" "$ref" "downloadTag" "$label" "$action_dir" "$parent"
  else
    download_check "$action_name" "$owner" "$repo" "$ref" "downloadBranch" "Branch" "$action_dir" "$parent"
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

# Search ALL downloaded action.yml files for "uses: dep_owner/dep_repo[/@]..."
# Handles subdirectory refs (e.g. actions/cache/restore@SHA) and transitive
# deps of transitive deps (not just children of direct actions).
#
# Outputs two lines on a match:
#   line 1: parent "owner/repo@ref"
#   line 2: actual full ref used by the parent, including any subpath
#            e.g. "actions/cache/restore@9255dc7a..."
# Outputs nothing when no parent is found.
find_parent_and_ref() {
  local dep_owner="$1" dep_repo="$2"

  local dep_dir_prefix="${ACTIONS_DIR}/${dep_owner}/${dep_repo}/"

  while IFS= read -r yml_file; do
    # Skip the action's own directory — it can't be its own parent.
    [[ "$yml_file" == "${dep_dir_prefix}"* ]] && continue

    local matched_line
    # [/@] matches both direct use (owner/repo@ref) and subpath use (owner/repo/sub@ref)
    matched_line=$(grep -E "uses:[[:space:]]+['\"]?${dep_owner}/${dep_repo}[/@]" \
                     "$yml_file" 2>/dev/null | head -1)
    [[ -z "$matched_line" ]] && continue

    # Extract the full action ref from the uses: line (may include subdirectory)
    local actual_ref
    actual_ref=$(echo "$matched_line" | sed "s/.*uses:[[:space:]]*//" | tr -d "'\"" | tr -d ' ')

    # Derive parent owner/repo@ref from the yml file path:
    #   ACTIONS_DIR/owner/repo/ref[/subpath]/action.yml
    local rel yml_owner yml_rest yml_repo yml_ref
    rel="${yml_file#"${ACTIONS_DIR}"/}"
    yml_owner="${rel%%/*}"
    yml_rest="${rel#*/}"
    yml_repo="${yml_rest%%/*}"
    yml_rest="${yml_rest#*/}"
    yml_ref="${yml_rest%%/*}"

    echo "${yml_owner}/${yml_repo}@${yml_ref}"
    echo "$actual_ref"
    return
  done < <(find "$ACTIONS_DIR" \( -name "action.yml" -o -name "action.yaml" \) -type f 2>/dev/null | sort)
}

# ── main ─────────────────────────────────────────────────────────────────────

if [[ ! -d "$ACTIONS_DIR" ]]; then
  echo "::warning::Actions directory not found at $ACTIONS_DIR — nothing to check"
  echo "violations_found=false" >> "$GITHUB_OUTPUT"
  {
    echo "## 🔍 Action Curation Report"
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

  # Allowlisted actions short-circuit here — ahead of both the parent lookup
  # (a find + grep across every downloaded action.yml) and the server round
  # trip. Placing the check before the lookup is the point: it is what makes an
  # allowlist entry actually cheap rather than merely quiet.
  if is_allowlisted "$owner" "$repo" "$ref"; then
    echo "Skipping allowlisted: $owner/$repo@$ref"
    ALLOWLISTED_COUNT=$((ALLOWLISTED_COUNT + 1))
    if is_sha "$ref"; then ref_display="$(short_sha "$ref")…"; else ref_display="$ref"; fi
    trow "| \`$owner/$repo\` | \`$ref_display\` | — | — | ⏭️ Allowlisted | Trusted by \`allowlist\` input; not checked against the server |"
    continue
  fi

  # Detect transitive dependencies, find their parent, and resolve the actual
  # action path (which may include a subdirectory, e.g. actions/cache/restore).
  parent=""
  display_name="$owner/$repo"
  if [[ -n "$DIRECT_ACTIONS" ]] && ! is_direct_action "$owner" "$repo" "$ref"; then
    parent_info="$(find_parent_and_ref "$owner" "$repo")"
    parent_ref="$(echo "$parent_info" | sed -n '1p')"
    actual_action_ref="$(echo "$parent_info" | sed -n '2p')"

    if [[ -n "$parent_ref" ]]; then
      # Parent column shows owner/repo (without @ref), matching the report mockup.
      parent="${parent_ref%%@*}"
      # If the parent used a subdirectory ref (e.g. actions/cache/restore@SHA),
      # show the full path instead of just the repo name.
      actual_action_path="${actual_action_ref%@*}"
      if [[ "$actual_action_path" == "$owner/$repo/"* ]]; then
        display_name="$actual_action_path"
      fi
    else
      parent="(unknown)"
    fi
    echo "  [transitive] ${display_name}@$ref — parent: ${parent}"
  fi

  check_action "$owner" "$repo" "$ref" "$action_dir" "$parent" "$display_name"
  CHECKED_COUNT=$((CHECKED_COUNT + 1))

done < <(find "$ACTIONS_DIR" -mindepth 3 -maxdepth 3 -type d 2>/dev/null | sort)

ELAPSED=$(( $(date +%s) - START_TS ))

echo ""

# ── write GITHUB_STEP_SUMMARY ────────────────────────────────────────────────

overall_icon="✅"
overall_label="All actions approved"
if [[ "$VIOLATIONS_FOUND" == "true" ]]; then
  overall_icon="❌"
  overall_label="Policy violations detected"
fi

{
  echo "## ${overall_icon} Action Curation Report"
  echo ""
  echo "| Setting | Value |"
  echo "|---------|-------|"
  echo "| Policy | Immaturity — minimum age **${MIN_AGE_DAYS} days** |"
  echo "| Server | \`${MOCK_SERVER_URL}\` |"
  echo "| Workflow run | [#${GITHUB_RUN_NUMBER}](${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}) |"
  # Runner time is billed per minute on hosted runners, so the report states what
  # this step cost and how much the allowlist saved.
  echo "| Cost | **${ELAPSED}s** of runner time — ${CHECKED_COUNT} action(s) checked, ${ALLOWLISTED_COUNT} allowlisted |"
  echo ""
  echo "### At a Glance"
  echo ""
  echo "| Action | Version | Type | Parent | Status | Notes |"
  echo "|--------|---------|------|--------|--------|-------|"
  cat "$SUMMARY_TABLE"
  echo ""
  echo "### Details"
  echo ""
  cat "$SUMMARY_DETAIL"
  echo ""
  echo "> **Why do I see more actions?**"
  echo ">"
  echo "> Third-party actions can internally reference other actions in their \`action.yml\`. GitHub downloads these into \`_work/_actions/\` even though they are not visible in your workflow YAML."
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
