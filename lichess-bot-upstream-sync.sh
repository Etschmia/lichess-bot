#!/usr/bin/env bash
# Wöchentlicher Upstream-Sync: lichess-bot-devs/lichess-bot → eigener Fork.
# Bei Merge-Konflikt → Benachrichtigungs-Mail via Resend.
set -uo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SERVICE="${LICHESS_BOT_SERVICE:-lichess-bot-martuni.service}"
LOGFILE="$REPO/lichess_bot_auto_logs/upstream-sync.log"
RESEND_ENV="${RESEND_ENV:-$REPO/resend.env}"
NOTIFY_TO="${NOTIFY_TO:-tbrendler@gmail.com}"

mkdir -p "$(dirname "$LOGFILE")"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') [upstream-sync] $*" | tee -a "$LOGFILE"; }

# Resend-Key aus $RESEND_ENV (Zeile RESEND_API_KEY=...)
RESEND_API_KEY=""
[[ -f "$RESEND_ENV" ]] && RESEND_API_KEY=$(grep '^RESEND_API_KEY=' "$RESEND_ENV" | cut -d= -f2- | tr -d '"'"'")

send_conflict_mail() {
    local subject="$1"
    local body_file="$2"
    if [[ -z "$RESEND_API_KEY" ]]; then
        log "WARNUNG: RESEND_API_KEY nicht gefunden — Mail übersprungen."
        return
    fi
    python3 -c "
import json, urllib.request, sys
key, to, subject, bodyfile = sys.argv[1:]
body = open(bodyfile).read()
payload = json.dumps({
    'from': 'lichess-bot <noreply@martuni.de>',
    'to': [to],
    'subject': subject,
    'html': '<pre style=\"font-family:monospace;white-space:pre-wrap\">' + body + '</pre>'
}).encode()
req = urllib.request.Request(
    'https://api.resend.com/emails',
    data=payload,
    headers={'Authorization': 'Bearer ' + key, 'Content-Type': 'application/json', 'User-Agent': 'lichess-bot-upstream-sync'},
    method='POST'
)
try:
    r = urllib.request.urlopen(req)
    print('Mail OK:', r.status)
except Exception as e:
    print('Mail-Fehler:', e, file=sys.stderr)
    sys.exit(1)
" "$RESEND_API_KEY" "$NOTIFY_TO" "$subject" "$body_file" >> "$LOGFILE" 2>&1 \
    && log "Benachrichtigungs-Mail gesendet." \
    || log "FEHLER beim Mail-Versand."
}

# Python-Abhängigkeiten im venv nachziehen, wenn requirements.txt sich seit
# Sync-Start geändert hat (z. B. Upstream-Bump chess 1.x → 2.x). Ohne das
# startet der Bot nach dem Merge mit neuem Code auf alten Paketen.
update_deps_if_needed() {
    if git diff --quiet "$START_HEAD" HEAD -- requirements.txt; then
        log "requirements.txt unverändert — venv bleibt."
        return 0
    fi
    log "requirements.txt geändert — aktualisiere venv:"
    git diff "$START_HEAD" HEAD -- requirements.txt | grep '^[-+][^-+]' >> "$LOGFILE"
    if "$REPO/venv/bin/pip" install -q -r "$REPO/requirements.txt" >> "$LOGFILE" 2>&1 \
        && "$REPO/venv/bin/python" -c "import sys; sys.path.insert(0, '$REPO'); import lib.lichess_bot" >> "$LOGFILE" 2>&1; then
        log "venv aktualisiert, Import-Check ok."
        return 0
    fi
    log "FEHLER: venv-Update oder Import-Check gescheitert — kein Neustart."
    BODY=$(mktemp)
    {
        echo "Upstream-Sync für lichess-bot: Merge und Push ok, aber das venv-Update ist gescheitert."
        echo "Der Bot wurde NICHT neu gestartet und läuft noch mit dem alten Code im Speicher."
        echo
        echo "Änderung in requirements.txt:"
        git diff "$START_HEAD" HEAD -- requirements.txt
        echo
        echo "Manuell lösen:"
        echo "  cd $REPO"
        echo "  venv/bin/pip install -r requirements.txt"
        echo "  sudo systemctl restart $SERVICE"
        echo
        echo "Details: $LOGFILE"
    } > "$BODY"
    send_conflict_mail "ToDo: lichess-bot venv-Update nach Upstream-Sync gescheitert" "$BODY"
    rm -f "$BODY"
    return 1
}

