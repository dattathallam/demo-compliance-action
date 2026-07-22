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
#     (Action | Version | Type | Parent | Status | Notes)
#   - Per-action detail sections showing resolved versions and rejection reasons
#   - For floating / semver / branch refs, Notes show the downloaded compliant
#     SHA and, when different, the SHA currently at HEAD.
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

resolve_action_ref_sha() {
  local action_name="$1" ref="$2"
  if is_sha "$ref"; then
    echo "$ref"
    return
  fi

  local owner="${action_name%%/*}"
  local repo_path="${action_name#*/}"
  local repo="${repo_path%%/*}"
  GH_TOKEN="$GITHUB_TOKEN" gh api "repos/$owner/$repo/commits/$ref" --jq '.sha'
}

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

# Parent column cell: action name or em-dash when top-level.
parent_cell() {
  if [[ -n "${1:-}" ]]; then
    echo "\`$1\`"
  else
    echo "—"
  fi
}

curation_check() {
  local action_name="$1" owner="$2" repo="$3" sha="$4" action_dir="$5" parent="${6:-}"
  local short; short=$(short_sha "$sha")
  local parent_col; parent_col=$(parent_cell "$parent")

  echo "  type: SHA → POST /api/curation"

  # Fetch commit metadata so we can supply releaseDate to the curation API.
  local release_date
  if ! release_date=$(GH_TOKEN="$GITHUB_TOKEN" gh api \
      "repos/$owner/$repo/commits/$sha" \
      --jq '.commit.committer.date' 2>/dev/null); then
    echo "::error::[$action_name] Could not fetch commit info for $short…"
    trow "| \`$action_name\` | \`${short}…\` | SHA | $parent_col | ❌ Error | Could not fetch commit metadata |"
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
      trow "| \`$action_name\` | \`${short}…\` | SHA | $parent_col | ✅ Approved | Compliant action. All policies satisfied |"
      detail ""
      detail "<details><summary><b><code>$action_name</code> @ <code>${short}…</code></b> — ✅ Approved</summary>"
      detail ""
      detail "| Field | Value |"
      detail "|-------|-------|"
      detail "| Type | SHA (pinned commit) |"
      detail "| Commit date | \`$release_date\` |"
      detail "| Policy | Immaturity (min age ${MIN_AGE_DAYS}d) — **passed** |"
      [[ -n "$parent" ]] && detail "| Parent | \`$parent\` |"
      detail ""
      detail "</details>"
      ;;
    403)
      local reason
      reason=$(jq -r '.reason // "policy rejected"' "$tmp_body" 2>/dev/null || echo "policy rejected")
      echo "::error::[$action_name@${short}…] REJECTED — $reason"
      trow "| \`$action_name\` | \`${short}…\` | SHA | $parent_col | ❌ Rejected | Version blocked due to policy violations |"
      detail ""
      detail "<details open><summary><b><code>$action_name</code> @ <code>${short}…</code></b> — ❌ Rejected</summary>"
      detail ""
      detail "| Field | Value |"
      detail "|-------|-------|"
      detail "| Type | SHA (pinned commit) |"
      detail "| Commit date | \`$release_date\` |"
      detail "| Policy | Immaturity (min age ${MIN_AGE_DAYS}d) — **failed** |"
      detail "| Reason | $reason |"
      [[ -n "$parent" ]] && detail "| Parent | \`$parent\` |"
      detail ""
      detail "</details>"
      VIOLATIONS_FOUND=true
      ;;
    *)
      echo "::warning::[$action_name@${short}…] curation API returned HTTP $status_code"
      trow "| \`$action_name\` | \`${short}…\` | SHA | $parent_col | ⚠️ Error | Curation API HTTP $status_code |"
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
  local action_name="$1" ref="$2" kind="$3" action_dir="$4" parent="${5:-}"
  local parent_col; parent_col=$(parent_cell "$parent")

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

  local kind_label
  if [[ "$kind" == "tag" ]] && [[ "$ref" =~ \. ]]; then
    kind_label="Semver"
  elif [[ "$kind" == "tag" ]]; then
    kind_label="Floating"
  else
    kind_label="Branch"
  fi

  if [[ "$status_code" != "200" ]]; then
    echo "::error::[$action_name@$ref] versions API returned HTTP $status_code"
    trow "| \`$action_name\` | \`$ref\` | $kind_label | $parent_col | ❌ Error | Versions API HTTP $status_code |"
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

  if [[ "$count" -eq 0 ]]; then
    echo "::error::[$action_name@$ref] REJECTED — no policy-compliant versions found"
    trow "| \`$action_name\` | \`$ref\` | $kind_label | $parent_col | ❌ Rejected | No compliant version found for \`$ref\` |"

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
  local downloaded_sha head_sha
  if [[ "$kind" == "branch" ]]; then
    downloaded_sha="$latest_version"
    head_sha="$current_version"
  else
    # Floating / Semver tags return tag names — resolve to commit SHAs for notes.
    downloaded_sha=$(resolve_action_ref_sha "$action_name" "$latest_version")
    head_sha=$(resolve_action_ref_sha "$action_name" "$current_version")
  fi

  if [[ "$downloaded_sha" == "$head_sha" ]]; then
    notes_col="Downloaded the action version \`SHA:$(short_sha "$downloaded_sha")…\`"
  else
    notes_col="Downloaded the action version \`SHA:$(short_sha "$downloaded_sha")…\`<br>The HEAD version is \`SHA:$(short_sha "$head_sha")…\`"
  fi

  if [[ "$kind" == "tag" && ! "$ref" =~ \. ]]; then
    resolved_label="Floating tag \`$ref\` resolved to compliant \`$latest_version\` ($(fmt_date "$latest_date")); its latest release is \`$current_version\` ($(fmt_date "$current_date"))."
  elif [[ "$kind" == "tag" ]]; then
    resolved_label="Semver tag \`$ref\` resolved to compliant \`$latest_version\` ($(fmt_date "$latest_date")); its latest release is \`$current_version\` ($(fmt_date "$current_date"))."
  else
    resolved_label="Branch \`$ref\` resolved to compliant commit \`$latest_version\` ($(fmt_date "$latest_date")); its latest commit is \`$current_version\` ($(fmt_date "$current_date"))."
  fi

  replace_action "$action_dir" "$latest_url" "$action_name"
  echo "::notice::[$action_name@$ref] approved — $notes_col"
  trow "| \`$action_name\` | \`$ref\` | $kind_label | $parent_col | ✅ Approved | ${notes_col} |"

  detail ""
  detail "<details><summary><b><code>$action_name</code> @ <code>$ref</code></b> ($kind_label) — ✅ Approved</summary>"
  detail ""
  detail "$resolved_label"
  detail ""
  detail "| Field | Value |"
  detail "|-------|-------|"
  detail "| Latest | \`$current_version\` ($(fmt_date "$current_date")) |"
  detail "| Resolved to (compliant) | \`$latest_version\` ($(fmt_date "$latest_date")) |"
  detail "| Policy | Immaturity (min age ${MIN_AGE_DAYS}d) — **passed** |"
  [[ -n "$parent" ]] && detail "| Parent | \`$parent\` |"
  detail ""
  detail "</details>"
}

# ── per-action dispatcher ────────────────────────────────────────────────────

check_action() {
  local owner="$1" repo="$2" ref="$3" action_dir="$4" parent="${5:-}" display_name="${6:-}"
  local action_name="${display_name:-$owner/$repo}"

  echo ""
  echo "Checking: $action_name @ $ref"

  if is_sha "$ref"; then
    curation_check "$action_name" "$owner" "$repo" "$ref" "$action_dir" "$parent"
  elif is_version_tag "$ref"; then
    versions_check "$action_name" "$ref" "tag" "$action_dir" "$parent"
  else
    versions_check "$action_name" "$ref" "branch" "$action_dir" "$parent"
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
  echo "## ${overall_icon} Action Curation Report"
  echo ""
  echo "| Setting | Value |"
  echo "|---------|-------|"
  echo "| Policy | Immaturity — minimum age **${MIN_AGE_DAYS} days** |"
  echo "| Server | \`${MOCK_SERVER_URL}\` |"
  echo "| Workflow run | [#${GITHUB_RUN_NUMBER}](${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}) |"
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
