#!/usr/bin/env bash
# Move this repo's submodule pointers to the head of each submodule's branch (.gitmodules
# `branch`, default main) on the branch auto/bump, and keep one pull request open for it with
# auto-merge on. Run by .github/workflows/bump.yml with a GitHub App token; the deploy host
# deploys main once CI is green (scripts/cd.sh).
#
#   - Only forward: a pointer moves only when the new head descends from the current pointer.
#     To hold a submodule back on purpose, set the repository variable CD_BUMP to off first.
#   - auto/bump is rebuilt on top of main every run, so it never conflicts; it is pushed only
#     when its content would change, so an unchanged red PR does not rerun CI every 10 minutes.
#   - Nothing left to move: the open PR is closed and the branch deleted.
#
# Env: GH_TOKEN (the App token), BASE (main), DRY_RUN (true: print, change nothing),
# AUTO_MERGE (true), BUMP_ASSIGNEE (a login to assign and mention when CI fails), GIT_NAME,
# GIT_EMAIL (the commit author).
set -euo pipefail
shopt -s inherit_errexit

BRANCH=auto/bump
BASE="${BASE:-main}"

say() { printf '[bump] %s\n' "$*" >&2; }
label() {
  case "$1" in CourseLangChain) echo backend ;; CourseLangChain-frontend) echo frontend ;; *) echo "$1" ;; esac
}
slug_of() {   # https://github.com/OWNER/REPO(.git) -> OWNER/REPO
  [[ "$1" =~ github\.com[:/]([^/]+/[^/]+)$ ]] || return 1
  echo "${BASH_REMATCH[1]%.git}"
}

# moves -> "PATH OLD NEW SLUG" for every submodule whose branch head is ahead of the pointer
moves() {
  local key path name url slug branch cur head status
  git config -f .gitmodules --get-regexp '^submodule\..*\.path$' | while read -r key path; do
    name="${key#submodule.}"; name="${name%.path}"
    url="$(git config -f .gitmodules "submodule.$name.url")"
    branch="$(git config -f .gitmodules "submodule.$name.branch" || echo main)"
    slug="$(slug_of "$url")" || { say "$path: $url is not on GitHub; skipped"; continue; }
    cur="$(git rev-parse "HEAD:$path")"
    head="$(gh api "repos/$slug/commits/$branch" --jq .sha)"
    [[ "$head" != "$cur" ]] || continue
    status="$(gh api "repos/$slug/compare/$cur...$head" --jq .status)"
    if [[ "$status" != ahead ]]; then
      say "$path: $branch (${head:0:7}) is $status of the pointer ${cur:0:7}, not ahead; left alone"
      continue
    fi
    echo "$path $cur $head $slug"
  done
}

# commit_moves MOVES: one commit on top of main; prints the title
commit_moves() {
  local path old new slug parts=() body=""
  while read -r path old new slug; do
    git update-index --cacheinfo "160000,$new,$path"
    parts+=("$(label "$path") to ${new:0:7}")
    body+="- $(label "$path"): https://github.com/$slug/compare/${old:0:12}...${new:0:12}"$'\n'
  done <<<"$1"
  local title="chore: bump ${parts[0]}"
  [[ ${#parts[@]} -lt 2 ]] || title+=" and ${parts[1]}"
  git -c user.name="${GIT_NAME:-bump}" -c user.email="${GIT_EMAIL:-bump@users.noreply.github.com}" \
    commit -q -m "$title" -m "$body" -m "Opened by .github/workflows/bump.yml; merged by auto-merge once CI is green."
  echo "$title"
}

# same_as_remote: auto/bump already holds exactly this commit's tree on top of the same main
same_as_remote() {
  git fetch -q origin "$BRANCH" 2>/dev/null || return 1
  [[ "$(git rev-parse FETCH_HEAD^)" == "$(git rev-parse "origin/$BASE")" &&
     "$(git rev-parse 'FETCH_HEAD^{tree}')" == "$(git rev-parse 'HEAD^{tree}')" ]]
}

open_pr() { gh pr list --head "$BRANCH" --base "$BASE" --state open --json number --jq '.[0].number // empty'; }

# mention_failure PR: once per head commit, tell BUMP_ASSIGNEE that the required checks failed
mention_failure() {
  local pr="$1" sha marker rc=0
  [[ -n "${BUMP_ASSIGNEE:-}" ]] || return 0
  gh pr checks "$pr" --required >/dev/null 2>&1 || rc=$?
  [[ $rc == 1 ]] || return 0
  sha="$(git rev-parse FETCH_HEAD)"; marker="<!-- bump-ci-failed:$sha -->"
  if gh pr view "$pr" --json comments --jq '.comments[].body' | grep -qF "$marker"; then return 0; fi
  gh pr comment "$pr" --body "@$BUMP_ASSIGNEE 必要的 CI 沒過，這個 PR 不會自動合併。常見原因：後端改了 contract.yaml，data.lock 要一起換（開一個同時改 data.lock 與指標的 PR）。
$marker"
}

main() {
  local mv title pr body
  git fetch -q origin "$BASE"
  git checkout -q --detach "origin/$BASE"
  mv="$(moves)"
  pr="$(open_pr)"
  if [[ -z "$mv" ]]; then
    say "main already points at every submodule head"
    if [[ -n "$pr" && "${DRY_RUN:-false}" != true ]]; then
      gh pr close "$pr" --delete-branch --comment "main 已經指到兩個 submodule 的最新 commit，不需要這個 PR 了。"
    fi
    return 0
  fi
  title="$(commit_moves "$mv")"
  body="$(git log -1 --format=%b)"
  say "$title"
  if [[ "${DRY_RUN:-false}" == true ]]; then say "dry run: nothing pushed"; printf '%s\n' "$body" >&2; return 0; fi
  if same_as_remote; then
    say "$BRANCH already has these pointers; not pushed"
    [[ -z "$pr" ]] || mention_failure "$pr"
  else
    git push -q --force origin "HEAD:refs/heads/$BRANCH"
  fi
  if [[ -z "$pr" ]]; then
    gh pr create --base "$BASE" --head "$BRANCH" --title "$title" --body "$body" >/dev/null
    pr="$(open_pr)"
  else
    gh pr edit "$pr" --title "$title" --body "$body" >/dev/null
  fi
  [[ -z "${BUMP_ASSIGNEE:-}" ]] || gh pr edit "$pr" --add-assignee "$BUMP_ASSIGNEE" >/dev/null
  if [[ "${AUTO_MERGE:-true}" == true ]]; then gh pr merge "$pr" --auto --merge; fi
  say "PR #$pr"
}

main "$@"; exit $?