restart_bot_gracefully() {
    update_deps_if_needed || exit 1
    TOKEN=$("$REPO/venv/bin/python" -c "import yaml; print(yaml.safe_load(open('config.yml'))['token'])")
    while true; do
        PLAYING=$(curl -sf -H "Authorization: Bearer $TOKEN" \
            https://lichess.org/api/account/playing \
            | python3 -c "import json,sys; print(len(json.load(sys.stdin)['nowPlaying']))")
        if [[ "$PLAYING" -eq 0 ]]; then
            log "Kein Spiel aktiv — starte $SERVICE neu."
            sudo -n systemctl restart "$SERVICE"
            log "Neustart abgeschlossen."
            break
        fi
        log "Noch $PLAYING Partie(n) aktiv — prüfe erneut in 3 Minuten."
        sleep 180
    done
}

cd "$REPO"

# ── Upstream fetchen ──────────────────────────────────────────────────────
log "============================="
log "Upstream-Sync gestartet."
if ! git fetch upstream master >> "$LOGFILE" 2>&1; then
    log "FEHLER: git fetch upstream gescheitert."
    exit 1
fi

# ── Erst origin nachziehen ────────────────────────────────────────────────
# Commits, die direkt auf den Fork gepusht wurden (z. B. manuell gelöste
# Konflikte), müssen lokal ankommen — sonst scheitert Merge oder Push erneut.
if ! git fetch origin master >> "$LOGFILE" 2>&1; then
    log "FEHLER: git fetch origin gescheitert."
    exit 1
fi
START_HEAD=$(git rev-parse HEAD)
if ! git merge --ff-only origin/master >> "$LOGFILE" 2>&1; then
    log "FEHLER: lokaler master und origin/master sind auseinandergelaufen — breche ab."
    BODY=$(mktemp)
    {
        echo "Upstream-Sync abgebrochen: lokaler master lässt sich nicht per Fast-Forward auf origin/master bringen."
        echo
        echo "Nur lokal:";  git log --oneline origin/master..HEAD
        echo
        echo "Nur auf origin:"; git log --oneline HEAD..origin/master
        echo
        echo "Manuell lösen in $REPO (z. B. git merge origin/master, dann git push origin master)."
    } > "$BODY"
    send_conflict_mail "ToDo: lichess-bot master und origin auseinandergelaufen" "$BODY"
    rm -f "$BODY"
    exit 1
fi
[[ "$(git rev-parse HEAD)" != "$START_HEAD" ]] && log "origin/master per Fast-Forward übernommen."

# ── Pending Upstream-Commits? ─────────────────────────────────────────────
if git merge-base --is-ancestor upstream/master HEAD; then
    if [[ "$(git rev-parse HEAD)" = "$START_HEAD" ]]; then
        log "Bereits aktuell — kein Merge, kein Neustart nötig."
        exit 0
    fi
    log "Upstream schon enthalten, aber neuer Stand von origin — nur Neustart."
    restart_bot_gracefully
    exit 0
fi

NEW_COMMITS=$(git log --oneline HEAD..upstream/master)
log "Neue Upstream-Commits:"
while IFS= read -r line; do log "  $line"; done <<< "$NEW_COMMITS"

# ── Merge versuchen ───────────────────────────────────────────────────────
MERGE_TMP=$(mktemp)
if git merge --no-ff --no-edit upstream/master > "$MERGE_TMP" 2>&1; then
    log "Merge erfolgreich."
    cat "$MERGE_TMP" >> "$LOGFILE"
    rm -f "$MERGE_TMP"

    if ! git push origin master >> "$LOGFILE" 2>&1; then
        log "FEHLER: git push origin gescheitert."
        exit 1
    fi
    log "Push zu origin (Etschmia/lichess-bot) erfolgreich."

    restart_bot_gracefully
else
    log "KONFLIKT beim Merge — breche ab."
    CONFLICT_FILES=$(git diff --name-only --diff-filter=U)
    git merge --abort >> "$LOGFILE" 2>&1 || true
    cat "$MERGE_TMP" >> "$LOGFILE"
    rm -f "$MERGE_TMP"

    MAIL_BODY=$(mktemp)
    cat > "$MAIL_BODY" << EOF
Upstream-Sync für lichess-bot ist mit einem Merge-Konflikt gescheitert.

Neue Upstream-Commits:
$NEW_COMMITS

Konflikt-Dateien:
$CONFLICT_FILES

Manuell lösen:
  cd $REPO
  git fetch upstream
  git merge --no-ff upstream/master
  # Konflikte in den obigen Dateien beheben, dann:
  git add <datei>
  git commit
  git push origin master
  venv/bin/pip install -r requirements.txt   # falls requirements.txt geändert
  sudo systemctl restart $SERVICE
EOF

    send_conflict_mail "ToDo: Merge-Konflikt lichess-bot upstream-sync" "$MAIL_BODY"
    rm -f "$MAIL_BODY"
    exit 1
fi
