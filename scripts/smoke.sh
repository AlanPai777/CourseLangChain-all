# shellcheck shell=bash
# ./deploy.sh smoke [--full]: check the running service.
#   default: no LLM call. Health and backend, terms, one course card, the front-end
#            routes and /assistant-api/ (JSON, not index.html), the Brain Agent
#            endpoint answers /models, and (v4) nccu-ollama answers.
#            The app can write its log file; with MONITORING=on, GlitchTip answers and the
#            app reaches the host in SENTRY_DSN (no event is sent). The GlitchTip checks only
#            warn: monitoring being down must not fail (or roll back) a deploy of the app.
#   --full:  also ask one question end to end (Brain Agent + planner; takes minutes).
# Returns non-zero on the first failed check.

# web_url -> the gateway on this host; fails (message on stderr) when WEB_PORT is invalid
web_url() { local port; port="$(env_int WEB_PORT)" || return 1; echo "http://127.0.0.1:$port"; }

http_code() { curl -s -o /dev/null -w '%{http_code}' --max-time "${2:-10}" "$1" || true; }

# SMOKE_HEALTH_TIMEOUT (seconds, default 300): how long to wait for /api/health. A GPU app
# loads e5, the reranker and the CPU fallback before it answers.
wait_healthy() {
  local url timeout deadline
  url="$(web_url)/api/health" || return 1
  timeout="$(env_int SMOKE_HEALTH_TIMEOUT)" || return 1
  deadline=$(( $(date +%s) + timeout ))
  while (( $(date +%s) < deadline )); do
    if [[ "$(http_code "$url")" == 200 ]]; then return 0; fi
    sleep 2
  done
  return 1
}

# Run a small python check inside nccu-app (it has python and sits on the compose
# network; secrets stay in the container's environment, not on our command line).
in_app() { compose exec -T nccu-app python -c "$1"; }

check() {   # check NAME COMMAND...
  local name="$1"; shift
  if "$@"; then log "smoke ok   $name"; else warn "smoke FAIL $name"; return 1; fi
}

# check_soft NAME COMMAND...: report, never fail the smoke (for monitoring, not the app)
check_soft() {
  local name="$1"; shift
  if "$@"; then log "smoke ok   $name"; else warn "smoke WARN $name (monitoring only; the app deploy goes on)"; fi
  return 0
}

_health_backend() {
  curl -fsS --max-time 10 "$(web_url)/api/health" | grep -q "\"search_backend\": *\"$(search_backend)\""
}
_terms_current() {
  curl -fsS --max-time 10 "$(web_url)/api/terms" | grep -q "\"current\": *\"$(lock_get "$ROOT/data.lock" TERM)\""
}
_course_card() {
  [[ "$(http_code "$(web_url)/api/courses/$(lock_get "$ROOT/data.lock" SMOKE_COURSE_ID)")" == 200 ]]
}
# Front-end routes (vue-router history mode): a reload on any of them must get index.html.
_spa_routes() {
  local path base
  base="$(web_url)" || return 1
  for path in / /schedule /assistant; do
    [[ "$(http_code "$base$path")" == 200 ]] || return 1
  done
}
# /assistant-api/ must answer JSON (today a fixed 503 from the gateway, later the assistant
# itself), never fall through to index.html: the front end decides from /config whether to
# open the 政大 AI 助手 entry.
_assistant_api_json() {
  local url ct
  url="$(web_url)/assistant-api/config" || return 1
  ct="$(curl -s -o /dev/null -w '%{content_type}' --max-time 10 "$url" || true)"
  [[ "$ct" == application/json* ]]
}
_llm_endpoint() {
  in_app '
import os, urllib.request
base = os.environ["OPENAI_BASE_URL"].rstrip("/")
req = urllib.request.Request(base + "/models",
    headers={"Authorization": "Bearer " + (os.environ.get("OPENAI_API_KEY") or "none")})
with urllib.request.urlopen(req, timeout=15) as r:
    assert r.status == 200, r.status
' >/dev/null 2>&1
}
_planner() {
  in_app '
import urllib.request
with urllib.request.urlopen("http://nccu-ollama:11434/api/version", timeout=10) as r:
    assert r.status == 200
' >/dev/null 2>&1
}
_app_log_file() {
  in_app '
import os
assert os.access("/logs", os.W_OK) and os.path.isfile("/logs/app.jsonl")
' >/dev/null 2>&1
}
_glitchtip() {
  in_app '
import urllib.request
with urllib.request.urlopen("http://nccu-glitchtip:8000/", timeout=10) as r:
    assert r.status == 200
' >/dev/null 2>&1
}
# The app reaches the GlitchTip host named in SENTRY_DSN (the DSN itself stays in the container).
_sentry_dsn_host() {
  in_app '
import os, urllib.parse, urllib.request
dsn = urllib.parse.urlsplit(os.environ["SENTRY_DSN"])
with urllib.request.urlopen(f"{dsn.scheme}://{dsn.hostname}:{dsn.port or 80}/", timeout=10) as r:
    assert r.status == 200
' >/dev/null 2>&1
}
_ask() {
  local out timeout url
  timeout="$(env_int AGENT_TIMEOUT_SEC)" || return 1
  url="$(web_url)/api/ask" || return 1
  out="$(curl -fsS --max-time "$((timeout + 60))" -G "$url" \
    --data-urlencode "question=資訊系有哪些大一必修課？" --data-urlencode "stream=false")" || return 1
  grep -q '"data"' <<<"$out" && ! grep -q '"error"' <<<"$out"
}

cmd_smoke() {
  local full=0
  [[ "${1:-}" == "--full" ]] && full=1
  # settings first: a bad number is a configuration error, not a slow service
  local key
  for key in WEB_PORT SMOKE_HEALTH_TIMEOUT AGENT_TIMEOUT_SEC; do
    env_int "$key" >/dev/null || { warn "smoke FAIL invalid $key"; return 1; }
  done
  wait_healthy || { warn "smoke FAIL /api/health did not answer 200 in time (SMOKE_HEALTH_TIMEOUT)"; return 1; }
  check "/api/health search_backend=$(search_backend)" _health_backend || return 1
  check "/api/terms current=$(lock_get "$ROOT/data.lock" TERM)" _terms_current || return 1
  check "/api/courses/<SMOKE_COURSE_ID>" _course_card || return 1
  check "front-end routes / /schedule /assistant" _spa_routes || return 1
  check "/assistant-api/config answers JSON" _assistant_api_json || return 1
  check "Brain Agent endpoint /models" _llm_endpoint || return 1
  if [[ "$(search_backend)" == v4 && "$(planner_setting)" == on ]]; then
    check "nccu-ollama /api/version" _planner || return 1
  fi
  check "app log file state/logs/app/app.jsonl writable" _app_log_file || return 1
  if [[ "$(monitoring_setting)" == on ]]; then
    check_soft "nccu-glitchtip answers" _glitchtip
    if [[ -n "$(env_get SENTRY_DSN)" ]]; then
      check_soft "app reaches the SENTRY_DSN host" _sentry_dsn_host
    fi
  fi
  if [[ $full == 1 ]]; then check "/api/ask end to end" _ask || return 1; fi
  log "smoke passed"
}
