#!/bin/bash
# =============================================================================
# Script Name: backup-for-rebuild.sh
# Description: クラスタを作り直す前に、DH の OpenMetadata / Developer Hub / Console と、
#   A・B・C の Postgres / MinIO / 設定を、ローカルに保存する。戻すのは restore-from-backup.sh。
#   クラスタは、読み取りだけ (oc exec で、ダンプを標準出力に流す)。何も変更しない。
#
# 保存先 (--out。既定: ../../backup-dh-export。すでにあれば、その中に日時のフォルダを作る。前の分は消さない):
#   openmetadata/  mysql-all.sql.gz、secret.yaml (暗号鍵)、cm/sts/deploy などの YAML
#   rhdh/          postgres-all.sql.gz (backstage_plugin_* の DB)、Backstage CR、設定、Secret
#   console/       data.tar.gz (Console の /data)、manifests.yaml
#   keycloak-*.yaml (DH の Keycloak の CR と設定)
#   A/ B/ C/       droneshopdb / keycloak / lakekeeper の pg_dumpall、minio-export.tar.gz、namespace ごとの YAML
#
# 段階 (--only で選ぶ。既定は、すべて): om, rhdh, console, keycloak-dh, sites
#
# Usage:
#   ./backup-for-rebuild.sh                     # すべて保存
#   ./backup-for-rebuild.sh --only om,console   # 一部だけ
#   ./backup-for-rebuild.sh --sites B           # A・B・C のうち B だけ
#   ./backup-for-rebuild.sh --out /path/dir
#
# 環境変数: KUBECONFIG_A / _B / _C / _DH (既定: ../.droneshop/kubeconfig-X)
#
# 注意:
#   - 保存先には Secret が入る。権限は 700 にする。git や共有フォルダには入れない。
#   - 保存しないもの: Kafka のトピックの中身、Apicurio のスキーマ (Git の schema/ から登録し直す)、
#     OpenSearch の索引 (戻したあとに再構築)、CI の PVC。
#   - 実際にクラスタを消す直前に取り直すこと (取ったあとの変更は含まれない)。
# =============================================================================
set -uo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/colors.sh"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KC_DIR="$HERE/../.droneshop"
kc_of() { case "$1" in
  A) echo "${KUBECONFIG_A:-$KC_DIR/kubeconfig-A}" ;; B) echo "${KUBECONFIG_B:-$KC_DIR/kubeconfig-B}" ;;
  C) echo "${KUBECONFIG_C:-$KC_DIR/kubeconfig-C}" ;; DH) echo "${KUBECONFIG_DH:-$KC_DIR/kubeconfig-DH}" ;; esac; }
ocs() { local s="$1"; shift; oc --kubeconfig "$(kc_of "$s")" "$@"; }

OUT="${BACKUP_OUT:-$HERE/../../backup-dh-export}"; ONLY="om,rhdh,console,keycloak-dh,sites"; SITES="A,B,C"
NS_DEMO="${DEMO_NS:-quarkusdroneshop-demo}"; NS_KC="keycloak"; NS_OM="openmetadata"; NS_RHDH="quarkusdroneshop-rhdh"; NS_CON="datamesh-console"
FAILED=0

while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="${2:-}"; shift ;;
    --only) ONLY="${2:-}"; shift ;;
    --sites) SITES="${2:-}"; shift ;;
    -h|--help) sed -n '2,/^# ====/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' | sed '$d'; exit 0 ;;
    *) echo "不明な引数: $1" >&2; exit 1 ;;
  esac
  shift
done
has_stage() { [[ ",$ONLY," == *",$1,"* ]]; }
has_site()  { [[ ",$SITES," == *",$1,"* ]]; }
say()  { echo -e "${BLUE}$*${RESET}"; }
ok()   { echo -e "${GREEN}  $*${RESET}"; }
warn() { echo -e "${YELLOW}  $*${RESET}"; }
fail() { echo -e "${RED}  $*${RESET}"; FAILED=$((FAILED + 1)); }

umask 077
if [ -e "$OUT" ]; then OUT="$OUT/$(date +%Y%m%d-%H%M%S)"; warn "保存先が既にあるので、その中に日時のフォルダを作ります: $OUT"; fi
mkdir -p "$OUT" && chmod 700 "$OUT"
say "保存先: $OUT"

