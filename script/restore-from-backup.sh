#!/bin/bash
# =============================================================================
# Script Name: restore-from-backup.sh
# Description: クラスタを作り直したあとに、バックアップ (backup-dh-export/ など) から、データを戻す。
#   バックアップは、DH の OpenMetadata / Developer Hub / Console と、A・B・C の Postgres / MinIO。
#
# 前提 (このスクリプトは、アプリの「器」を作らない。先に、各 deploy を済ませておくこと):
#   DH  : openmetadata.sh deploy / developer-hub.sh / datamesh-console.sh deploy
#   A,B,C: ocpdeploy.sh などで、droneshopdb (PGO)、keycloak、lakekeeper、dataproducts-minio が起動している
#
# 段階 (--only で選ぶ。既定は、keycloak 以外のすべて。この順に実行する):
#   om-secrets   OpenMetadata の暗号鍵などの Secret を戻す      (DB より先。fernet 鍵が違うと復号できない)
#   om           OpenMetadata の MySQL (openmetadata_db だけ) を戻し、openmetadata を再起動
#   rhdh         Developer Hub の PostgreSQL (backstage_plugin_*) を戻し、Backstage を再起動
#   console      Console の /data を、PVC に戻す
#   minio        各サイトの MinIO の実データを、PVC に戻す      (lakekeeper と必ず一組)
#   lakekeeper   各サイトの Lakekeeper の DB を戻す
#   droneshopdb  各サイトの業務 DB (PGO) を戻す
#   keycloak     各サイトの Keycloak の DB を戻し、keycloak-0 を再起動
#                (--only で指定したときだけ。管理者パスワードが古い値に戻り、新しいクラスタの Secret と合わなくなる)
#
# 既定は「計画の表示」のみで、何も変更しない。実際に戻すときだけ --apply を付け、確認で "restore" と入力する。
#
# Usage:
#   ./restore-from-backup.sh                              # 計画を表示 (変更なし)
#   ./restore-from-backup.sh --apply                      # 確認のうえ、keycloak 以外を戻す
#   ./restore-from-backup.sh --apply --only minio,lakekeeper --sites B
#   ./restore-from-backup.sh --backup /path/to/backup-dh-export
#
# 環境変数 (既定値あり):
#   BACKUP_DIR              バックアップのフォルダ (既定: ../../backup-dh-export。--backup でも指定できる)
#   KUBECONFIG_A/_B/_C/_DH  各サイトの kubeconfig (既定: ../.droneshop/kubeconfig-X)。現在の oc コンテキストは変更しない
#   HELPER_IMAGE            PVC に書くための一時 Pod のイメージ (既定: registry.access.redhat.com/ubi9/ubi)
#
# 注意:
#   - 戻す先の DB は、いったん DROP DATABASE ... WITH (FORCE) で消してから、ダンプを流し込む。
#     戻す先に、新しいデータがあれば、失われる。--apply の確認が、その合意になる。
#   - Postgres のダンプは、ロールのパスワード (ALTER ROLE ... PASSWORD) の行を除いて流す。
#     新しいクラスタの Secret のパスワードと、食い違わないようにするため。
#     ロール自体は、無ければ、パスワードなしで作られる。アプリ側の Secret と合っているか、あとで確認すること。
#   - MySQL (OpenMetadata) は、mysql システム DB を戻さない (ユーザー・権限は新しいまま)。openmetadata_db だけを戻す。
#   - Kafka のトピック、Apicurio のスキーマ、OpenSearch の索引は、バックアップに無い。
#       スキーマ : datamesh-dataproducts の register-schemas (ArgoCD の Sync) で登録し直す
#       索引     : OpenMetadata を戻したあと、検索インデックスを再構築する (Settings > Search、または openmetadata.sh)
#   - A・B・C の Secret/ConfigMap の YAML は、参照用に保存してあるだけで、自動では戻さない。
# =============================================================================
set -uo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/colors.sh"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/lib/backup-dir.sh"
KC_DIR="$HERE/../.droneshop"
# macOS の bash 3.2 でも動くよう、連想配列は使わない
kc_of() { case "$1" in
  A) echo "${KUBECONFIG_A:-$KC_DIR/kubeconfig-A}" ;; B) echo "${KUBECONFIG_B:-$KC_DIR/kubeconfig-B}" ;;
  C) echo "${KUBECONFIG_C:-$KC_DIR/kubeconfig-C}" ;; DH) echo "${KUBECONFIG_DH:-$KC_DIR/kubeconfig-DH}" ;; esac; }
