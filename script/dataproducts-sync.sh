#!/usr/bin/env bash
# =============================================================================
# データプロダクトの ArgoCD Application を Sync し、Flink のジョブが動くことを確かめる。
#   ./dataproducts-sync.sh A|B|C      (KUBECONFIG は、そのサイトのもの)
# - order-events を読むプロダクトには、いまの A の Apicurio の URL を、Application の上書きで渡す
#   (Git の URL は、クラスタを作り直すと古くなる)。
# - Sync 済みで、ジョブがすべて RUNNING なら、何もしない。
# - リポジトリに無い名前のジョブが動いていたら、二重に動く恐れがあるので、何もしない。
# - 1 つのプロダクトが失敗しても、残りは Sync して、最後に失敗で終わる。
# - 投入の Job は SQL が失敗しても成功になるので、Flink のジョブの状態で判定する。
# =============================================================================
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DP="${DATAPRODUCTS_DIR:-$ROOT/../datamesh-dataproducts}"
STATE="${DRONESHOP_STATE_DIR:-$ROOT/.droneshop}"
NS="${DEMO_NS:-quarkusdroneshop-demo}"
ARGO=openshift-gitops
warn() { echo "⚠ $*" >&2; }

letter="${1:-}"
case "$letter" in A|B|C|recheck) ;; *) echo "使い方: $0 A|B|C | recheck <記録ファイル>" >&2; exit 2 ;; esac
site="$(printf '%s' "$letter" | tr 'A-C' 'a-c')site"

job_names() { # <product>...  SQL の pipeline.name
    local p
    for p in "$@"; do
        cat "$DP/dataproduct/dataproduct-$p"/flink/*.sql 2>/dev/null \
            | grep -v '^[[:space:]]*--' | sed -nE "s/.*'pipeline\.name'[[:space:]]*=[[:space:]]*'([^']+)'.*/\1/p"
    done
}
running_jobs() {
    oc -n "$NS" exec deploy/dataproducts-flink -c flink-main-container -- curl -sf localhost:8081/jobs/overview \
        | python3 -I -c 'import json,sys
[print(j["name"]) for j in json.load(sys.stdin)["jobs"] if j["state"]=="RUNNING"]'
}
missing_jobs() { # <product>: RUNNING でないジョブの名前
    local running n
    running="$(running_jobs)" || { echo "(Flink を読めない)"; return; }
    for n in $(job_names "$1"); do printf '%s\n' "$running" | grep -qxF -- "$n" || echo "$n"; done
}

# 後回しにした確認を、まとめて行う。記録は 1 行が「時刻 サイト kubeconfig プロダクト...」(| 区切り。kubeconfig は空のこともある)。最後の Sync から SYNC_RECHECK 秒を空ける
if [ "$letter" = recheck ]; then
    record="${2:-}"
    [ -s "$record" ] || exit 0
    wait=$(( $(awk '$1>m{m=$1} END{print m+0}' "$record") + ${SYNC_RECHECK:-600} - $(date +%s) ))
    if [ "$wait" -gt 0 ]; then
        echo "  ${wait} 秒後に、全サイトのジョブが動き続けているかを確かめます"
        sleep "$wait"
    fi
    failed=0
    while IFS='|' read -r _ s kc products; do
        [ -z "$kc" ] || export KUBECONFIG="$kc"
        for p in $products; do
            missing="$(missing_jobs "$p" </dev/null)"
            [ -z "$missing" ] && echo "  $s datamesh-$p: OK" || { warn "$s datamesh-$p: ジョブが止まりました: $(echo $missing)"; failed=1; }
        done
    done < "$record"
    command rm -f "$record"
    exit "$failed"
fi

