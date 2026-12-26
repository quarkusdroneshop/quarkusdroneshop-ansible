#!/usr/bin/env bash
# Console のデータは、新しく作った PVC にだけ、一度だけ戻す (偽の oc と偽の復元スクリプト)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/backup/console"; : > "$W/backup/console/data.tar.gz"
cat > "$W/bin/oc" <<'S'
#!/bin/bash
case "$1 $2" in
  "get pvc") cat "$STATE" 2>/dev/null ;;
  "annotate pvc") for a in "$@"; do case "$a" in *-restore=*) printf '%s' "${a#*=}" > "$STATE" ;; esac; done ;;
esac
S
printf '#!/bin/bash\necho "$*" >> "$CALLS"\nexit ${RC:-0}\n' > "$W/restore"
chmod +x "$W/bin/oc" "$W/restore"
export PATH="$W/bin:$PATH" STATE="$W/state" CALLS="$W/calls" RESTORE_SCRIPT="$W/restore" BACKUP_DIR="$W/backup"
SCRIPT_DIR="$ROOT/script"; source "$ROOT/script/lib/console-restore.sh"
run() { console_auto_restore ns pvc >/dev/null 2>&1; }
calls() { cat "$CALLS" 2>/dev/null | wc -l | tr -d ' '; }
is() { [ "$1" = "$2" ]; }

run; check "印の無い PVC (使い始めたもの) には戻さない" is "$(calls)" 0
console_restore_mark ns pvc; RESTORE_DATA=n run; check "RESTORE_DATA=n では戻さない" is "$(calls)" 0
BACKUP_DIR="$W/none" run; check "バックアップが無ければ戻さない" is "$(calls)" 0
RC=1 run; check "失敗したら、次もやり直す" is "$(cat "$STATE")" pending
run; check "成功したら印を done にする" is "$(cat "$STATE")" done
n="$(calls)"; run; check "二度目は戻さない" is "$(calls)" "$n"
check "console の段階だけを戻す" grep -q -- '--apply --yes --only console' "$CALLS"
echo "ok=$ok ng=$ng"; [ "$ng" = 0 ]
