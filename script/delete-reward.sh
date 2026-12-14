#!/bin/bash
# =============================================================================
# Script Name: delete-reward.sh
# Description: reward アプリに関するリソースを、すべて一括で削除する。
#   1. Git リポジトリ        GitHub の quarkusdroneshop/quarkusdroneshop-reward (gh CLI)
#   2. Developer Hub         カタログの reward コンポーネントとその登録元 Location (カタログ API)
#   3. Kafka トピック        B サイトの rewards / reward-points-granted と、A・C サイトのミラー
#                            (shop-bsite.<トピック>)。ミラー削除中は MirrorMaker2 を一時停止する
#   4. Console               DH の datamesh-console に登録したアプリ・トピック (登録 API)
#   5. OpenShift             B サイトの Deployment / Service / Route / HPA 等 (quarkusdroneshop-demo) と、
#                            ビルド系 (BuildConfig / ImageStream / Pipeline / PipelineRun / PVC: quarkusdroneshop-cicd)
#   6. OpenMetadata          reward 関連トピックを完全削除し、検索インデックスを再構築する
#
# 既定は「計画の表示」のみで、何も変更しない (読み取りだけ行い、削除コマンドを表示する)。
# 実際に消すときだけ --apply を付け、確認で "reward" と入力する。
#
# Usage:
#   ./delete-reward.sh                    # 計画を表示 (変更なし)
#   ./delete-reward.sh --apply            # 確認のうえ削除
#   ./delete-reward.sh --apply --yes      # 確認なしで削除
#   ./delete-reward.sh --skip git,rhdh    # 指定の段階を飛ばす (git,rhdh,topics,console,openshift,om)
#
# 認証情報 (値は画面に出さない。無い段階は案内を出して飛ばす):
#   Developer Hub : export RHDH_TOKEN=...   (Backstage のユーザートークン。カタログ API の削除権限が必要)
#   OpenMetadata  : export OM_TOKEN=...     (bot または管理者の JWT)  ※ read -s OM_TOKEN; export OM_TOKEN
#   Console       : 不要 (DH クラスタの Secret datamesh-console-apps から実行時に取得する)
#   GitHub        : gh auth login 済みで、delete_repo 権限があること (gh auth refresh -h github.com -s delete_repo)
#
# 環境変数 (既定値あり):
#   KUBECONFIG_A / _B / _C / _DH   各サイトの kubeconfig (既定: ../.droneshop/kubeconfig-X)。
#                                  現在の oc コンテキストは変更しない (oc --kubeconfig で都合をつける)
#   RHDH_URL     Developer Hub の URL (既定: DH クラスタの Route backstage-developer-hub から取得)
#   OM_HOST      OpenMetadata の URL (既定: DH クラスタの Route openmetadata から取得)
#   GITHUB_REPO  既定: quarkusdroneshop/quarkusdroneshop-reward
#   REWARD_TOPICS 既定: "rewards reward-points-granted"
#
# 注意:
#   - 削除は元に戻せない (GitHub リポジトリ、OpenMetadata の hard delete、Kafka トピックのデータ)。
#   - OpenMetadata は、トピック名の完全一致だけを対象にする。部分一致で絞ると、無関係な
#     rewards-display 等まで消える (過去に誤削除した)。
#   - MirrorMaker2 の topicsPattern に rewards が残る限り、B サイトに rewards がある間はミラーが再作成される。
# =============================================================================
set -uo pipefail

RED="\033[31m"; GREEN="\033[32m"; BLUE="\033[34m"; YELLOW="\033[33m"; RESET="\033[0m"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KC_DIR="$HERE/../.droneshop"
KC_A="${KUBECONFIG_A:-$KC_DIR/kubeconfig-A}"; KC_B="${KUBECONFIG_B:-$KC_DIR/kubeconfig-B}"
KC_C="${KUBECONFIG_C:-$KC_DIR/kubeconfig-C}"; KC_DH="${KUBECONFIG_DH:-$KC_DIR/kubeconfig-DH}"

APP="reward"
APP_LABEL="app.kubernetes.io/instance=quarkusdroneshop-${APP}"
NS_DEMO="quarkusdroneshop-demo"; NS_CICD="quarkusdroneshop-cicd"
GITHUB_REPO="${GITHUB_REPO:-quarkusdroneshop/quarkusdroneshop-reward}"
read -r -a TOPICS <<< "${REWARD_TOPICS:-rewards reward-points-granted}"
MM2_NAME="mm2-extended"
MIRROR_PREFIX="shop-bsite."