BACKUP_DIR="${BACKUP_DIR:-$(latest_backup_dir "$HERE/../../backup-dh-export")}"
HELPER_IMAGE="${HELPER_IMAGE:-registry.access.redhat.com/ubi9/ubi}"
# macOS の awk / sed は、UTF-8 のロケールだとダンプの中のバイナリで途中終了する (MySQL の抽出が切れた)
export LC_ALL=C

NS_DEMO="${DEMO_NS:-quarkusdroneshop-demo}"; NS_KC="keycloak"; NS_OM="openmetadata"; NS_RHDH="quarkusdroneshop-rhdh"; NS_CON="datamesh-console"

ALL_STAGES="om-secrets,om,rhdh,console,minio,lakekeeper,droneshopdb,keycloak"
APPLY=false; ASSUME_YES=false; ONLY="${ALL_STAGES%,keycloak}"; SITES="A,B,C"
FAILED=0

usage() { sed -n '2,/^# ====/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' | sed '$d'; exit "${1:-0}"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=true ;;
    --yes) ASSUME_YES=true ;;
    --only) ONLY="${2:-}"; shift ;;
    --sites) SITES="${2:-}"; shift ;;
    --backup) BACKUP_DIR="${2:-}"; shift ;;
    -h|--help) usage 0 ;;
    *) echo "不明な引数: $1" >&2; usage 1 ;;
  esac
  shift
done

has_stage() { [[ ",$ONLY," == *",$1,"* ]]; }
has_site()  { [[ ",$SITES," == *",$1,"* ]]; }
say()  { echo -e "${BLUE}$*${RESET}"; }
ok()   { echo -e "${GREEN}  $*${RESET}"; }
warn() { echo -e "${YELLOW}  $*${RESET}"; }
fail() { echo -e "${RED}  $*${RESET}"; FAILED=$((FAILED + 1)); }
# oc は、サイトごとの kubeconfig で実行する (現在のコンテキストを変えない)
ocs() { local s="$1"; shift; oc --kubeconfig "$(kc_of "$s")" "$@"; }
run() { if $APPLY; then "$@"; else echo "  [計画] $*"; fi; }
need_file() { if [ -r "$1" ]; then ok "ある: ${1#$BACKUP_DIR/} ($(du -h "$1" | cut -f1))"; else fail "無い: $1"; return 1; fi; }

# --- Postgres ---------------------------------------------------------------
# psql_in <site> <ns> <target> <mode>   標準入力の SQL を、psql に渡す。mode: pgo | env (POSTGRES_PASSWORD の環境変数)
psql_in() {
  local s="$1" ns="$2" tgt="$3" mode="$4"; shift 4
  if [ "$mode" = pgo ]; then
    ocs "$s" -n "$ns" exec -i "$tgt" -c database -- psql -q -U postgres -d postgres "$@"
  else
    ocs "$s" -n "$ns" exec -i "$tgt" -- sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" psql -q -U "${POSTGRES_USER:-postgres}" -d postgres "$@"' sh "$@"
  fi
}
pgo_master() { ocs "$1" -n "$NS_DEMO" get pods -l postgres-operator.crunchydata.com/role=master -o name 2>/dev/null | head -1 | cut -d/ -f2; }