# このサイトのプロダクト。イベントを作る側 (assembly-line, order-events, inventory-event) を先に
products=""
for d in "$DP/sites/$site"/*/; do [ -d "$d" ] && products="$products $(basename "$d")"; done
[ -n "$products" ] || { echo "  $site のプロダクトはありません"; exit 0; }
products="$(for p in $products; do
    case "$p" in (assembly-line-*) echo "1 $p" ;; (order-events|inventory-event) echo "2 $p" ;; (*) echo "3 $p" ;; esac
done | sort | awk '{print $2}')"

running="$(running_jobs)" || { warn "Flink のジョブを読めないので、Sync しません"; exit 1; }
known="$(job_names $(ls "$DP/dataproduct" | sed 's/^dataproduct-//'))"
unknown="$(printf '%s\n' "$running" | grep -v '^$' | grep -vxF -f <(printf '%s\n' "$known") || true)"
if [ -n "$unknown" ]; then
    warn "リポジトリに無い名前のジョブがあります。二重に動く恐れがあるので、Sync しません:"
    printf '%s\n' "$unknown" >&2
    exit 1
fi

registry=""
asite_registry() {
    local domain
    domain="$(KUBECONFIG="$STATE/kubeconfig-A" oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')" || return 1
    [ -n "$domain" ] || return 1
    echo "http://droneshop-apicurioregistry-kafkasql.$NS.router-default.$domain"
}

failed=0; done_products=""
for p in $products; do
    app="datamesh-$p"
    oc get application.argoproj.io "$app" -n "$ARGO" >/dev/null 2>&1 || { warn "$app がありません"; failed=1; continue; }
    changed=0
    if grep -q 'ORDER_EVENTS_REGISTRY_URL=' "$DP/sites/$site/$p/kustomization.yaml"; then
        [ -n "$registry" ] || registry="$(asite_registry)" || { warn "A の Registry の URL が分からないので、$app は Sync しません"; failed=1; continue; }
        patch="$(python3 -I -c 'import json,sys
p,url=sys.argv[1:3]
print(json.dumps({"spec":{"source":{"kustomize":{"patches":[{"target":{"kind":"ConfigMap","name":p+"-site-env"},
  "patch":"- op: replace\n  path: /data/ORDER_EVENTS_REGISTRY_URL\n  value: "+url+"\n"}]}}}}))' "$p" "$registry")" || { failed=1; continue; }
        out="$(oc patch application.argoproj.io "$app" -n "$ARGO" --type=merge -p "$patch")" || { failed=1; continue; }
        case "$out" in *"no change"*) ;; *) changed=1 ;; esac
    fi
    status="$(oc get application.argoproj.io "$app" -n "$ARGO" -o jsonpath='{.status.sync.status}')"
    if [ "$changed" = 0 ] && [ "$status" = Synced ] && [ -z "$(missing_jobs "$p")" ]; then
        echo "  $app: 反映済みで、ジョブも動いています"; continue
    fi
    echo "  $app: Sync します"
    oc annotate application.argoproj.io "$app" -n "$ARGO" argocd.argoproj.io/refresh=hard quarkusdroneshop.io/quality-gate=passed --overwrite >/dev/null
    sleep "${SYNC_REFRESH_WAIT:-15}"
    oc patch application.argoproj.io "$app" -n "$ARGO" --type=merge \
        -p '{"operation":{"initiatedBy":{"username":"droneshop-provision"},"sync":{"syncOptions":["PruneLast=true"]}}}' >/dev/null || { failed=1; continue; }
    st=""
    for i in $(seq 1 "${SYNC_TRIES:-60}"); do
        sleep "${SYNC_INTERVAL:-10}"
        st="$(oc get application.argoproj.io "$app" -n "$ARGO" -o jsonpath='{.status.operationState.phase}')"
        case "$st" in Succeeded|Failed|Error) break ;; esac
    done
    [ "$st" = Succeeded ] || { warn "$app: Sync が成功しません (${st:-応答なし})"; failed=1; continue; }
    sleep "${SYNC_SETTLE:-60}"    # 起動直後は RUNNING でも、すぐ再起動することがある
    missing="$(missing_jobs "$p")"
    [ -z "$missing" ] || { warn "$app: ジョブが動いていません: $(echo $missing)。投入の Job のログを確認してください"; failed=1; continue; }
    done_products="$done_products $p"
    echo "  $app: 起動しました"
done
# データを書く段階で失敗するジョブがあるので、しばらくしてから、もう一度確かめる
if [ -n "$done_products" ] && [ -n "${SYNC_RECHECK_FILE:-}" ]; then
    printf '%s|%s|%s|%s\n' "$(date +%s)" "$letter" "${KUBECONFIG:-}" "${done_products# }" >> "$SYNC_RECHECK_FILE"
    echo "  ジョブの確認は、全サイトの Sync の後にまとめて行います"
elif [ -n "$done_products" ]; then
    echo "  ${SYNC_RECHECK:-600} 秒後に、ジョブが動き続けているかを確かめます"
    sleep "${SYNC_RECHECK:-600}"
    for p in $done_products; do
        missing="$(missing_jobs "$p")"
        [ -z "$missing" ] && echo "  datamesh-$p: OK" || { warn "datamesh-$p: ジョブが止まりました: $(echo $missing)"; failed=1; }
    done
fi
exit "$failed"
