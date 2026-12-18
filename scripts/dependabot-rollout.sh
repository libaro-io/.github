#!/usr/bin/env bash

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/dependabot-rollout.sh [--repo NAME]... [--all] [--apply] [--settings]

Brings the Dependabot setup of libaro-io sites in line with templates/dependabot:
  .github/dependabot.yml            the template, without the ecosystems the site
                                    does not use, plus the site's own ignore entries
  .github/workflows/dependabot.yml  the caller of the shared workflow, when the
                                    site has none yet

Without --apply it only reports what it would do.

  --repo NAME   only this repository; repeat it for more
  --all         every repository; needed with --apply when no --repo is given
  --apply       commit the files straight to develop and push
  --settings    with --apply, also make develop the default branch and turn on
                alerts, security updates and deleting head branches
EOF
}

ORG=libaro-io
SHARED_WORKFLOW="libaro-io/.github/.github/workflows/dependabot.yml"
here=$(cd "$(dirname "$0")" && pwd)
templates="$here/../templates/dependabot"
render="$here/render-dependabot-config.rb"

apply=false
settings=false
all=false
repos=()

while [ $# -gt 0 ]; do
  case "$1" in
    --repo) repos+=("$2"); shift 2 ;;
    --all) all=true; shift ;;
    --apply) apply=true; shift ;;
    --settings) settings=true; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 1 ;;
  esac
done

if $apply && ! $all && [ ${#repos[@]} -eq 0 ]; then
  echo "--apply needs --repo NAME or --all" >&2
  exit 1
fi
if $settings && ! $apply; then
  echo "--settings only works with --apply" >&2
  exit 1
fi
if [ ${#repos[@]} -eq 0 ]; then
  while IFS= read -r name; do repos+=("$name"); done < <(gh repo list "$ORG" --no-archived --limit 1000 --json name --jq '.[].name' | sort)
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

join() {
  local separator=$1 first=$2
  shift 2
  printf '%s' "$first" "${@/#/$separator}"
}

raw() {
  gh api "repos/$ORG/$1/contents/$2?ref=develop" -H "Accept: application/vnd.github.raw" 2>/dev/null
}

exists() {
  gh api "repos/$ORG/$1/contents/$2?ref=develop" --silent 2>/dev/null
}

caller_state() {
  local repo=$1 file content state=missing
  for file in $(gh api "repos/$ORG/$repo/contents/.github/workflows?ref=develop" --jq '.[].path' 2>/dev/null || true); do
    content=$(raw "$repo" "$file" || true)
    if grep -q "$SHARED_WORKFLOW" <<< "$content"; then echo present; return; fi
    [ "$file" = .github/workflows/dependabot.yml ] && state=taken
    [ "$state" = missing ] && grep -q 'pull_request' <<< "$content" && state=ci
  done
  echo "$state"
}

settings_to_change() {
  local repo=$1
  gh api "repos/$ORG/$repo" --jq 'if .default_branch != "develop" then "default branch \(.default_branch) -> develop" else empty end, if .delete_branch_on_merge then empty else "delete head branches" end'
  gh api "repos/$ORG/$repo/vulnerability-alerts" --silent 2>/dev/null || echo "alerts"
  [ "$(gh api "repos/$ORG/$repo/automated-security-fixes" --jq .enabled 2>/dev/null)" = true ] || echo "security updates"
}

apply_settings() {
  local repo=$1
  gh api -X PATCH "repos/$ORG/$repo" -f default_branch=develop -F delete_branch_on_merge=true --silent
  gh api -X PUT "repos/$ORG/$repo/vulnerability-alerts" --silent
  gh api -X PUT "repos/$ORG/$repo/automated-security-fixes" --silent
}

commit_files() {
  local repo=$1 config=$2 caller=$3 message=$4 dir="$work/$repo"
  gh repo clone "$ORG/$repo" "$dir" -- --quiet --depth 1 --branch develop
  mkdir -p "$dir/.github/workflows"
  [ -n "$config" ] && cp "$config" "$dir/.github/dependabot.yml"
  [ -n "$caller" ] && cp "$caller" "$dir/.github/workflows/dependabot.yml"
  git -C "$dir" add .github
  git -C "$dir" commit --quiet -m "$message"
  git -C "$dir" push --quiet origin develop
}

process() {
  local repo=$1 ecosystems="" existing="$work/$repo.existing" config="$work/$repo.config" caller="" reason
  local actions=() changes=()

  if ! gh api "repos/$ORG/$repo/branches/develop" --silent 2>/dev/null; then
    echo "$repo: skip, no develop branch (create it and make it the default branch first)"
    return
  fi
  exists "$repo" composer.json && ecosystems=composer
  exists "$repo" package.json && ecosystems="${ecosystems:+$ecosystems,}npm"
  if [ -z "$ecosystems" ]; then
    echo "$repo: skip, not a site (no composer.json or package.json)"
    return
  fi

  raw "$repo" .github/dependabot.yml > "$existing" || rm -f "$existing"
  if ! reason=$(ruby "$render" "$templates/dependabot.yml" "$existing" "$ecosystems" 2>&1 > "$config"); then
    echo "$repo: manual, dependabot.yml $reason"
    return
  fi

  if [ ! -f "$existing" ]; then
    actions+=("add dependabot.yml ($ecosystems)")
  elif ! diff -q "$existing" "$config" > /dev/null; then
    actions+=("update dependabot.yml ($( (diff "$existing" "$config" || true) | grep -c '^[<>]') lines)")
  else
    config=""
  fi

  case "$(caller_state "$repo")" in
    taken) echo "$repo: manual, .github/workflows/dependabot.yml exists but does not call the shared workflow"; return ;;
    ci) echo "$repo: manual, has CI on pull requests; set it up with the dependabot-setup skill, which adds the job to that CI"; return ;;
    missing)
      caller="$templates/caller.yml"
      actions+=("add workflows/dependabot.yml")
      ;;
  esac

  while IFS= read -r change; do [ -n "$change" ] && changes+=("$change"); done < <(settings_to_change "$repo")

  if [ ${#actions[@]} -eq 0 ] && [ ${#changes[@]} -eq 0 ]; then
    echo "$repo: up to date"
    return
  fi

  local line="$repo:"
  [ ${#actions[@]} -gt 0 ] && line="$line $(join "; " "${actions[@]}")"
  [ ${#changes[@]} -gt 0 ] && line="$line [settings: $(join ", " "${changes[@]}")]"
  echo "$line"

  $apply || return 0

  if $settings && [ ${#changes[@]} -gt 0 ]; then
    apply_settings "$repo"
    echo "  settings applied"
  fi
  if [ -n "$config" ] || [ -n "$caller" ]; then
    local message="Update the Dependabot config to the Libaro template"
    [ -f "$existing" ] || message="Add Dependabot updates merged automatically into develop"
    [ -z "$config" ] && message="Add the workflow that merges Dependabot updates into develop"
    commit_files "$repo" "$config" "$caller" "$message"
    echo "  pushed to develop: $message"
  fi
}

for repo in "${repos[@]}"; do
  process "$repo"
done