# check_dump <file> <完了を示す文字列>   gzip が壊れていないこと、末尾に完了の行があること
dump_ok() { gzip -t "$1" 2>/dev/null && [ "$(gzip -dc "$1" | tail -3 | grep -c "$2")" -ge 1 ]; }
check_dump() {
  local f="$1" pat="$2" label="$3"
  if dump_ok "$f" "$pat"; then ok "$label: $(du -h "$f" | cut -f1)、完了の行あり"; else fail "$label: 完了の行が無い (途中で切れた)"; return 1; fi
}
# 流れの途中で切れることがあるので、完了の行が出るまで、最大 3 回やり直す
retry_dump() { # <file> <pattern> <command...>   command の標準出力を gzip して file に保存
  local f="$1" pat="$2" n; shift 2
  for n in 1 2 3; do "$@" 2>/dev/null | gzip > "$f"; dump_ok "$f" "$pat" && return 0; warn "$(basename "$f"): 途中で切れたので、やり直します ($n/3)"; done; return 0
}
# pg_dump_to <site> <ns> <target> <mode pgo|env> <out> <label>
pg_dump_to() {
  local s="$1" ns="$2" tgt="$3" mode="$4" f="$5" label="$6"
  [ -n "$tgt" ] || { fail "$label: 接続先の Pod が見つからない"; return; }
  if [ "$mode" = pgo ]; then
    retry_dump "$f" "dump complete" ocs "$s" -n "$ns" exec "$tgt" -c database -- pg_dumpall -U postgres
  else
    retry_dump "$f" "dump complete" ocs "$s" -n "$ns" exec "$tgt" -- sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" pg_dumpall -U "${POSTGRES_USER:-postgres}"'
  fi
  check_dump "$f" "dump complete" "$label"
}
# tar_from <site> <ns> <deploy> <dir> <out> <label>
tar_from() {
  local s="$1" ns="$2" dep="$3" dir="$4" f="$5" label="$6" n
  # 流れの途中で切れることがある。tar として最後まで読めること (終了コード 0) を確かめ、だめなら最大 3 回やり直す
  for n in 1 2 3; do
    ocs "$s" -n "$ns" exec "deploy/$dep" -- tar -C "$dir" --exclude=lost+found -cf - . 2>/dev/null | gzip > "$f"
    if gzip -t "$f" 2>/dev/null && tar -tzf "$f" >/dev/null 2>&1; then
      ok "$label: $(du -h "$f" | cut -f1)、$(tar -tzf "$f" | grep -vc '/$') ファイル"; return 0
    fi
    warn "$label: 途中で切れたので、やり直します ($n/3)"
  done
  fail "$label: 3 回やっても、最後まで保存できなかった"
}
yaml_of() { # <site> <ns> <outfile> <kinds...>
  local s="$1" ns="$2" f="$3"; shift 3
  ocs "$s" get "$(IFS=,; echo "$*")" -n "$ns" -o yaml > "$f" 2>/dev/null || true
}

for s in DH; do ocs "$s" whoami >/dev/null 2>&1 || { fail "DH に oc でログインできない"; exit 1; }; done
for s in A B C; do has_site "$s" && has_stage sites && { ocs "$s" whoami >/dev/null 2>&1 || { fail "$s に oc でログインできない"; exit 1; }; }; done

if has_stage om; then
  say "[om] OpenMetadata (DH)"; mkdir -p "$OUT/openmetadata"
  retry_dump "$OUT/openmetadata/mysql-all.sql.gz" "Dump completed" ocs DH -n "$NS_OM" exec mysql-84-0 -- sh -c 'mysqldump -uroot -p"$(cat $MYSQL_ROOT_PASSWORD_FILE)" --single-transaction --routines --triggers --events --all-databases 2>/dev/null' 
  check_dump "$OUT/openmetadata/mysql-all.sql.gz" "Dump completed" "MySQL"
  if [ "$(gzip -dc "$OUT/openmetadata/mysql-all.sql.gz" | grep -c '^-- Current Database: `openmetadata_db`')" -ge 1 ]; then ok "openmetadata_db を含む"; else fail "openmetadata_db が無い"; fi
  for k in cm secret sts deploy svc route pvc; do ocs DH -n "$NS_OM" get $k -o yaml > "$OUT/openmetadata/$k.yaml" 2>/dev/null; done
fi

if has_stage rhdh; then
  say "[rhdh] Developer Hub (DH)"; mkdir -p "$OUT/rhdh"
  pg_dump_to DH "$NS_RHDH" backstage-psql-developer-hub-0 env "$OUT/rhdh/postgres-all.sql.gz" "PostgreSQL"
  for k in cm secret sts deploy svc route pvc backstage role rolebinding; do ocs DH -n "$NS_RHDH" get $k -o yaml > "$OUT/rhdh/$k.yaml" 2>/dev/null; done
  ocs DH -n rhdh-operator get operatorgroup,subscription -o yaml > "$OUT/rhdh/operator.yaml" 2>/dev/null