APPLY=false; ASSUME_YES=false; SKIP=","
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=true ;;
    --yes|-y) ASSUME_YES=true ;;
    --skip) shift; SKIP=",${1:-},"; ;;
    -h|--help) sed -n 2,45p "$0"; exit 0 ;;
    *) echo -e "${RED}不明なオプション: $1${RESET}" >&2; exit 1 ;;
  esac
  shift
done
skipped() { [[ "$SKIP" == *",$1,"* ]]; }

# 変更を伴うコマンドは run() 経由で実行する。--apply が無ければ表示だけ。
run() {
  echo -e "${BLUE}\$ $*${RESET}"
  [ "$APPLY" = true ] || return 0
  "$@"
}
oc_() { local kc="$1"; shift; oc --kubeconfig="$kc" --request-timeout=30s "$@"; }
have_kc() { [ -f "$1" ] && oc_ "$1" whoami &>/dev/null; }
step() { echo; echo -e "${BLUE}[$1] $2${RESET}"; }

command -v oc >/dev/null || { echo -e "${RED}oc が必要です${RESET}" >&2; exit 1; }
command -v curl >/dev/null || { echo -e "${RED}curl が必要です${RESET}" >&2; exit 1; }
command -v python3 >/dev/null || { echo -e "${RED}python3 が必要です${RESET}" >&2; exit 1; }

echo "###################################"
echo " reward 一括削除 ($([ "$APPLY" = true ] && echo '実行' || echo '計画の表示のみ'))"
echo "###################################"
echo "  Git          : ${GITHUB_REPO}"
echo "  Developer Hub: カタログの ${APP} (コンポーネントと登録元 Location)"
echo "  Kafka トピック: ${TOPICS[*]} (B) / ${MIRROR_PREFIX}<トピック> (A, C)"
echo "  Console      : アプリ ${APP}、登録済みトピック"
echo "  OpenShift    : B サイトの ${APP} (${NS_DEMO}, ${NS_CICD})"
echo "  OpenMetadata : トピック ${TOPICS[*]} とそのミラー"
[ "$SKIP" != "," ] && echo "  飛ばす段階   : ${SKIP//,/ }"
if [ "$APPLY" = true ] && [ "$ASSUME_YES" != true ]; then
  echo
  read -rp "元に戻せません。続行するには ${APP} と入力してください: " ANS
  [ "$ANS" = "$APP" ] || { echo -e "${YELLOW}中止しました。${RESET}"; exit 0; }
fi

# ---------------------------------------------------------------------------
# 1. Git リポジトリ
# ---------------------------------------------------------------------------
if ! skipped git; then
  step 1/6 "GitHub: ${GITHUB_REPO}"
  if ! command -v gh >/dev/null; then echo -e "${YELLOW}gh が無いので飛ばします。${RESET}"
  elif ! gh auth status &>/dev/null; then echo -e "${YELLOW}gh が未認証です (gh auth login)。飛ばします。${RESET}"
  elif ! gh repo view "$GITHUB_REPO" &>/dev/null; then echo -e "${YELLOW}リポジトリは存在しません。飛ばします。${RESET}"
  else run gh repo delete "$GITHUB_REPO" --yes
  fi
fi

# ---------------------------------------------------------------------------
# 2. Developer Hub (Backstage カタログ API)
# ---------------------------------------------------------------------------
if ! skipped rhdh; then
  step 2/6 "Developer Hub: カタログから ${APP} を削除"
  RHDH_URL="${RHDH_URL:-}"
  if [ -z "$RHDH_URL" ] && have_kc "$KC_DH"; then
    h=$(oc_ "$KC_DH" get route -A -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.host}{"\n"}{end}' 2>/dev/null | awk '$1 ~ /backstage|developer-hub|rhdh/ {print $2; exit}')
    [ -n "$h" ] && RHDH_URL="https://$h"
  fi
  if [ -z "${RHDH_TOKEN:-}" ] || [ -z "$RHDH_URL" ]; then
    echo -e "${YELLOW}RHDH_TOKEN (または RHDH_URL) が無いので、自動削除は飛ばします。手動の手順:${RESET}"
    echo "  Developer Hub > Catalog > '${APP}' (または quarkusdroneshop-${APP}) > ︙ > Unregister entity"
  else
    python3 - "$RHDH_URL" "$APPLY" "$APP" <<'PY'
