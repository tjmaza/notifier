#!/usr/bin/env bash
# One Check per Run. Terms (Check, Attempt, Result, Status, Health, Transition...) follow the private glossary.
# Logs never print the URL, the Closed signatures or message text: the repo and its run logs are public.
set -uo pipefail

for v in TELEGRAM_BOT_TOKEN TELEGRAM_CHAT_ID SITE_URL CLOSED_PAGE CLOSED_REASON CLOSED_TEXT; do
  [[ -n ${!v:-} ]] || { echo "Missing secret: $v"; exit 1; }
done

TEST=0; URL=$SITE_URL
if [[ -n ${TARGET_URL:-} ]]; then TEST=1; URL=$TARGET_URL; fi

STATE_DIR=.state; STATE_FILE=$STATE_DIR/state; DIAG=diag
TZ_AR=America/Argentina/Buenos_Aires
UA='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
NOW=$(date -u +%s)

# tzdata's %Z prints "-03" for Argentina, so the label is literal.
art() { printf '%s ART' "$(TZ=$TZ_AR date -d "@$1" '+%Y-%m-%d %H:%M')"; }
dur() { printf '%dh%02dm' $(( $1 / 3600 )) $(( ($1 % 3600) / 60 )); }

# --- State (epoch seconds, UTC) ------------------------------------------------
KEYS=(STATUS HEALTH SINCE LAST_SEEN_AT OPENED_AFTER UNKNOWN_STREAK UNKNOWN_SINCE LAST_REMINDER_AT MUTED
      TG_OFFSET HB_DATE HB_CHECKS HB_UNKNOWN LAST_SIGNATURE KEEPALIVE_MONTH)
STATUS=NONE HEALTH=OK SINCE=0 LAST_SEEN_AT=0 OPENED_AFTER=0 UNKNOWN_STREAK=0 UNKNOWN_SINCE=0
LAST_REMINDER_AT=0 MUTED=0 TG_OFFSET=0 HB_DATE= HB_CHECKS=0 HB_UNKNOWN=0 LAST_SIGNATURE= KEEPALIVE_MONTH=

# Other workflows can restore this cache, so the file is parsed against a whitelist, never sourced.
if [[ -f $STATE_FILE ]]; then
  while IFS='=' read -r k v; do
    [[ " ${KEYS[*]} " == *" $k "* && $v =~ ^[A-Za-z0-9_-]*$ ]] && printf -v "$k" '%s' "$v"
  done < "$STATE_FILE"
fi

save_state() {
  mkdir -p "$STATE_DIR"
  for k in "${KEYS[@]}"; do printf '%s=%s\n' "$k" "${!k}"; done > "$STATE_FILE"
}

# --- Telegram -------------------------------------------------------------------
# Success only when Telegram answers "ok":true; curl alone exits 0 on 4xx.
tg() { curl -s --max-time 20 "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/$1" "${@:2}" 2>/dev/null \
         | jq -e '.ok == true' >/dev/null 2>&1; }

# say TEXT LOUD: LOUD=1 notifies with sound. Test runs are always silent and prefixed.
say() {
  local text=$1 silent=true
  [[ $2 == 1 && $TEST == 0 ]] && silent=false
  [[ $TEST == 1 ]] && text="🧪 TEST $text"
  tg sendMessage --data-urlencode "chat_id=$TELEGRAM_CHAT_ID" --data-urlencode "text=$text" \
     -d disable_web_page_preview=true -d "disable_notification=$silent"
}

DIAG_SENT=0
send_diag() {
  (( DIAG_SENT )) && return
  DIAG_SENT=1
  local caption="HTTP $CODE · ${FINAL:0:900}"
  [[ $TEST == 1 ]] && caption="🧪 TEST $caption"
  tg sendDocument --form-string "chat_id=$TELEGRAM_CHAT_ID" -F "document=@$DIAG/body.html;filename=pagina.html" \
     --form-string "caption=$caption" -F disable_notification=true || echo "WARN: diagnostics not sent"
  tg sendDocument --form-string "chat_id=$TELEGRAM_CHAT_ID" -F "document=@$DIAG/headers.txt;filename=headers.txt" \
     -F disable_notification=true || true
}

TRANSITION_FAILED=0 OTHER_FAILED=0
transition() { say "$1" "$2" || { echo "WARN: Transition not confirmed"; TRANSITION_FAILED=1; }; }

describe_status() {
  case $STATUS in
    CLOSED)        echo "cerrado desde $(art "$SINCE")" ;;
    POSSIBLY_OPEN) echo "posiblemente abierto desde $(art "$SINCE")" ;;
    *)             echo "sin datos aún" ;;
  esac
}
describe_signature() {
  case $LAST_SIGNATURE in
    redirect_text) echo "redirección y texto" ;;
    redirect)      echo "solo redirección (el texto cambió)" ;;
    text)          echo "solo texto (la redirección cambió)" ;;
    *)             echo "ninguna aún" ;;
  esac
}

