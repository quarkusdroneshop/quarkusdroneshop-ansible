#!/usr/bin/env bash
# =============================================================================
# homeoffice のシステム画面が、A・B・C の Pod の状態を読むための権限と接続先を作る
#
#   script/pod-monitor-setup.sh            何をするかを表示する (何も変えない)
#   script/pod-monitor-setup.sh --apply    作る
#
# - A・B・C の quarkusdroneshop-demo に、Pod と使用量を「読むだけ」の ServiceAccount を作る
# - 接続先とトークンを、C の Secret homeoffice-pod-monitor に入れる (トークンは表示しない)
# kubeconfig は、SITE_KUBECONFIG_A/B/C (既定: .droneshop/kubeconfig-<サイト>)
# =============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_DIR="${DRONESHOP_STATE_DIR:-$ROOT_DIR/.droneshop}"
NS="${DEMO_NAMESPACE:-${DEMO_NS:-quarkusdroneshop-demo}}"
SA=pod-monitor
SECRET=homeoffice-pod-monitor
# 1 クラスタ構成は、サイトごとに Namespace が違う (homeoffice には K8S_NAMESPACE_<サイト> で渡す)
source "$ROOT_DIR/script/lib/demo-ns.sh"
site_ns_of() { if [ "${TOPOLOGY:-multi}" = single ]; then demo_ns_of "$1"; else echo "$NS"; fi; }

kc() { local v="SITE_KUBECONFIG_$1"; echo "${!v:-$STATE_DIR/kubeconfig-$1}"; }
oc_site() { local site="$1"; shift; oc --kubeconfig "$(kc "$site")" -n "$(site_ns_of "$site")" "$@"; }

case "${1:-}" in
    --apply) ;;
    "") echo "A・B・C の $NS に ServiceAccount $SA (読み取りだけ) を作り、C の Secret $SECRET を作ります。実行するには --apply を付けてください"; exit 0 ;;
    *) echo "使い方: $0 [--apply]" >&2; exit 2 ;;
esac

for site in A B C; do
    [ -f "$(kc "$site")" ] || { echo "kubeconfig がありません: $(kc "$site")" >&2; exit 1; }
done

umask 077
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

args=()
for site in A B C; do
    echo "== $site: ServiceAccount $SA"
    oc_site "$site" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: { name: $SA }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: { name: $SA }
rules:
  - { apiGroups: [""], resources: ["pods"], verbs: ["get", "list"] }
  - { apiGroups: ["metrics.k8s.io"], resources: ["pods"], verbs: ["get", "list"] }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: { name: $SA }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: Role, name: $SA }
subjects: [ { kind: ServiceAccount, name: $SA, namespace: $(site_ns_of "$site") } ]
---
apiVersion: v1
kind: Secret
metadata:
  name: $SA-token
  annotations: { kubernetes.io/service-account.name: $SA }
type: kubernetes.io/service-account-token
YAML
    token=""
    for _ in $(seq 1 30); do
        token="$(oc_site "$site" get secret "$SA-token" -o jsonpath='{.data.token}')"
        [ -n "$token" ] && break
        sleep 1
    done
    [ -n "$token" ] || { echo "$site: トークンが発行されませんでした" >&2; exit 1; }
    printf '%s' "$token" | base64 -d > "$work/K8S_TOKEN_$site"
    unset token
    oc_site "$site" whoami --show-server | tr -d '\n' > "$work/K8S_API_URL_$site"
    args+=("--from-file=K8S_API_URL_$site=$work/K8S_API_URL_$site" "--from-file=K8S_TOKEN_$site=$work/K8S_TOKEN_$site")
    # API の証明書は独自の CA のことがある。kubeconfig に無くても取れるように、トークンの Secret の CA を渡す
    oc_site "$site" get secret "$SA-token" -o jsonpath='{.data.ca\.crt}' | base64 -d > "$work/K8S_CA_$site"
    [ -s "$work/K8S_CA_$site" ] || { echo "$site: CA がありません" >&2; exit 1; }
    args+=("--from-file=K8S_CA_$site=$work/K8S_CA_$site")
    args+=("--from-literal=K8S_NAMESPACE_$site=$(site_ns_of "$site")")
done

echo "== C: Secret $SECRET"
oc_site C create secret generic "$SECRET" "${args[@]}" --dry-run=client -o yaml > "$work/secret.yaml"
if oc_site C get secret "$SECRET" >/dev/null 2>&1; then
    oc_site C replace -f "$work/secret.yaml" >/dev/null
else
    oc_site C create -f "$work/secret.yaml" >/dev/null
fi

# 環境変数は起動時に読むので、動いていれば再起動する
if oc_site C get deploy homeoffice-backend >/dev/null 2>&1; then
    oc_site C rollout restart deploy/homeoffice-backend
fi
echo "完了"