import json, os, ssl, sys, urllib.request, urllib.parse
base, apply, app = sys.argv[1].rstrip("/"), sys.argv[2] == "true", sys.argv[3]
tok = os.environ["RHDH_TOKEN"]; ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
def call(method, path):
    r = urllib.request.Request(base + path, method=method, headers={"Authorization": "Bearer " + tok})
    try:
        with urllib.request.urlopen(r, timeout=20, context=ctx) as f: return f.status, f.read()
    except urllib.error.HTTPError as e: return e.code, b""
    except Exception as e: return 0, str(e).encode()
names = {app, "quarkusdroneshop-" + app}
found = False
for n in sorted(names):
    q = urllib.parse.quote("metadata.name=" + n, safe="=")
    st, body = call("GET", "/api/catalog/entities/by-query?filter=" + q + "&limit=20")
    if st != 200: print("  カタログ API に接続できません (HTTP %s)。トークンと権限を確認してください" % st); sys.exit(0)
    for e in json.loads(body).get("items", []):
        m = e["metadata"]; found = True
        ref = "%s:%s/%s" % (e["kind"].lower(), m.get("namespace", "default"), m["name"])
        loc = m.get("annotations", {}).get("backstage.io/managed-by-location", "")
        print("  対象: %s (uid=%s) 登録元=%s" % (ref, m["uid"], loc))
        if not apply: print("  (計画) Location と Entity を削除"); continue
        s2, b2 = call("GET", "/api/catalog/locations/by-entity/%s/%s/%s" % (e["kind"].lower(), m.get("namespace", "default"), m["name"]))
        if s2 == 200:
            lid = json.loads(b2).get("id"); s3, _ = call("DELETE", "/api/catalog/locations/" + lid); print("  Location 削除: HTTP %s" % s3)
        s4, _ = call("DELETE", "/api/catalog/entities/by-uid/" + m["uid"]); print("  Entity 削除: HTTP %s" % s4)
if not found: print("  カタログに ${APP} は見つかりません (削除済み)。".replace("${APP}", app))
PY
  fi
fi

# ---------------------------------------------------------------------------
# 3. Kafka トピック (B 本体 + A/C のミラー)
# ---------------------------------------------------------------------------
broker_delete() {   # $1=kubeconfig $2=topic : KafkaTopic CR を消しても実体が残ることがあるため、ブローカーからも消す
  local kc="$1" topic="$2" pod
  pod="$(oc_ "$kc" -n "$NS_DEMO" get pod -l strimzi.io/kind=Kafka -o name 2>/dev/null | grep -m1 -- '-brokers-\|-kafka-' | sed 's#pod/##')"
  [ -z "$pod" ] && { echo -e "${YELLOW}  ブローカー Pod が無いので、直接削除は飛ばします${RESET}"; return 0; }
  if [ "$APPLY" = true ]; then
    oc_ "$kc" -n "$NS_DEMO" exec "$pod" -- /opt/kafka/bin/kafka-topics.sh --bootstrap-server shop-cluster-kafka-bootstrap:9092 --list 2>/dev/null | grep -qx -- "$topic" || return 0
  fi
  run oc --kubeconfig="$kc" -n "$NS_DEMO" exec "$pod" -- /opt/kafka/bin/kafka-topics.sh --bootstrap-server shop-cluster-kafka-bootstrap:9092 --delete --topic "$topic"
}
if ! skipped topics; then
  step 3/6 "Kafka トピック"
  if have_kc "$KC_B"; then
    for t in "${TOPICS[@]}"; do
      run oc --kubeconfig="$KC_B" -n "$NS_DEMO" delete kafkatopic "$t" --ignore-not-found
      broker_delete "$KC_B" "$t"
    done
  else echo -e "${YELLOW}B サイトに接続できないので、B のトピックは飛ばします。${RESET}"; fi
  for site in A C; do
    kc=KC_$site; kc="${!kc}"
    if ! have_kc "$kc"; then echo -e "${YELLOW}${site} サイトに接続できないので、ミラーは飛ばします。${RESET}"; continue; fi
    # ミラー先の mm2-extended は数秒おきにトピックを再検出するため、止めてから消し、すぐ再開する
    run oc --kubeconfig="$kc" -n "$NS_DEMO" annotate kafkamirrormaker2 "$MM2_NAME" strimzi.io/pause-reconciliation=true --overwrite
    [ "$APPLY" = true ] && sleep 5
    for t in "${TOPICS[@]}"; do
      run oc --kubeconfig="$kc" -n "$NS_DEMO" delete kafkatopic "${MIRROR_PREFIX}${t}" --ignore-not-found
      broker_delete "$kc" "${MIRROR_PREFIX}${t}"
    done
    run oc --kubeconfig="$kc" -n "$NS_DEMO" annotate kafkamirrormaker2 "$MM2_NAME" strimzi.io/pause-reconciliation=false --overwrite
  done
  echo -e "${YELLOW}注意: MM2 の topicsPattern に rewards が残るため、B に rewards を作り直すとミラーも再作成されます。${RESET}"
