#!/usr/bin/env bash
# Unit tests for scripts/lib.sh. No docker needed.  Run: bash tests/test_lib.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export ROOT="$TMP" ENV_FILE="$TMP/.env"
# shellcheck source=../scripts/lib.sh
source "$HERE/../scripts/lib.sh"
source "$HERE/assert.sh"

section "env_get"
cat > "$ENV_FILE" <<'EOF'
# comment
A=1
B="quoted value"
C='single'
DSN=postgres://u:p@h:5432/db?x=1&y=2
A=2
EMPTY=
EOF
eq "$(env_get A)" "2" "last assignment wins"
eq "$(env_get B)" "quoted value" "double quotes removed"
eq "$(env_get C)" "single" "single quotes removed"
eq "$(env_get DSN)" 'postgres://u:p@h:5432/db?x=1&y=2' "special characters kept"
eq "$(env_get EMPTY)" "" "empty value"
eq "$(env_get MISSING)" "" "missing key is empty"
eq "$(env_get AB)" "" "prefix of another key does not match"

section "env_set"
printf 'X=old\nY=keep\n' > "$ENV_FILE"; chmod 644 "$ENV_FILE"
env_set X new
eq "$(env_get X)" "new" "replaces existing"
eq "$(grep -c '^X=' "$ENV_FILE")" "1" "no duplicate line"
eq "$(env_get Y)" "keep" "other keys untouched"
env_set Z 'a&b/c\d'
eq "$(env_get Z)" 'a&b/c\d' "appends with special characters"
eq "$(stat -c %a "$ENV_FILE" 2>/dev/null || stat -f %Lp "$ENV_FILE")" "600" "file mode 600"

( env_set K v "$TMP/missing.env" ) 2>/dev/null; eq "$?" "1" "missing file is an error"
eq "$(test -e "$TMP/missing.env" && echo exists || echo absent)" "absent" "missing file is not created"

section "write_managed"
printf 'X=1\n' > "$ENV_FILE"
write_managed "COMPOSE_FILE=compose.yml" "APP_TAG=abc"
write_managed "COMPOSE_FILE=compose.yml:compose.gpu.yml" "APP_TAG=def"
eq "$(grep -c "$MANAGED_BEGIN" "$ENV_FILE")" "1" "one managed block after rewrite"
eq "$(env_get APP_TAG)" "def" "managed value updated"
eq "$(env_get X)" "1" "user value kept"
env_set NEW v
eq "$(tail -1 "$ENV_FILE")" "$MANAGED_END" "env_set inserts above the managed block"
eq "$(env_get NEW)" "v" "inserted key readable"

section "lock_get"
printf 'RELEASE=115-1_x\nMANIFEST_SHA256=abc=def\n' > "$TMP/data.lock"
eq "$(lock_get "$TMP/data.lock" RELEASE)" "115-1_x" "plain value"
eq "$(lock_get "$TMP/data.lock" MANIFEST_SHA256)" "abc=def" "value containing ="

section "compose_profiles PLANNER TUNNEL CLOUDFLARE [MONITORING]"
eq "$(compose_profiles on "" off)" "planner" "with planner"
eq "$(compose_profiles off "" off)" "" "without planner (searches with the raw query)"
eq "$(compose_profiles on u@h on)" "planner,llm-tunnel,cloudflare" "all on"
eq "$(compose_profiles off u@h off)" "llm-tunnel" "tunnel only"
eq "$(compose_profiles on "" off off)" "planner" "monitoring off"
eq "$(compose_profiles on "" off on)" "planner,monitoring" "monitoring on"
eq "$(compose_profiles off "" off on)" "monitoring" "monitoring alone"
eq "$(compose_profiles on u@h on on)" "planner,llm-tunnel,cloudflare,monitoring" "everything on"

section "model_needed KIND RERANK PLANNER ROW_NEED"
model_needed hf 0 on "";          eq "$?" "0" "e5 always"
model_needed hf 0 on rerank;      eq "$?" "1" "reranker skipped when not reranking (cpu)"
model_needed hf 1 on rerank;      eq "$?" "0" "reranker when reranking"
model_needed ollama 0 off "";     eq "$?" "1" "planner model skipped without planner"
model_needed ollama 0 on "";      eq "$?" "0" "planner model with planner"

section "removed_settings (old names stop init, never renamed automatically)"
printf 'SEARCH_BACKEND=v4\nV4_PLANNER_MODEL=gemma4:e4b\nV4_DEVICE=auto\nV4_RERANK=auto\n# V4_CPU_FALLBACK=off\nRRF_K=60\nV4_OTHER=1\nPLANNER=on\nSEARCH_DEVICE=cpu\n' > "$ENV_FILE"
r="$(removed_settings)"
eq "$(wc -l <<<"$r" | tr -d ' ')" "6" "six old names, the commented one and the new names not counted"
eq "$(grep -c 'V4_PLANNER_MODEL is no longer used (renamed to PLANNER_MODEL)' <<<"$r")" "1" "planner name"
eq "$(grep -c 'V4_DEVICE is no longer used (renamed to SEARCH_DEVICE)' <<<"$r")" "1" "device name"
eq "$(grep -c 'V4_RERANK is no longer used (renamed to SEARCH_RERANK)' <<<"$r")" "1" "rerank name"
eq "$(grep -c '^SEARCH_BACKEND is no longer used (removed' <<<"$r")" "1" "search backend removed"
eq "$(grep -c '^RRF_K is no longer used (removed' <<<"$r")" "1" "RRF_K removed"
eq "$(grep -c '^V4_OTHER is no longer used (removed (no new name))' <<<"$r")" "1" "unknown V4_ name"
eq "$(grep -c '^V4_DEVICE=auto$' "$ENV_FILE")" "1" ".env left as it was"
printf 'PLANNER=on\nSEARCH_DEVICE=cpu\n' > "$ENV_FILE"
eq "$(removed_settings)" "" "new names only: nothing"

section "use_gpu"
use_gpu on;  eq "$?" "0" "on"
use_gpu off; eq "$?" "1" "off"
( use_gpu maybe ) 2>/dev/null; eq "$?" "1" "invalid value exits non-zero"

section "is_url"
is_url https://example.com/r; eq "$?" "0" "https"
is_url http://example.com/r;  eq "$?" "1" "plain http rejected"
is_url /data/releases;        eq "$?" "1" "path"

finish