fi

if has_stage console; then
  say "[console] Console の /data (DH)"; mkdir -p "$OUT/console"
  tar_from DH "$NS_CON" datamesh-console /data "$OUT/console/data.tar.gz" "/data"
  ocs DH -n "$NS_CON" get deploy,cm,secret,route,pvc -o yaml > "$OUT/console/manifests.yaml" 2>/dev/null
fi

if has_stage keycloak-dh; then
  say "[keycloak-dh] Keycloak の CR と設定 (DH)"
  ocs DH get keycloak,keycloakrealmimport -A -o yaml > "$OUT/keycloak-crs.yaml" 2>/dev/null
  ocs DH get cm,secret -n "$NS_KC" -o yaml > "$OUT/keycloak-cm-secret.yaml" 2>/dev/null
  ok "保存しました"
fi

if has_stage sites; then
  for s in A B C; do
    has_site "$s" || continue
    say "===== サイト $s ====="; d="$OUT/$s"; mkdir -p "$d"
    pod="$(ocs "$s" -n "$NS_DEMO" get pods -l postgres-operator.crunchydata.com/role=master -o name 2>/dev/null | head -1 | cut -d/ -f2)"
    pg_dump_to "$s" "$NS_DEMO" "$pod" pgo "$d/droneshopdb-all.sql.gz" "droneshopdb"
    pg_dump_to "$s" "$NS_DEMO" lakekeeper-lakekeeper-pg-0 env "$d/lakekeeper-pg-all.sql.gz" "Lakekeeper DB"
    pg_dump_to "$s" "$NS_KC" deploy/keycloak-pgsql env "$d/keycloak-pg-all.sql.gz" "Keycloak DB"
    tar_from "$s" "$NS_DEMO" dataproducts-minio /export "$d/minio-export.tar.gz" "MinIO"
    for ns in "$NS_DEMO" "$NS_KC" quarkusdroneshop-cicd; do
      ocs "$s" get cm,secret,deploy,sts,svc,route,pvc,kafka,kafkatopic,kafkauser,kafkamirrormaker2,kafkaconnect,kafkaconnector,flinkdeployment,flinksessionjob,postgrescluster,application,cronjob -n "$ns" -o yaml > "$d/$ns.yaml" 2>/dev/null
    done
    ocs "$s" get application,appproject -n openshift-gitops -o yaml > "$d/argocd.yaml" 2>/dev/null
    ok "設定の YAML を保存しました"
  done
fi

cat > "$OUT/README.md" <<EOF
# DH と A・B・C のバックアップ ($(date +%Y-%m-%d))

**Secret を含む。外へ出さない。git に入れない。** 戻すのは script/restore-from-backup.sh --backup <このフォルダ>。

| 場所 | 内容 |
|---|---|
| openmetadata/ | mysql-all.sql.gz、secret.yaml (暗号鍵。先に戻す)、設定の YAML |
| rhdh/ | postgres-all.sql.gz (backstage_plugin_* の DB)、Backstage CR、設定、Secret |
| console/ | data.tar.gz (/data: 提案の履歴、フィードバック、台帳)、manifests.yaml |
| keycloak-*.yaml | DH の Keycloak の CR、ConfigMap、Secret |
| {A,B,C}/ | droneshopdb / keycloak / lakekeeper の pg_dumpall、minio-export.tar.gz (Lakekeeper の DB と一組で戻す)、namespace ごとの YAML |

保存していない: Kafka のトピックの中身、Apicurio のスキーマ (Git の schema/ から)、OpenSearch の索引 (戻したあとに再構築)、CI の PVC。
EOF
echo
echo "合計: $(du -sh "$OUT" | cut -f1)  ($OUT)"
if [ "$FAILED" -gt 0 ]; then echo -e "${RED}失敗が ${FAILED} 件あります。上の出力を確認してください。${RESET}"; exit 1; fi
# 全部の段階と全部のサイトを取れた回だけ、構築と復元が使う印を置く
if [ "$ONLY" = "om,rhdh,console,keycloak-dh,sites" ] && [ "$SITES" = "A,B,C" ]; then : > "$OUT/.complete"; fi
echo -e "${GREEN}すべて保存しました。別のディスクかクラウドにも複製してください (Secret を含みます)。${RESET}"