fi

# ---------------------------------------------------------------------------
# 4. Console (datamesh-console, DH クラスタ)
# ---------------------------------------------------------------------------
if ! skipped console; then
  step 4/6 "Console: アプリ ${APP} と登録済みトピックを削除"
  if ! have_kc "$KC_DH"; then echo -e "${YELLOW}DH クラスタに接続できないので飛ばします。${RESET}"
  else
    host=$(oc_ "$KC_DH" -n datamesh-console get route datamesh-console -o jsonpath='{.spec.host}' 2>/dev/null)
    ctok=$(oc_ "$KC_DH" -n datamesh-console get secret datamesh-console-apps -o jsonpath='{.data.token}' 2>/dev/null | base64 -d)
    if [ -z "$host" ] || [ -z "$ctok" ]; then echo -e "${YELLOW}Console の URL またはトークンが取れないので飛ばします。${RESET}"
    else
      del() {  # $1=パス
        echo -e "${BLUE}\$ curl -X DELETE https://${host}$1  (トークンは表示しない)${RESET}"
        [ "$APPLY" = true ] && curl -sk -m 20 -X DELETE -H "X-Console-Token: ${ctok}" "https://${host}$1" -o /dev/null -w "  HTTP %{http_code} (404 は未登録)\n"
      }
      del "/api/apps/${APP}"
      for t in "${TOPICS[@]}"; do
        del "/api/topics/B/${t}"
        for s in A C; do del "/api/topics/${s}/${MIRROR_PREFIX}${t}"; done
      done
    fi
  fi
fi

# ---------------------------------------------------------------------------
# 5. OpenShift (B サイト)
# ---------------------------------------------------------------------------
if ! skipped openshift; then
  step 5/6 "OpenShift: B サイトの ${APP}"
  if ! have_kc "$KC_B"; then echo -e "${YELLOW}B サイトに接続できないので飛ばします。${RESET}"
  else
    # 実行系: Deployment / Service / Route / HPA / Pod 等を、インスタンスラベルと名前の両方で消す (ラベル漏れ対策)
    run oc --kubeconfig="$KC_B" -n "$NS_DEMO" delete deployment,service,route,hpa,pdb,configmap,secret,serviceaccount -l "$APP_LABEL" --ignore-not-found
    run oc --kubeconfig="$KC_B" -n "$NS_DEMO" delete deployment,service,route,hpa "$APP" --ignore-not-found
    # ビルド系 (quarkusdroneshop-cicd)
    run oc --kubeconfig="$KC_B" -n "$NS_CICD" delete pipelinerun,pipeline,buildconfig,imagestream -l "$APP_LABEL" --ignore-not-found
    run oc --kubeconfig="$KC_B" -n "$NS_CICD" delete buildconfig,imagestream "$APP" --ignore-not-found
    run oc --kubeconfig="$KC_B" -n "$NS_CICD" delete pipeline "build-and-push-quarkusdroneshop-${APP}" --ignore-not-found
    run oc --kubeconfig="$KC_B" -n "$NS_CICD" delete pipelinerun -l "tekton.dev/pipeline=build-and-push-quarkusdroneshop-${APP}" --ignore-not-found
    run oc --kubeconfig="$KC_B" -n "$NS_CICD" delete pvc "quarkusdroneshop-${APP}-shared-workspace-pvc" --ignore-not-found
    if [ "$APPLY" != true ]; then
      echo "  現在残っているもの:"
      oc_ "$KC_B" -n "$NS_DEMO" get deploy,svc,route 2>/dev/null | grep -i "$APP" | sed 's/^/    /'
      oc_ "$KC_B" -n "$NS_CICD" get pipeline,buildconfig,imagestream,pvc 2>/dev/null | grep -i "$APP" | sed 's/^/    /'
    fi
  fi
fi