# pg_restore_dump <site> <ns> <target> <mode> <dump.sql.gz> <label>
pg_restore_dump() {
  local s="$1" ns="$2" tgt="$3" mode="$4" dump="$5" label="$6"
  need_file "$dump" || return 1
  local dbs; dbs="$(gzip -dc "$dump" | sed -nE 's/^CREATE DATABASE ("[^"]+"|[^ ]+) .*/\1/p')"
  echo "  戻す DB: $(echo "$dbs" | tr -d '"' | paste -sd' ' -)"
  if ! $APPLY; then echo "  [計画] 上の DB を DROP (FORCE) → ダンプを流し込む (ロールのパスワード行は除く) → $label"; return 0; fi
  [ -n "$tgt" ] || { fail "$label: 接続先の Pod が見つからない"; return 1; }
  local d
  for d in $dbs; do
    echo "DROP DATABASE IF EXISTS $d WITH (FORCE);" | psql_in "$s" "$ns" "$tgt" "$mode" >/dev/null 2>&1 \
      || warn "DROP できなかった: $d (無ければ問題なし)"
  done
  local log; log="$(mktemp)"
  gzip -dc "$dump" | sed -E '/^ALTER ROLE .* PASSWORD /d' | psql_in "$s" "$ns" "$tgt" "$mode" >/dev/null 2>"$log"
  local errs; errs="$(grep -c 'ERROR:' "$log" || true)"
  local real; real="$(grep 'ERROR:' "$log" | grep -vc 'already exists' || true)"
  if [ "${real:-0}" -gt 0 ]; then
    warn "$label: エラー ${real} 件 (既存の ${errs} 件のうち「already exists」を除く)。先頭の数件:"
    grep 'ERROR:' "$log" | grep -v 'already exists' | head -5 | sed 's/^/      /'
  else
    ok "$label: 戻しました (「already exists」だけのエラー ${errs} 件は、無視してよい)"
  fi
  rm -f "$log"
}

# Lakekeeper の DB は、暗号鍵 (Secret) とそろえないと、接続情報を復号できない (SecretFetchError)。鍵の値は表示しない
LK_KEY_SECRET=dataproducts-lakekeeper-postgres-encryption
lk_key_restore() { # <site>
  local s="$1" f="$BACKUP_DIR/$1/$NS_DEMO.yaml" patch
  need_file "$f" || return 1
  patch="$(mktemp)"
  python3 - "$f" "$LK_KEY_SECRET" > "$patch" <<'PY' || { rm -f "$patch"; fail "Lakekeeper ($s): 鍵を読めない (DB は変えていません)"; return 1; }
import json, sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    for i in (d or {}).get("items", [d] if d else []):
        if i.get("kind") == "Secret" and i["metadata"]["name"] == sys.argv[2]:
            print(json.dumps({"data": {"encryptionKey": i["data"]["encryptionKey"]}})); sys.exit(0)
sys.exit(1)
PY
  if ! $APPLY; then echo "  [計画] Secret $LK_KEY_SECRET の暗号鍵を、バックアップのものにする"; rm -f "$patch"; return 0; fi
  if ocs "$s" -n "$NS_DEMO" patch secret "$LK_KEY_SECRET" --type=merge --patch-file "$patch" >/dev/null; then
    rm -f "$patch"; ok "Lakekeeper ($s): 暗号鍵を戻しました"
  else rm -f "$patch"; fail "Lakekeeper ($s): 鍵を戻せない (DB は変えていません)"; return 1; fi
}
lk_restart() { # <site>
  $APPLY || return 0
  ocs "$1" -n "$NS_DEMO" rollout restart deploy/dataproducts-lakekeeper >/dev/null \
    && ocs "$1" -n "$NS_DEMO" rollout status deploy/dataproducts-lakekeeper --timeout=300s >/dev/null \
    && ok "Lakekeeper ($1): 再起動しました" || fail "Lakekeeper ($1): 再起動できない"
}

