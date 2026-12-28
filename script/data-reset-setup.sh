#!/usr/bin/env bash
# =============================================================================
# 画面の「データを消す」で使う権限、Job の雛形、接続先を作る
#
#   script/data-reset-setup.sh            何をするかを表示する (何も変えない)
#   script/data-reset-setup.sh --apply    作る (合言葉を、入力する。表示しない)
#
# 強い権限を作る: A・B・C の quarkusdroneshop-demo で、Pod の中でコマンドを実行できる。
# kubeconfig は、SITE_KUBECONFIG_A/B/C (既定: .droneshop/kubeconfig-<サイト>)
# =============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_DIR="${DRONESHOP_STATE_DIR:-$ROOT_DIR/.droneshop}"
NS="${DEMO_NAMESPACE:-${DEMO_NS:-quarkusdroneshop-demo}}"
ARGO_NS="${ARGO_NAMESPACE:-openshift-gitops}"
SA=data-reset

kc() { local v="SITE_KUBECONFIG_$1"; echo "${!v:-$STATE_DIR/kubeconfig-$1}"; }
oc_site() { local site="$1"; shift; oc --kubeconfig "$(kc "$site")" -n "$NS" "$@"; }

case "${1:-}" in
    --apply) ;;
    "") echo "A・B・C に ServiceAccount $SA (データを消せる強い権限)、C に CronJob $SA (停止中) と Secret homeoffice-data-reset を作ります。実行するには --apply を付けてください"; exit 0 ;;
    *) echo "使い方: $0 [--apply]" >&2; exit 2 ;;
esac
for site in A B C; do
    [ -f "$(kc "$site")" ] || { echo "kubeconfig がありません: $(kc "$site")" >&2; exit 1; }
done

passphrase="${RESET_PASSPHRASE:-}"
[ -n "$passphrase" ] || read -rsp "合言葉 (12 文字以上。画面で入力します): " passphrase
echo
[ "${#passphrase}" -ge 12 ] || { echo "合言葉は 12 文字以上にしてください" >&2; exit 1; }

umask 077
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

token_of() { # <サイト> <ServiceAccount> <出力先の接頭辞>
    oc_site "$1" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Secret
metadata: { name: $2-token, annotations: { kubernetes.io/service-account.name: $2 } }
type: kubernetes.io/service-account-token
YAML
    local token=""
    for _ in $(seq 1 30); do
        token="$(oc_site "$1" get secret "$2-token" -o jsonpath='{.data.token}')"
        [ -n "$token" ] && break
        sleep 1
    done
    [ -n "$token" ] || { echo "$1: トークンが発行されませんでした" >&2; exit 1; }
    printf '%s' "$token" | base64 -d > "$3TOKEN_$1"
    oc_site "$1" get secret "$2-token" -o jsonpath='{.data.ca\.crt}' | base64 -d > "$3CA_$1"
    oc_site "$1" whoami --show-server | tr -d '\n' > "$3API_URL_$1"
}

targets=()
for site in A B C; do
    echo "== $site: 権限"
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
  - { apiGroups: [""], resources: ["pods/exec"], verbs: ["create", "get"] }
  - { apiGroups: ["apps"], resources: ["deployments", "deployments/scale", "replicasets"], verbs: ["get", "list", "watch", "patch", "update"] }
  - { apiGroups: ["kafka.strimzi.io"], resources: ["kafkamirrormaker2s", "kafkaconnectors"], verbs: ["get", "list", "patch"] }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: { name: $SA }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: Role, name: $SA }
subjects: [ { kind: ServiceAccount, name: $SA, namespace: $NS } ]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: { name: $SA, namespace: $ARGO_NS }
rules:
  - { apiGroups: ["argoproj.io"], resources: ["applications"], verbs: ["get", "list", "patch"] }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: { name: $SA, namespace: $ARGO_NS }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: Role, name: $SA }
subjects: [ { kind: ServiceAccount, name: $SA, namespace: $NS } ]
YAML
    token_of "$site" "$SA" "$work/K8S_"
    for k in API_URL TOKEN CA; do targets+=("--from-file=K8S_${k}_$site=$work/K8S_${k}_$site"); done
done

echo "== C: Job の雛形と接続先"
oc_site C create configmap data-reset-script --from-file="$ROOT_DIR/openshift/data-reset/data-reset.sh" \
    --dry-run=client -o yaml | oc_site C apply -f - >/dev/null
oc_site C create secret generic data-reset-targets "${targets[@]}" --dry-run=client -o yaml > "$work/targets.yaml"
oc_site C apply --server-side --force-conflicts -f "$work/targets.yaml" >/dev/null
oc_site C apply -f - >/dev/null <<YAML
apiVersion: batch/v1
kind: CronJob
metadata: { name: $SA }
spec:
  schedule: "0 0 1 1 *"
  suspend: true            # 自動では動かない。画面の操作で、この雛形から Job を作る
  jobTemplate:
    metadata: { labels: { app: $SA } }
    spec:
      backoffLimit: 0
      activeDeadlineSeconds: 3600
      template:
        metadata: { labels: { app: $SA } }
        spec:
          restartPolicy: Never
          automountServiceAccountToken: false
          containers:
            - name: reset
              image: image-registry.openshift-image-registry.svc:5000/openshift/cli:latest
              command: ["bash", "/scripts/data-reset.sh"]
              env: [ { name: DRY_RUN, value: "false" }, { name: HOME, value: /tmp } ]
              envFrom: [ { secretRef: { name: data-reset-targets } } ]
              volumeMounts: [ { name: script, mountPath: /scripts } ]
          volumes: [ { name: script, configMap: { name: data-reset-script } } ]
---
apiVersion: v1
kind: ServiceAccount
metadata: { name: data-reset-trigger }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: { name: data-reset-trigger }
rules:
  - { apiGroups: ["batch"], resources: ["cronjobs"], resourceNames: ["$SA"], verbs: ["get"] }
  - { apiGroups: ["batch"], resources: ["jobs"], verbs: ["get", "list", "create"] }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: { name: data-reset-trigger }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: Role, name: data-reset-trigger }
subjects: [ { kind: ServiceAccount, name: data-reset-trigger, namespace: $NS } ]
YAML

# 本社バックエンドには、Job を作る権限だけを渡す
token_of C data-reset-trigger "$work/TRIGGER_"
printf '%s' "$passphrase" > "$work/passphrase"
oc_site C create secret generic homeoffice-data-reset \
    --from-file=RESET_PASSPHRASE="$work/passphrase" \
    --from-file=RESET_API_URL="$work/TRIGGER_API_URL_C" \
    --from-file=RESET_TOKEN="$work/TRIGGER_TOKEN_C" \
    --from-file=RESET_CA="$work/TRIGGER_CA_C" \
    --dry-run=client -o yaml > "$work/secret.yaml"
oc_site C apply --server-side --force-conflicts -f "$work/secret.yaml" >/dev/null

if oc_site C get deploy homeoffice-backend >/dev/null 2>&1; then
    oc_site C rollout restart deploy/homeoffice-backend
fi
echo "完了"
