#!/usr/bin/env bash
# openmetadata.sh の自動復元 (_auto_restore) を、偽の oc と復元スクリプトで確かめる
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; S="$ROOT/script/openmetadata.sh"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
sed -n '/^_auto_restore() {/,/^}/p' "$S" > "$W/f.sh"
printf '#!/usr/bin/env bash\necho "$*" >> "%s/called"; exit "${FAKE_RC:-0}"\n' "$W" > "$W/restore"; chmod +x "$W/restore"
run() { command rm -f "$W/called"; env BACKUP_DIR="$W/b" RESTORE_SCRIPT="$W/restore" "$@" bash -c 'oc() { return "${ROLLOUT_RC:-0}"; }; OPENMETADATASPACE=om; . "$1"; _auto_restore' _ "$W/f.sh" 2>&1; }
o="$(run)"; check "バックアップが無ければ戻さない" [ ! -e "$W/called" ]
mkdir -p "$W/b/openmetadata"; : > "$W/b/openmetadata/mysql-all.sql.gz"
o="$(run)"; check "あれば om-secrets,om を確認なしで戻す" grep -q -- '--apply --yes --only om-secrets,om' "$W/called"
o="$(run RESTORE_DATA=n)"; check "RESTORE_DATA=n なら戻さず、コマンドを案内する" bash -c "[ ! -e '$W/called' ] && grep -q 'only om-secrets,om --apply' <<<'$o'"
o="$(run ROLLOUT_RC=1)"; check "起動しなければ戻さない" [ ! -e "$W/called" ]
o="$(run FAKE_RC=1)"; rc=$?; check "戻せなくても配備は成功のまま、警告する" bash -c "[ $rc = 0 ] && grep -q '戻せませんでした' <<<'$o'"
check "deploy から呼ぶ" bash -c "sed -n '/^deploy() {/,/^}/p' '$S' | grep -q '_auto_restore\$'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
