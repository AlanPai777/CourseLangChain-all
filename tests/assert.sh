# shellcheck shell=bash
# Minimal assertions for the shell tests. Sourced.
_PASS=0; _FAIL=0
section() { printf '\n[%s]\n' "$1"; }
eq() {
  local got="$1" want="$2" name="$3"
  if [[ "$got" == "$want" ]]; then _PASS=$((_PASS + 1)); printf '  ok   %s\n' "$name"
  else _FAIL=$((_FAIL + 1)); printf '  FAIL %s\n       got:  %q\n       want: %q\n' "$name" "$got" "$want"; fi
}
finish() {
  printf '\n%d passed, %d failed\n' "$_PASS" "$_FAIL"
  [[ "$_FAIL" -eq 0 ]]
}