# 戻した Lakekeeper の DB は、以前の MinIO のパスワードを持つ。Secret もそろえないと、S3 が 403 になる。値は表示しない
MINIO_SECRET=dataproducts-minio-auth
minio_cred_restore() { # <site>
  local s="$1" f="$BACKUP_DIR/$1/$NS_DEMO.yaml" patch d
  need_file "$f" || return 1
  patch="$(mktemp)"
  python3 - "$f" "$MINIO_SECRET" > "$patch" <<'PY' || { rm -f "$patch"; fail "MinIO ($s): パスワードを読めない"; return 1; }
import json, sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    for i in (d or {}).get("items", [d] if d else []):
        if i.get("kind") == "Secret" and i["metadata"]["name"] == sys.argv[2]:
            print(json.dumps({"data": {k: i["data"][k] for k in ("rootUser", "rootPassword")}})); sys.exit(0)
sys.exit(1)
PY
  if ! $APPLY; then echo "  [計画] Secret $MINIO_SECRET を、バックアップのものにして、MinIO・Trino・Flink を再起動する"; rm -f "$patch"; return 0; fi
  ocs "$s" -n "$NS_DEMO" patch secret "$MINIO_SECRET" --type=merge --patch-file "$patch" >/dev/null \
    || { rm -f "$patch"; fail "MinIO ($s): Secret を戻せない"; return 1; }
  rm -f "$patch"
  for d in dataproducts-minio trino-coordinator trino-worker dataproducts-flink dataproducts-flink-taskmanager; do
    ocs "$s" -n "$NS_DEMO" rollout restart "deploy/$d" >/dev/null \
      && ocs "$s" -n "$NS_DEMO" rollout status "deploy/$d" --timeout=600s >/dev/null \
      || { fail "MinIO ($s): $d を再起動できない"; return 1; }
  done
  ok "MinIO ($s): パスワードを戻し、MinIO・Trino・Flink を再起動しました"
}

# --- PVC へ tar を戻す --------------------------------------------------------
# pvc_restore <site> <ns> <pvc> <mountdir> <tar.gz> <deployment>
pvc_restore() {
  local s="$1" ns="$2" pvc="$3" mnt="$4" tgz="$5" dep="$6"
  need_file "$tgz" || return 1
  if ! $APPLY; then echo "  [計画] $dep を 0 に → 一時 Pod で $pvc ($mnt) に展開 → $dep を元のレプリカ数に"; return 0; fi
  local rep; rep="$(ocs "$s" -n "$ns" get deploy "$dep" -o jsonpath='{.spec.replicas}' 2>/dev/null || echo 1)"; rep="${rep:-1}"
  ocs "$s" -n "$ns" scale deploy "$dep" --replicas=0 >/dev/null || { fail "$dep を止められない"; return 1; }
  ocs "$s" -n "$ns" wait --for=delete pod -l "app.kubernetes.io/name=$dep" --timeout=120s >/dev/null 2>&1 || sleep 15
  local helper="restore-helper-$$"
  cat <<EOF | ocs "$s" -n "$ns" apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: $helper}
spec:
  restartPolicy: Never
  containers:
  - name: h
    image: $HELPER_IMAGE
    command: ["sleep", "3600"]
    volumeMounts: [{name: d, mountPath: $mnt}]
  volumes: [{name: d, persistentVolumeClaim: {claimName: $pvc}}]
EOF
  if ocs "$s" -n "$ns" wait --for=condition=Ready pod/$helper --timeout=180s >/dev/null 2>&1; then
    if ocs "$s" -n "$ns" exec -i $helper -- tar -xzf - -C "$mnt" < "$tgz"; then ok "$pvc に展開しました"; else fail "$pvc への展開に失敗"; fi
  else fail "一時 Pod が起動しない (イメージを取得できない可能性。HELPER_IMAGE を確認)"; fi
  ocs "$s" -n "$ns" delete pod $helper --wait=false >/dev/null 2>&1
  ocs "$s" -n "$ns" scale deploy "$dep" --replicas="$rep" >/dev/null && ok "$dep を ${rep} に戻しました"
}