# ---------------------------------------------------------------------------
# 6. OpenMetadata
# ---------------------------------------------------------------------------
if ! skipped om; then
  step 6/6 "OpenMetadata: reward 関連トピックを削除し、検索インデックスを再構築"
  OM_HOST="${OM_HOST:-}"
  if [ -z "$OM_HOST" ] && have_kc "$KC_DH"; then
    h=$(oc_ "$KC_DH" get route -A -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.host}{"\n"}{end}' 2>/dev/null | awk '$1 ~ /^openmetadata/ {print $2; exit}')
    [ -n "$h" ] && OM_HOST="https://$h"
  fi
  if [ -z "${OM_TOKEN:-}" ] || [ -z "$OM_HOST" ]; then
    echo -e "${YELLOW}OM_TOKEN (または OM_HOST) が無いので飛ばします。read -s OM_TOKEN; export OM_TOKEN で設定してください。${RESET}"
  else
    python3 - "$OM_HOST" "$APPLY" "${TOPICS[*]}" "$MIRROR_PREFIX" <<'PY'
import json, os, ssl, sys, urllib.request, urllib.parse
host, apply, topics, prefix = sys.argv[1].rstrip("/"), sys.argv[2] == "true", sys.argv[3].split(), sys.argv[4]
tok = os.environ["OM_TOKEN"]; ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
def call(method, path):
    r = urllib.request.Request(host + path, method=method, headers={"Authorization": "Bearer " + tok})
    try:
        with urllib.request.urlopen(r, timeout=30, context=ctx) as f: return f.status, f.read()
    except urllib.error.HTTPError as e: return e.code, b""
    except Exception as e: return 0, str(e).encode()
# 名前の完全一致だけが対象 (部分一致だと rewards-display 等を誤って消す)
want = set(topics) | {"shop-%ssite.%s" % (s, t) for t in topics for s in "abc"} | {prefix + t for t in topics}
hits, after = [], ""
while True:
    st, body = call("GET", "/api/v1/topics?limit=100" + ("&after=" + urllib.parse.quote(after) if after else ""))
    if st != 200:
        print("  OpenMetadata に接続できません (HTTP %s)。" % st)
        if st in (401, 403):
            print("  OM_TOKEN が期限切れか、権限がありません。次のどちらかで取り直してください:")
            print("    A. ログイン: read -s PW; export OM_TOKEN=$(curl -sk -X POST \"$OM_HOST/api/v1/users/login\" -H 'Content-Type: application/json' \\")
            print("         -d \"{\\\"email\\\":\\\"admin@open-metadata.org\\\",\\\"password\\\":\\\"$(printf '%s' \"$PW\" | base64)\\\"}\" | python3 -c 'import sys,json;print(json.load(sys.stdin).get(\"accessToken\",\"\"))'); unset PW")
            print("    B. bot のトークン (長期有効): OpenMetadata の Settings > Bots > ingestion-bot からコピーし、read -s OM_TOKEN; export OM_TOKEN")
            print("  取り直したら、この段階だけやり直せます: ./script/delete-reward.sh --apply --skip git,rhdh,topics,console,openshift")
        sys.exit(0)
    d = json.loads(body); hits += [t for t in d.get("data", []) if t.get("name") in want]
    after = d.get("paging", {}).get("after") or ""
    if not after: break
if not hits: print("  対象のトピックは見つかりません (削除済み)。")
for t in hits:
    print("  %s: %s (id=%s)" % ("削除" if apply else "(計画) 削除", t["fullyQualifiedName"], t["id"]))
    if apply:
        s, _ = call("DELETE", "/api/v1/topics/%s?hardDelete=true&recursive=true" % t["id"]); print("    HTTP %s" % s)
# 参考: topic 以外で reward を名前に含むもの (自動では消さない)
st, body = call("GET", "/api/v1/search/query?q=" + urllib.parse.quote("reward") + "&size=20&index=all")
if st == 200:
    for h in json.loads(body).get("hits", {}).get("hits", []):
        s = h.get("_source", {}); n = s.get("name", "")
        if s.get("entityType") != "topic" and "reward" in (n + s.get("fullyQualifiedName", "")).lower():
            print("  参考 (自動では消しません): %s %s" % (s.get("entityType"), s.get("fullyQualifiedName")))
if apply:
    s, _ = call("POST", "/api/v1/apps/trigger/SearchIndexingApplication"); print("  検索インデックス再構築: HTTP %s" % s)
PY
  fi
fi

echo
if [ "$APPLY" = true ]; then echo -e "${GREEN}完了しました。${RESET}"
else echo -e "${YELLOW}これは計画の表示です。実際に削除するには --apply を付けてください。${RESET}"; fi
