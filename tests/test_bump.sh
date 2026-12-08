#!/usr/bin/env bash
# Tests for scripts/bump.sh. A local bare repository is origin; a fake gh answers the GitHub
# API from FAKE_* variables and records pull request calls.   Run: bash tests/test_bump.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
BUMP="$HERE/../scripts/bump.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
export GH_LOG="$TMP/gh.log" PR_FILE="$TMP/pr"
G() { git -c user.name=t -c user.email=t@example.com "$@"; }
sha() { printf '%040d' "$1"; }

cat > "$TMP/bin/gh" <<'EOF'
#!/usr/bin/env bash
# fake gh: FAKE_HEAD_<backend|frontend>, FAKE_STATUS (compare), PR_FILE holds the open PR number
printf '%s\n' "$*" >> "$GH_LOG"
case "$1 $2" in
  "api repos/NCCU-AI-SYSTEM/CourseLangChain/commits/main") echo "$FAKE_HEAD_backend" ;;
  "api repos/NCCU-AI-SYSTEM/CourseLangChain-frontend/commits/main") echo "$FAKE_HEAD_frontend" ;;
  api\ repos/*/compare/*) echo "${FAKE_STATUS:-ahead}" ;;
  "pr list") cat "$PR_FILE" 2>/dev/null || true ;;
  "pr create") echo 7 > "$PR_FILE"; echo "https://github.com/x/y/pull/7" ;;
  "pr close") rm -f "$PR_FILE" ;;
  "pr checks") exit "${FAKE_CHECKS_RC:-0}" ;;
  "pr view") printf '%s\n' "${FAKE_COMMENTS:-}" ;;
esac
exit 0
EOF
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

# origin: .gitmodules and two gitlinks, no real submodule repositories needed
G init -q --bare -b main "$TMP/origin.git"
G clone -q "$TMP/origin.git" "$TMP/seed" 2>/dev/null
cat > "$TMP/seed/.gitmodules" <<'EOF'
[submodule "CourseLangChain"]
	path = CourseLangChain
	url = https://github.com/NCCU-AI-SYSTEM/CourseLangChain
	branch = main
[submodule "CourseLangChain-frontend"]
	path = CourseLangChain-frontend
	url = https://github.com/NCCU-AI-SYSTEM/CourseLangChain-frontend
	branch = main
EOF
G -C "$TMP/seed" add .gitmodules
G -C "$TMP/seed" update-index --add --cacheinfo "160000,$(sha 1),CourseLangChain"
G -C "$TMP/seed" update-index --add --cacheinfo "160000,$(sha 2),CourseLangChain-frontend"
G -C "$TMP/seed" commit -q -m init && G -C "$TMP/seed" push -q origin HEAD:main

# shellcheck source=assert.sh
source "$HERE/assert.sh"
run_bump() {   # run_bump [ENV...]: a fresh clone, like the workflow's checkout
  rm -rf "$TMP/work"; G clone -q "$TMP/origin.git" "$TMP/work" 2>/dev/null
  ( cd "$TMP/work" && for kv in "$@"; do export "${kv?}"; done && bash "$BUMP" ) >"$TMP/out" 2>&1
}
remote_link() { G -C "$TMP/origin.git" rev-parse -q --verify "auto/bump:$1" || echo none; }
remote_tip() { G -C "$TMP/origin.git" rev-parse -q --verify auto/bump || echo none; }
called() { grep -c "^$1" "$GH_LOG" || true; }
: > "$GH_LOG"
export FAKE_HEAD_backend FAKE_HEAD_frontend
FAKE_HEAD_backend="$(sha 1)"; FAKE_HEAD_frontend="$(sha 2)"

section "nothing to move"
run_bump
eq "$(remote_tip)|$(called 'pr create')" "none|0" "no branch, no PR"

section "dry run"
FAKE_HEAD_backend="$(sha 11)"
run_bump DRY_RUN=true
eq "$(remote_tip)|$(called 'pr create')|$(grep -c 'chore: bump backend to 0000000' "$TMP/out")" "none|0|1" "prints the title, pushes nothing"

section "backend moved: branch, PR, auto-merge"
run_bump BUMP_ASSIGNEE=someone
eq "$(remote_link CourseLangChain)|$(remote_link CourseLangChain-frontend)" "$(sha 11)|$(sha 2)" "only the backend pointer moves"
eq "$(G -C "$TMP/origin.git" log -1 --format=%s auto/bump)" "chore: bump backend to 0000000" "commit title"
eq "$(called 'pr create')|$(called 'pr merge 7 --auto --merge')|$(called 'pr edit 7 --add-assignee someone')" "1|1|1" "PR opened, auto-merge on, assigned"
eq "$(G -C "$TMP/origin.git" log -1 --format=%b auto/bump | grep -c 'CourseLangChain/compare/000000000000...000000000000')" 1 "body links the compare view"

section "same heads again: not pushed, PR kept"
tip="$(remote_tip)"
run_bump
eq "$(remote_tip)|$(called 'pr create')" "$tip|1" "branch untouched, no second PR"

section "required checks failed: mention once per commit"
: > "$GH_LOG"
run_bump BUMP_ASSIGNEE=someone FAKE_CHECKS_RC=1
eq "$(called 'pr comment 7')" 1 "commented"
run_bump BUMP_ASSIGNEE=someone FAKE_CHECKS_RC=1 "FAKE_COMMENTS=<!-- bump-ci-failed:$tip -->"
eq "$(called 'pr comment 7')" 1 "not again for the same commit"
run_bump FAKE_CHECKS_RC=8
eq "$(called 'pr comment 7')" 1 "pending: no comment"

section "both moved: rebuilt, PR edited"
: > "$GH_LOG"
FAKE_HEAD_frontend="$(sha 22)"
run_bump
eq "$(remote_link CourseLangChain-frontend)|$(called 'pr edit 7 --title')" "$(sha 22)|1" "frontend added, PR edited"
eq "$(G -C "$TMP/origin.git" log -1 --format=%s auto/bump)" "chore: bump backend to 0000000 and frontend to 0000000" "title names both"

section "a head that is not ahead is left alone"
: > "$GH_LOG"; rm -f "$PR_FILE"
G -C "$TMP/origin.git" branch -D auto/bump >/dev/null
run_bump FAKE_STATUS=behind
eq "$(remote_tip)|$(grep -c 'not ahead; left alone' "$TMP/out")" "none|2" "behind: nothing pushed"

section "main caught up (a person merged the pointers): the PR is closed"
echo 7 > "$PR_FILE"
G -C "$TMP/seed" pull -q origin main 2>/dev/null
G -C "$TMP/seed" update-index --cacheinfo "160000,$(sha 11),CourseLangChain"
G -C "$TMP/seed" update-index --cacheinfo "160000,$(sha 22),CourseLangChain-frontend"
G -C "$TMP/seed" commit -q -m "pointers and data.lock by hand" && G -C "$TMP/seed" push -q origin HEAD:main
run_bump
eq "$(called 'pr close 7 --delete-branch')" 1 "closed with the branch"

finish
