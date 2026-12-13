#!/usr/bin/env bash
# dev-main = upstream main + every open non-draft PR by AUTHOR + the local branches in include.txt,
# rebuilt from scratch on each run.
#
#   dev-main.sh status    what is in dev-main and what is out of date
#   dev-main.sh build     rebuild dev-main-next in the build worktree; rerun after resolving a conflict
#   dev-main.sh publish   force-push to the fork and start the Docker build
#   dev-main.sh deploy    move the run worktree to the new state (servers must be stopped)
#   dev-main.sh update    build, publish, deploy
set -euo pipefail

AUTHOR=Pfannkuchensack
UPSTREAM_REPO=invoke-ai/InvokeAI
DOCKER_REPO=Pfannkuchensack/invokeai-docker-build
DOCKER_VARIANTS=cuda,rocm
BUILD=/d/Entwicklung/InvokeAI-devmain-build
RUN=/d/Entwicklung/InvokeAI-devmain
PORTS='9090|9091'
MIGRATIONS=invokeai/app/services/shared/sqlite_migrator/migrations
GENERATED=(invokeai/frontend/api/openapi.json invokeai/frontend/api/schema.ts)
EXCLUDE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/exclude.txt"
INCLUDE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/include.txt"

# The uv index proxy is often offline; everything needed is cached then.
curl -s -m 3 -o /dev/null http://cm3588:3141/ || export UV_OFFLINE=1

die() { echo "ERROR: $*" >&2; exit 1; }
g() { git -C "$BUILD" "$@"; }
# The clone sets rerere.enabled=false: the rr-cache directory alone would switch rerere on in every worktree
# and replay these resolutions there.
rr() { g -c rerere.enabled=true -c rerere.autoupdate=true "$@"; }

# Prints "number<TAB>title" of the PRs that belong into dev-main, oldest first, and fetches their heads.
select_prs() {
  local excluded prs refspecs
  excluded=$(sed 's/#.*//' "$EXCLUDE" | tr -d ' \r' | grep . || true)
  prs=$(gh pr list -R "$UPSTREAM_REPO" --author "$AUTHOR" --state open --limit 200 --json number,title,isDraft \
    --jq '.[] | select(.isDraft | not) | "\(.number)\t\(.title)"' | tr -d '\r' | sort -n)
  [ -z "$excluded" ] || prs=$(echo "$prs" | grep -vE "^($(echo "$excluded" | paste -sd'|'))"$'\t' || true)
  refspecs=$(echo "$prs" | cut -f1 | sed 's|.*|+refs/pull/&/head:refs/dev-main/pr/&|')
  # shellcheck disable=SC2086
  g fetch -q upstream +refs/heads/main:refs/remotes/upstream/main $refspecs
  echo "$prs"
}

# Local branches of the InvokeAI clone that have no PR yet, one per line, merged after the PRs.
select_branches() {
  [ -f "$INCLUDE" ] || return 0
  local branch branches
  branches=$(sed 's/#.*//' "$INCLUDE" | tr -d ' \r' | grep . || true)
  for branch in $branches; do
    g rev-parse -q --verify "refs/heads/$branch" >/dev/null || die "include.txt names $branch, which is not a local branch"
    echo "$branch"
  done
}

touches_migrations() {
  local ref=$1
  [ -n "$(g diff --name-only --diff-filter=A "$(g merge-base upstream/main "$ref")" "$ref" -- "$MIGRATIONS/migration_*")" ]
}

# A resolved conflict from the previous run: teach rerere the resolution, then start over.
record_resolution() {
  g rev-parse -q --verify MERGE_HEAD >/dev/null || return 0
  [ -z "$(g diff --name-only --diff-filter=U)" ] || die "unresolved files in $BUILD: $(g diff --name-only --diff-filter=U | tr '\n' ' ')"
  rr rerere
  g reset -q --merge
}

# merge_ref <ref> <label>, label being "#123 title" for a PR or "branch name" for a local branch.
merge_ref() {
  local ref=$1 label=$2 unresolved
  rr merge -q --no-ff --no-edit -m "merge: $label" "$ref" && return 0
  g rev-parse -q --verify MERGE_HEAD >/dev/null || die "merge of $label failed without a conflict"
  for file in "${GENERATED[@]}"; do
    if [ -n "$(g ls-files -u -- "$file")" ]; then
      g checkout -q --ours -- "$file"
      g add -- "$file"
    fi
  done
  unresolved=$(g diff --name-only --diff-filter=U)
  if [ -n "$unresolved" ]; then
    echo "CONFLICT in $label:" >&2
    echo "$unresolved" | sed 's/^/  /' >&2
    die "resolve and stage these in $BUILD (no commit), then run build again"
  fi
  rr commit -q --no-edit
  echo "  merged $label after resolving conflicts (generated files, or a recorded resolution)"
}