# --- 計画 / 確認 ---------------------------------------------------------------
say "バックアップ: $BACKUP_DIR"
[ -d "$BACKUP_DIR" ] || { echo -e "${RED}バックアップのフォルダが無い${RESET}"; exit 1; }
say "段階: $ONLY / サイト: $SITES / モード: $($APPLY && echo 実行 || echo 計画のみ)"
if $APPLY && ! $ASSUME_YES; then
  echo -e "${YELLOW}戻す先の DB は DROP され、PVC には上書きされます。続けるには \"restore\" と入力してください:${RESET}"
  read -r ans; [ "$ans" = "restore" ] || { echo "中止しました"; exit 1; }
fi
for s in DH A B C; do
  if { [ "$s" = DH ] || has_site "$s"; } && ! ocs "$s" whoami >/dev/null 2>&1; then
    warn "$s: oc にログインできていない (kubeconfig: $(kc_of "$s"))"; $APPLY && exit 1
  fi
done

# --- DH --------------------------------------------------------------------
if has_stage om-secrets; then
  say "[om-secrets] OpenMetadata の Secret (暗号鍵など)"
  f="$BACKUP_DIR/openmetadata/secret.yaml"; need_file "$f" && {
    names="openmetadata-fernetkey-secret openmetadata-jwt-secret openmetadata-authentication-secret openmetadata-authorizer-secret"
    echo "  戻す Secret: $names"
    if $APPLY; then
      python3 - "$f" $names <<'PY' | ocs DH -n "$NS_OM" apply -f - >/dev/null && ok "Secret を適用しました" || fail "Secret の適用に失敗"
import json, sys
try:
    import yaml
    d = yaml.safe_load(open(sys.argv[1]))
except ImportError:
    sys.exit("PyYAML が必要です (pip install pyyaml)")
want = set(sys.argv[2:])
items = []
for it in d["items"]:
    if it["metadata"]["name"] in want:
        m = it["metadata"]
        it["metadata"] = {"name": m["name"], "namespace": m.get("namespace"), "labels": m.get("labels", {})}
        items.append(it)
print(json.dumps({"apiVersion": "v1", "kind": "List", "items": items}))
PY
    fi; }
fi

# mysqldump 全体から openmetadata_db の部分を取り出す。gzip/awk の失敗や、途中で切れたダンプは失敗にする
om_extract() { # <dump.gz> <out>
  # 先頭の設定 (FOREIGN_KEY_CHECKS=0、SET NAMES など) も残す。無いと、外部キーの順序で失敗する
  gzip -dc "$1" | awk 'BEGIN{p=1} /^-- Current Database: `/{p = ($0 ~ /`openmetadata_db`/)} p' > "$2"
  local st=("${PIPESTATUS[@]}")
  [ "${st[0]}" = 0 ] && [ "${st[1]}" = 0 ] && grep -q '^CREATE TABLE' "$2" \
    && gzip -dc "$1" | tail -3 | grep -q '^-- Dump completed'
}

