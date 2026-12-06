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

section "compose_profiles BACKEND PLANNER TUNNEL CLOUDFLARE [MONITORING]"
eq "$(compose_profiles v4 on "" off)" "planner" "v4 with planner"
eq "$(compose_profiles v4 off "" off)" "" "v4 without planner (searches with the raw query)"
eq "$(compose_profiles legacy on "" off)" "" "legacy never starts the planner"
eq "$(compose_profiles v4 on u@h on)" "planner,llm-tunnel,cloudflare" "all on"
eq "$(compose_profiles legacy off u@h off)" "llm-tunnel" "tunnel only"
eq "$(compose_profiles v4 on "" off off)" "planner" "monitoring off"
eq "$(compose_profiles v4 on "" off on)" "planner,monitoring" "monitoring on"
eq "$(compose_profiles legacy off "" off on)" "monitoring" "monitoring alone"
eq "$(compose_profiles v4 on u@h on on)" "planner,llm-tunnel,cloudflare,monitoring" "everything on"

section "model_needed KIND BACKEND RERANK PLANNER ROW_BACKEND ROW_NEED"
model_needed hf v4 0 on v4 "";          eq "$?" "0" "e5 for v4"
model_needed hf v4 0 on v4 rerank;      eq "$?" "1" "reranker skipped when not reranking (cpu)"
model_needed hf v4 1 on v4 rerank;      eq "$?" "0" "reranker when reranking"
model_needed ollama v4 0 off v4 "";     eq "$?" "1" "planner model skipped without planner"
model_needed ollama v4 0 on v4 "";      eq "$?" "0" "planner model with planner"
model_needed hf legacy 0 on v4 "";      eq "$?" "1" "v4 models not for legacy"
model_needed hf legacy 0 on legacy "";  eq "$?" "0" "bge for legacy"

section "use_gpu"
use_gpu on;  eq "$?" "0" "on"
use_gpu off; eq "$?" "1" "off"
( use_gpu maybe ) 2>/dev/null; eq "$?" "1" "invalid value exits non-zero"

section "is_url"
is_url https://example.com/r; eq "$?" "0" "https"
is_url http://example.com/r;  eq "$?" "1" "plain http rejected"
is_url /data/releases;        eq "$?" "1" "path"

finish