# --- Commands (/silencio, /estado) ---------------------------------------------------
# Updates are confirmed only by the next call's offset, which comes from saved state,
# so a Run whose state is not saved re-reads them. Test runs skip this to avoid double replies.
MUTE_REQ=0 STATE_REQ=0
if [[ $TEST == 0 ]] \
   && upd=$(curl -s --max-time 20 "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/getUpdates?offset=$TG_OFFSET&timeout=0" 2>/dev/null) \
   && jq -e '.ok == true' >/dev/null 2>&1 <<< "$upd"; then
  last=$(jq '[.result[].update_id] | max // empty' <<< "$upd")
  [[ -n $last ]] && TG_OFFSET=$(( last + 1 ))
  # Exact command token; Telegram may append @botname when picked from the menu.
  cmd() { jq -e --arg c "$TELEGRAM_CHAT_ID" --arg p "$1" \
            'any(.result[]; (.message.chat.id | tostring) == $c
                 and ((.message.text // "") | test("^" + $p + "(@\\w+)?(\\s|$)")))' \
            >/dev/null 2>&1 <<< "$upd"; }
  cmd /silencio && MUTE_REQ=1
  cmd /estado && STATE_REQ=1
fi

# Avoid hitting the Site at exact 5-minute marks.
[[ $TEST == 0 ]] && sleep $(( RANDOM % 91 ))

# --- Check: up to 3 Attempts; another Attempt only after an UNKNOWN one ----------------
mkdir -p "$DIAG"
RESULT=UNKNOWN CODE=none FINAL= DETAIL='sin respuesta' SIG=
for attempt in 1 2 3; do
  rm -f "$DIAG/body.html" "$DIAG/headers.txt"
  if out=$(curl -L -s --connect-timeout 10 --max-time 30 -A "$UA" -H 'Accept-Language: es-AR,es;q=0.9' \
             -D "$DIAG/headers.txt" -o "$DIAG/body.html" -w '%{http_code} %{url_effective}' "$URL" 2>/dev/null); then
    read -r CODE FINAL <<< "$out"
    DETAIL="HTTP $CODE"
    if [[ $CODE == 2* ]]; then
      text=0; grep -qiF -- "$CLOSED_TEXT" "$DIAG/body.html" && text=1
      if [[ $FINAL == *"$CLOSED_PAGE"* && $FINAL == *"$CLOSED_REASON"* ]]; then
        RESULT=CLOSED; SIG=redirect; (( text )) && SIG=redirect_text
      elif (( text )); then
        RESULT=CLOSED; SIG=text
      elif [[ $FINAL == *"$CLOSED_PAGE"* ]]; then
        # The no-access page for another reason (e.g. an IP block) must not read as CLOSED.
        DETAIL='acceso denegado por otro motivo'
      else
        RESULT=POSSIBLY_OPEN
      fi
      [[ $RESULT != UNKNOWN ]] && break
    fi
  else
    CODE=none; DETAIL='sin respuesta'
  fi
  (( attempt < 3 )) && sleep 20
done
echo "Result: $RESULT"

HB_CHECKS=$(( HB_CHECKS + 1 ))
[[ $RESULT == UNKNOWN ]] && HB_UNKNOWN=$(( HB_UNKNOWN + 1 ))

if (( MUTE_REQ )); then
  if [[ $STATUS == POSSIBLY_OPEN ]]; then
    MUTED=1; say "🔕 Recordatorios silenciados hasta el próximo cambio." 0 || true
  else
    say "🔕 No hay recordatorios activos." 0 || true
  fi
fi

# --- Health ---------------------------------------------------------------------
if [[ $RESULT == UNKNOWN ]]; then
  (( UNKNOWN_STREAK == 0 )) && UNKNOWN_SINCE=$NOW
  UNKNOWN_STREAK=$(( UNKNOWN_STREAK + 1 ))
  if [[ $HEALTH == OK ]] && (( UNKNOWN_STREAK >= 3 )); then
    HEALTH=DEGRADED
    if [[ $STATUS == POSSIBLY_OPEN ]]; then
      transition "⚠️ El sitio no responde desde $(art "$UNKNOWN_SINCE") ($DETAIL)." 0
    else
      # A long-closed Site that stops answering may be an opening under heavy load.
      transition "⚠️ El sitio no responde desde $(art "$UNKNOWN_SINCE") ($DETAIL). Puede ser mantenimiento o una apertura con mucha demanda; mirá vos: $URL" 1
      send_diag
    fi
  fi
else
  if [[ $HEALTH == DEGRADED ]]; then
    HEALTH=OK
    transition "✅ El sitio responde de nuevo ($(art "$NOW"))." 0
  fi
  UNKNOWN_STREAK=0
fi

# --- Status (UNKNOWN never changes it) ------------------------------------------------
if [[ $RESULT != UNKNOWN ]]; then
  [[ $RESULT == CLOSED ]] && LAST_SIGNATURE=$SIG
  if [[ $STATUS == NONE ]]; then
    if [[ $RESULT == POSSIBLY_OPEN ]]; then
      transition "🟢 Monitor iniciado: POSIBLEMENTE ABIERTO ($(art "$NOW")). Entrá ya: $URL" 1
      send_diag
    else
      transition "🤖 Monitor iniciado. Estado: cerrado ($(art "$NOW"))." 0
    fi
    STATUS=$RESULT SINCE=$NOW OPENED_AFTER=0 MUTED=0 LAST_REMINDER_AT=0
  elif [[ $RESULT != "$STATUS" ]]; then
    if [[ $RESULT == POSSIBLY_OPEN ]]; then
      transition "🟢 POSIBLEMENTE ABIERTO desde $(art "$NOW"). Entrá ya: $URL" 1
      send_diag
      OPENED_AFTER=$LAST_SEEN_AT
    else
      # The real opening and closing each fall between two consecutive Checks.
      lo=$(( LAST_SEEN_AT - SINCE ))
      if (( OPENED_AFTER > 0 )); then
        hi=$(( NOW - OPENED_AFTER ))
        range="entre $(dur "$lo") y $(dur "$hi")"
        (( hi - lo > 3600 )) && range+=" (chequeos irregulares)"
      else
        range="al menos $(dur "$lo")"
      fi
      transition "🔴 Cerrado ($(art "$NOW")). Estuvo abierto $range." 0
    fi
    STATUS=$RESULT SINCE=$NOW MUTED=0 LAST_REMINDER_AT=0
  fi
  LAST_SEEN_AT=$NOW
fi

# --- Reminder -------------------------------------------------------------------
last_alert=$(( LAST_REMINDER_AT > SINCE ? LAST_REMINDER_AT : SINCE ))
if [[ $STATUS == POSSIBLY_OPEN && $MUTED == 0 ]] && (( NOW - last_alert >= 1800 )); then
  if say "🟢 Sigue posiblemente abierto desde $(art "$SINCE"). Entrá: $URL (/silencio para dejar de recordar)" 1; then
    LAST_REMINDER_AT=$NOW
  else
    OTHER_FAILED=1
  fi
fi

# --- Heartbeat: first Run at or after 09:00 ART on a day without one ------------------------
TODAY=$(TZ=$TZ_AR date -d "@$NOW" +%F); HOUR=$(TZ=$TZ_AR date -d "@$NOW" +%H)
if [[ $TEST == 0 && $HB_DATE != "$TODAY" ]] && (( 10#$HOUR >= 9 )); then
  if say "🤖 Sigo vivo. Estado: $(describe_status). Salud: $HEALTH. Chequeos desde el último aviso: $HB_CHECKS ($HB_UNKNOWN sin respuesta). Firma de cierre: $(describe_signature)." 0; then
    HB_DATE=$TODAY HB_CHECKS=0 HB_UNKNOWN=0
  else
    OTHER_FAILED=1
  fi
fi

# --- /estado: reply with this Run's view of the state -----------------------------------
if (( STATE_REQ )); then
  seen='ninguno aún'; (( LAST_SEEN_AT > 0 )) && seen=$(art "$LAST_SEEN_AT")
  muted=no; (( MUTED )) && muted=sí
  say "📋 Estado: $(describe_status)
Salud: $HEALTH ($UNKNOWN_STREAK sin respuesta seguidos)
Último chequeo con respuesta: $seen
Silenciado: $muted
Heartbeat: ${HB_DATE:-ninguno aún} · desde entonces $HB_CHECKS chequeos ($HB_UNKNOWN sin respuesta)
Firma de cierre: $(describe_signature)
Keep-alive: ${KEEPALIVE_MONTH:-ninguno aún}" 0 || echo "WARN: /estado reply not sent"
fi

# --- Keep-alive ---------------------------------------------------------------------
# GitHub disables schedules after 60 days without repo activity, and nothing else commits.
MONTH=$(date -u -d "@$NOW" +%Y-%m)
if [[ $TEST == 0 && $TRANSITION_FAILED == 0 && $KEEPALIVE_MONTH != "$MONTH" ]]; then
  if git -c user.name='github-actions[bot]' -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
       commit -q --allow-empty -m update && git push -q 2>/dev/null; then
    KEEPALIVE_MONTH=$MONTH
  else
    OTHER_FAILED=1
  fi
fi

# --- Save -----------------------------------------------------------------------------
# An unconfirmed Transition must repeat on the next Run, so its state is not saved.
SAVE=0
if [[ $TEST == 0 && $TRANSITION_FAILED == 0 ]]; then save_state; SAVE=1; fi
echo "save=$SAVE" >> "${GITHUB_OUTPUT:-/dev/null}"

(( TRANSITION_FAILED || OTHER_FAILED )) && exit 1
exit 0