# 展開すると数百 MB になり、手元から流し込むと API の接続が切れる。圧縮して Pod に送り (照合する)、
# Pod の中で流し込んで、終了コードを待つ (待っている間に接続が切れても、流し込みは続く)
om_import() { # <sql>
  local gz="$1.gz" sum remote i rc
  gzip -c "$1" > "$gz" || return 1
  # Linux (Runner のコンテナ) には shasum が無い。macOS には sha256sum が無いことがある
  if command -v sha256sum >/dev/null 2>&1; then sum="$(sha256sum "$gz" | awk '{print $1}')"
  else sum="$(shasum -a 256 "$gz" | awk '{print $1}')"; fi
  for i in 1 2 3; do
    ocs DH -n "$NS_OM" exec -i mysql-84-0 -- sh -c 'cat > /tmp/om.sql.gz' < "$gz"
    remote="$(ocs DH -n "$NS_OM" exec mysql-84-0 -- sha256sum /tmp/om.sql.gz | awk '{print $1}')"
    [ "$remote" = "$sum" ] && break
  done
  rm -f "$gz"
  [ "$remote" = "$sum" ] || { warn "ダンプを Pod に送れない"; return 1; }
  ocs DH -n "$NS_OM" exec mysql-84-0 -- sh -c 'rm -f /tmp/om.rc /tmp/om.err
    nohup sh -c "gzip -dc /tmp/om.sql.gz | mysql -uroot -p\"\$(cat $MYSQL_ROOT_PASSWORD_FILE)\" 2>/tmp/om.err; echo \$? > /tmp/om.rc" >/dev/null 2>&1 &' || return 1
  echo "  Pod の中で流し込み中 (数分かかります)"
  for i in $(seq 1 "${OM_IMPORT_TRIES:-360}"); do
    rc="$(ocs DH -n "$NS_OM" exec mysql-84-0 -- cat /tmp/om.rc 2>/dev/null)"
    [ -n "$rc" ] && break
    sleep "${OM_IMPORT_INTERVAL:-5}"
  done
  [ "$rc" = 0 ] || ocs DH -n "$NS_OM" exec mysql-84-0 -- sh -c 'grep -v "Using a password" /tmp/om.err | head -5'
  [ -z "$rc" ] || ocs DH -n "$NS_OM" exec mysql-84-0 -- rm -f /tmp/om.sql.gz /tmp/om.rc /tmp/om.err
  [ "$rc" = 0 ]
}

# 検索インデックスは DB を戻すと合わなくなるので、起動を待って作り直す
om_reindex() {
  ocs DH -n "$NS_OM" rollout status deploy/openmetadata --timeout=900s >/dev/null || return 1
  ocs DH -n "$NS_OM" exec deploy/openmetadata -- /opt/openmetadata/bootstrap/openmetadata-ops.sh reindex >/dev/null 2>&1
}

if has_stage om; then
  say "[om] OpenMetadata の MySQL (openmetadata_db)"
  f="$BACKUP_DIR/openmetadata/mysql-all.sql.gz"; need_file "$f" && {
    if $APPLY; then
      tmp="$(mktemp)"
      if ! om_extract "$f" "$tmp"; then fail "openmetadata_db のダンプを取り出せない (何も変更していません)"; rm -f "$tmp"; else
      echo "  openmetadata_db のダンプ: $(wc -l < "$tmp" | tr -d ' ') 行"
      ocs DH -n "$NS_OM" scale deploy openmetadata --replicas=0 >/dev/null
      ocs DH -n "$NS_OM" exec mysql-84-0 -- sh -c 'mysql -uroot -p"$(cat $MYSQL_ROOT_PASSWORD_FILE)" -e "DROP DATABASE IF EXISTS openmetadata_db" 2>/dev/null'
      local_ok=false; if om_import "$tmp"; then ok "openmetadata_db を戻しました"; local_ok=true; else fail "MySQL への流し込みに失敗"; fi
      rm -f "$tmp"
      ocs DH -n "$NS_OM" scale deploy openmetadata --replicas=1 >/dev/null && ok "openmetadata を起動しました"
      if $local_ok; then
        echo "  起動を待って、検索インデックスを再構築します"
        if om_reindex; then ok "検索インデックスを再構築しました"; else warn "再構築できませんでした。OpenMetadata の Settings > Search から実行してください"; fi
      fi
      fi
    else echo "  [計画] openmetadata を 0 に → openmetadata_db を DROP → mysql-all の openmetadata_db 部分だけを流し込む → 1 に戻す"; fi; }
fi

if has_stage rhdh; then
  say "[rhdh] Developer Hub の PostgreSQL"
  pg_restore_dump DH "$NS_RHDH" backstage-psql-developer-hub-0 env "$BACKUP_DIR/rhdh/postgres-all.sql.gz" "Developer Hub"
  # developer-hub.sh deploy の自動復元が、もう一度上書きしないように、DB の PVC に印を付ける
  if $APPLY; then ocs DH -n "$NS_RHDH" annotate pvc data-backstage-psql-developer-hub-0 --overwrite rhdh-data-restored=postgres-all.sql.gz >/dev/null 2>&1 || warn "復元済みの印を付けられなかった (次の deploy で、もう一度復元される)"; fi
  if $APPLY; then ocs DH -n "$NS_RHDH" rollout restart deploy -l app.kubernetes.io/name=backstage >/dev/null 2>&1 \
      && ok "Backstage を再起動しました" || warn "Backstage の再起動は、手で行ってください (oc rollout restart deploy -n $NS_RHDH)"; fi