regenerate_contracts() {
  (
    # The schema imports every invocation, so it needs the dependencies of the code being built: a PR can bump one
    # (diffusers for a new model family) that the run worktree's venv gets only at deploy. The build worktree keeps
    # its own venv, synced to its lockfile and linked from the uv cache.
    cd "$BUILD"
    uv sync --locked --extra cuda --quiet
    cd invokeai/frontend/api
    pnpm install --frozen-lockfile --silent
    "$BUILD/.venv/Scripts/python.exe" ../../../scripts/generate_openapi_schema.py > openapi.json
    pnpm format:openapi >/dev/null
    pnpm typegen < openapi.json >/dev/null
  )
  g add -- "${GENERATED[@]}"
  g diff --cached --quiet || g commit -q -m "chore(api): regenerate contracts for the merged PRs"
}

build() {
  record_resolution
  local prs branches number title branch skipped=""
  prs=$(select_prs)
  branches=$(select_branches)
  g reset -q --hard upstream/main
  while IFS=$'\t' read -r number title; do
    [ -n "$number" ] || continue
    if touches_migrations "refs/dev-main/pr/$number"; then
      skipped+="  #$number $title"$'\n'
      continue
    fi
    echo "merging #$number $title"
    merge_ref "refs/dev-main/pr/$number" "#$number $title"
  done <<< "$prs"
  while read -r branch; do
    [ -n "$branch" ] || continue
    if touches_migrations "refs/heads/$branch"; then
      skipped+="  branch $branch"$'\n'
      continue
    fi
    echo "merging branch $branch"
    merge_ref "refs/heads/$branch" "branch $branch"
  done <<< "$branches"
  regenerate_contracts
  echo "linting the frontend"
  (cd "$BUILD/invokeai/frontend/webv2" && pnpm install --frozen-lockfile --silent && pnpm lint)
  echo "built dev-main-next at $(g rev-parse --short HEAD) on upstream/main $(g rev-parse --short upstream/main)"
  [ -z "$skipped" ] || printf 'SKIPPED, adds a DB migration the dev databases must not get before main does:\n%s' "$skipped"
}

publish() {
  local old
  old=$(g ls-remote origin refs/heads/dev-main | cut -f1)
  if [ -n "$old" ]; then
    g fetch -q origin +refs/heads/dev-main:refs/remotes/origin/dev-main
    if g diff --quiet "$old" dev-main-next; then
      echo "dev-main is already up to date, nothing to publish"
      return 0
    fi
  fi
  g push -q --force-with-lease="refs/heads/dev-main:$old" origin dev-main-next:refs/heads/dev-main
  gh workflow run docker.yml -R "$DOCKER_REPO" -f ref=dev-main -f variants="$DOCKER_VARIANTS"
  echo "pushed dev-main, Docker build started for $DOCKER_VARIANTS"
}

deploy() {
  if netstat -ano | grep -E ":($PORTS) .*LISTENING" >/dev/null; then
    die "a dev instance is running: stop it, then run deploy"
  fi
  [ -z "$(git -C "$RUN" status --porcelain)" ] || die "$RUN has local changes"
  git -C "$RUN" reset -q --hard dev-main-next
  (
    cd "$RUN"
    uv sync --locked --extra cuda
    UV_PROJECT_ENVIRONMENT=.venv-rocm uv sync --locked --extra rocm
    cd invokeai/frontend/webv2
    pnpm install --frozen-lockfile --silent
    pnpm exec vite build >/dev/null
  )
  echo "deployed $(git -C "$RUN" rev-parse --short HEAD) to $RUN"
}

status() {
  local prs number title head state
  prs=$(select_prs)
  head=$(g rev-parse dev-main-next)
  echo "dev-main-next $(g rev-parse --short "$head"), $(g rev-list --count "$head..upstream/main") commits behind upstream/main"
  echo "run worktree  $(git -C "$RUN" rev-parse --short HEAD)$([ "$(git -C "$RUN" rev-parse HEAD)" = "$head" ] && echo ' (current)' || echo ' (behind dev-main-next)')"
  echo "fork dev-main $(g ls-remote origin refs/heads/dev-main | cut -c1-10)"
  while IFS=$'\t' read -r number title; do
    [ -n "$number" ] || continue
    if touches_migrations "refs/dev-main/pr/$number"; then state=skipped-migration
    elif g merge-base --is-ancestor "refs/dev-main/pr/$number" "$head"; then state=current
    else state=outdated
    fi
    printf '%-18s #%s %s\n' "$state" "$number" "$title"
  done <<< "$prs"
  while read -r branch; do
    [ -n "$branch" ] || continue
    if touches_migrations "refs/heads/$branch"; then state=skipped-migration
    elif g merge-base --is-ancestor "refs/heads/$branch" "$head"; then state=current
    else state=outdated
    fi
    printf '%-18s branch %s\n' "$state" "$branch"
  done <<< "$(select_branches)"
}

case "${1:-}" in
  status) status ;;
  build) build ;;
  publish) publish ;;
  deploy) deploy ;;
  update) build; publish; deploy ;;
  *) sed -n '2,8p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
