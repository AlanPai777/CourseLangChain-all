# shellcheck shell=bash
# Mail for scripts/cd.sh. Sourced after lib.sh, never executed.
#
# A message is first written to state/cd/outbox/ and removed once sent, so a failed send is
# tried again on the next tick. The mail goes straight from this host over SMTP with curl:
# GlitchTip runs inside the stack being deployed, so it can be down exactly when a deploy or a
# rollback fails. The SMTP account is the one GlitchTip would use (.env GLITCHTIP_EMAIL_URL,
# GLITCHTIP_FROM_EMAIL), the recipient is ALERT_EMAIL_TO. None of them is ever written to a log.
#
# CD_NOTIFY in .env: email (default), file (append to state/cd/notify.out; rehearsals and
# tests), off (log only).

OUTBOX_MAX=50     # oldest messages are dropped beyond this many unsent ones

notify_mode() { local v; v="$(env_get CD_NOTIFY)"; echo "${v:-email}"; }

# url_decode STRING: only %XX escapes (the README writes the @ of a Gmail account as %40);
# every other character, a backslash included, is kept as it is
url_decode() {
  local s="$1" out="" c
  while [[ -n "$s" ]]; do
    if [[ "$s" =~ ^%([0-9A-Fa-f]{2}) ]]; then
      printf -v c "\\x${BASH_REMATCH[1]}"; out+="$c"; s="${s:3}"
    else
      out+="${s:0:1}"; s="${s:1}"
    fi
  done
  printf '%s' "$out"
}

# smtp_parts URL -> "CURL_URL<TAB>USER<TAB>PASSWORD" for smtp+tls:// (STARTTLS) or
# smtp+ssl:// (implicit TLS). Plain smtp:// is refused: the password would cross in clear.
smtp_parts() {
  local url="$1" scheme rest cred hostport
  scheme="${url%%://*}"; rest="${url#*://}"
  [[ "$rest" == *@* ]] || return 1
  cred="${rest%@*}"; hostport="${rest##*@}"; hostport="${hostport%%/*}"
  [[ "$cred" == *:* ]] || return 1
  case "$scheme" in
    smtp+tls|smtps) printf 'smtp://%s\t%s\t%s\n' "$hostport" "$(url_decode "${cred%%:*}")" "$(url_decode "${cred#*:}")" ;;
    smtp+ssl) printf 'smtps://%s\t%s\t%s\n' "$hostport" "$(url_decode "${cred%%:*}")" "$(url_decode "${cred#*:}")" ;;
    *) return 1 ;;
  esac
}

# mime_subject TEXT -> RFC 2047 encoded subject (the subjects are Chinese)
mime_subject() { printf '=?UTF-8?B?%s?=' "$(printf '%s' "$1" | base64 | tr -d '\n')"; }

# scrub: keep the host's paths and account name out of the mail body
scrub() {
  local home="${HOME:-/nonexistent}"
  sed -e "s#$ROOT#<deploy dir>#g" -e "s#$home#~#g"
}

# notify SUBJECT BODY: queue the message, then try to send everything queued.
notify() {
  local subject="$1" body="$2" dir="$CD_DIR/outbox" f
  log "notify: $subject"
  case "$(notify_mode)" in
    off) return 0 ;;
    file)
      (umask 077 && printf '== %s\n%s\n\n' "$subject" "$body" >> "$CD_DIR/notify.out")
      return 0 ;;
  esac
  (umask 077 && mkdir -p "$dir")
  f="$(mktemp "$dir/$(date +%s).XXXXXX")"
  printf '%s\n%s\n' "$subject" "$body" | scrub > "$f"
  outbox_trim
  outbox_flush
}

outbox_trim() {
  local dir="$CD_DIR/outbox" extra
  extra=$(( $(outbox_count) - OUTBOX_MAX ))
  (( extra > 0 )) || return 0
  # shellcheck disable=SC2012  # names are ours: <epoch>.<random>
  ls -1 "$dir" | sort | head -n "$extra" | while IFS= read -r old; do
    warn "notify: dropping unsent message $old (more than $OUTBOX_MAX queued)"
    rm -f "$dir/$old"
  done
}

outbox_count() { find "$CD_DIR/outbox" -type f 2>/dev/null | wc -l | tr -d ' '; }

# outbox_flush: send the queued messages, oldest first; stop at the first failure.
outbox_flush() {
  local dir="$CD_DIR/outbox" f
  [[ "$(notify_mode)" == email && -d "$dir" ]] || return 0
  # shellcheck disable=SC2012  # names are ours: <epoch>.<random>
  for f in $(ls -1 "$dir" | sort); do
    send_mail "$dir/$f" || { warn "notify: $(outbox_count) message(s) not sent yet; tried again next tick"; return 0; }
    rm -f "$dir/$f"
  done
}

# send_mail FILE (first line subject, the rest body) -> 0 when the SMTP server took it
send_mail() {
  local file="$1" url parts curl_url user pass from to rcpt msg rc=0 tls=()
  url="$(env_get GLITCHTIP_EMAIL_URL)"; to="$(env_get ALERT_EMAIL_TO)"
  [[ -n "$url" && -n "$to" ]] || { warn "notify: GLITCHTIP_EMAIL_URL or ALERT_EMAIL_TO is empty in .env"; return 1; }
  parts="$(smtp_parts "$url")" || { warn "notify: GLITCHTIP_EMAIL_URL must be smtp+tls:// or smtp+ssl:// with user:password@host:port"; return 1; }
  IFS=$'\t' read -r curl_url user pass <<<"$parts"
  from="$(env_get GLITCHTIP_FROM_EMAIL)"; from="${from:-$user}"
  IFS=, read -r -a rcpt <<<"${to// /}"
  msg="$(mktemp "$CD_DIR/mail.XXXXXX")"
  {
    printf 'From: %s\r\nTo: %s\r\nSubject: %s\r\n' "$from" "$(IFS=,; echo "${rcpt[*]}")" "$(mime_subject "$(head -n 1 "$file")")"
    printf 'Date: %s\r\nMIME-Version: 1.0\r\nContent-Type: text/plain; charset=UTF-8\r\nContent-Transfer-Encoding: 8bit\r\n\r\n' \
      "$(LC_ALL=C date '+%a, %d %b %Y %H:%M:%S %z')"
    tail -n +2 "$file" | sed 's/$/\r/'
  } > "$msg"
  [[ "$curl_url" == smtp://* ]] && tls=(--ssl-reqd)
  # credentials and addresses reach curl through a config read from a pipe, never on its
  # command line (ps shows the command line to every user of the host)
  curl -sS --max-time 60 --url "$curl_url" ${tls[@]+"${tls[@]}"} --upload-file "$msg" \
    -K <(smtp_config "$user" "$pass" "$from" "${rcpt[@]}") >/dev/null || rc=$?
  rm -f "$msg"
  [[ $rc == 0 ]] || warn "notify: SMTP send failed (curl exit $rc)"
  return "$rc"
}

# smtp_config USER PASSWORD FROM RCPT...: the curl config lines for one message
smtp_config() {
  local user="$1" pass="$2" from="$3" r
  shift 3
  printf 'user = "%s:%s"\nmail-from = "%s"\n' "$(curl_quote "$user")" "$(curl_quote "$pass")" "$(curl_quote "$from")"
  for r in "$@"; do printf 'mail-rcpt = "%s"\n' "$(curl_quote "$r")"; done
}

# curl_quote: escape \ and " for a double-quoted value in a curl config
curl_quote() { local s="${1//\\/\\\\}"; printf '%s' "${s//\"/\\\"}"; }