fi

if has_stage console; then
  say "[console] Console の /data"
  pvc_restore DH "$NS_CON" datamesh-console-data /data "$BACKUP_DIR/console/data.tar.gz" datamesh-console
fi

# --- A, B, C ---------------------------------------------------------------
for s in A B C; do
  has_site "$s" || continue
  say "===== サイト $s ====="
  if has_stage minio; then
    say "[minio $s]"; pvc_restore "$s" "$NS_DEMO" dataproducts-minio /export "$BACKUP_DIR/$s/minio-export.tar.gz" dataproducts-minio
  fi
  if has_stage lakekeeper; then
    say "[lakekeeper $s]"; lk_key_restore "$s" && pg_restore_dump "$s" "$NS_DEMO" lakekeeper-lakekeeper-pg-0 env "$BACKUP_DIR/$s/lakekeeper-pg-all.sql.gz" "Lakekeeper ($s)" && lk_restart "$s" && minio_cred_restore "$s"
  fi
  if has_stage droneshopdb; then
    say "[droneshopdb $s]"; pg_restore_dump "$s" "$NS_DEMO" "$($APPLY && pgo_master "$s")" pgo "$BACKUP_DIR/$s/droneshopdb-all.sql.gz" "droneshopdb ($s)"
  fi
  if has_stage keycloak; then
    say "[keycloak $s]"; pg_restore_dump "$s" "$NS_KC" deploy/keycloak-pgsql env "$BACKUP_DIR/$s/keycloak-pg-all.sql.gz" "Keycloak ($s)"
    $APPLY && { ocs "$s" -n "$NS_KC" delete pod keycloak-0 --wait=false >/dev/null 2>&1 && ok "keycloak-0 を再起動しました"; }
  fi
done

# Lakekeeper を戻したサイトは、データプロダクトを Sync する (SYNC_DATAPRODUCTS=0 で飛ばす)
if $APPLY && has_stage lakekeeper && [ "${SYNC_DATAPRODUCTS:-1}" = 1 ] && [ "$FAILED" = 0 ]; then
  # ジョブの確認の待ちは、全サイトの Sync の後に 1 回だけ
  recheck="$(mktemp)"
  for s in A B C; do
    has_site "$s" || continue
    say "[dataproducts-sync $s]"
    KUBECONFIG="$(kc_of "$s")" SYNC_RECHECK_FILE="$recheck" \
      "$(dirname "${BASH_SOURCE[0]}")/dataproducts-sync.sh" "$s" || fail "データプロダクトの Sync ($s)"
  done
  if [ -s "$recheck" ]; then
    say "[dataproducts-check]"
    "$(dirname "${BASH_SOURCE[0]}")/dataproducts-sync.sh" recheck "$recheck" || fail "データプロダクトのジョブの確認"
  fi
  command rm -f "$recheck"
fi

echo
if ! $APPLY; then echo -e "${YELLOW}これは計画の表示です。実際に戻すには --apply を付けてください。${RESET}"; exit 0; fi
if [ "$FAILED" -gt 0 ]; then echo -e "${RED}失敗が ${FAILED} 件あります。上の出力を確認してください。${RESET}"; exit 1; fi
cat <<'EOF'
完了しました。このあと、確認してください:
  1. OpenMetadata を開き、検索できることを確認する
  2. A・B・C の ArgoCD で、データプロダクトの Application が Synced であることを確認する
  3. Developer Hub、Console、Keycloak にログインできること
  4. A・B・C の Lakekeeper で、Iceberg のテーブルが見えること
EOF
