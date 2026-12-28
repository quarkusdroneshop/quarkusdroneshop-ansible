#!/bin/bash
set -euo pipefail
# =============================================================================
# Script Name: apicurio-compat-rule.sh
# Description: Apicurio Registry (各サイト) に、全体の互換性ルール (COMPATIBILITY) を設定する。
#              ルールが無いと、既定値のない項目の追加など、古いデータを読めなくなるスキーマが、
#              そのまま登録できてしまう (A / B / C のレジストリは、ルールが 1 つも無かった)。
#              ルールは、これから登録するバージョンにだけ効く。既存のバージョンは、変わらない。
#
#              安全のため:
#                - すでに全体ルールがあれば、変更しない (FORCE=1 のときだけ、上書きする)
#                - 設定は REST API の 1 回の POST。Registry に届かなければ、警告して終了コード 0 (構築を止めない)
#                - 注意: 互換でないスキーマを自動登録するアプリは、登録に失敗するようになる。
#                  新しいクラスタには入れるが、動いているクラスタへは、アプリの動きを確かめてから適用すること
#
# Usage:
#   KUBECONFIG=.droneshop/kubeconfig-A ./script/apicurio-compat-rule.sh
#
#   COMPAT=BACKWARD   設定する互換性 (BACKWARD / FORWARD / FULL ほか。既定 BACKWARD)
#   FORCE=0           1: すでにあるルールを、上書きする
#   DRY_RUN=0         1: 現在の状態を表示するだけで、変更しない
#   REGISTRY_URL=...  Registry の URL (既定: サービス droneshop-apicurioregistry-kafkasql-service を向く Route)
#   NAMESPACE=quarkusdroneshop-demo
#
# Prerequisites:
#   - oc がログイン済み、curl があること
# =============================================================================

command -v oc &>/dev/null || { echo "エラー: oc が必要です" >&2; exit 1; }
command -v curl &>/dev/null || { echo "エラー: curl が必要です" >&2; exit 1; }
oc whoami &>/dev/null || { echo "エラー: oc login が必要です" >&2; exit 1; }
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/cluster-guard.sh"; cluster_guard

NAMESPACE="${NAMESPACE:-${DEMO_NS:-quarkusdroneshop-demo}}"
COMPAT="${COMPAT:-BACKWARD}"
FORCE="${FORCE:-0}"
DRY_RUN="${DRY_RUN:-0}"
[[ "$COMPAT" =~ ^(BACKWARD|BACKWARD_TRANSITIVE|FORWARD|FORWARD_TRANSITIVE|FULL|FULL_TRANSITIVE|NONE)$ ]] || { echo "エラー: COMPAT が不正です: $COMPAT" >&2; exit 1; }

url="${REGISTRY_URL:-}"
if [ -z "$url" ]; then
  # Operator が作る Route は、名前にランダムな接尾辞が付く (…-ingress-xxxxx)。名前でなく、向き先のサービスで探す
  host="$(oc get route -n "$NAMESPACE" -o jsonpath='{range .items[?(@.spec.to.name=="droneshop-apicurioregistry-kafkasql-service")]}{.spec.host}{"\n"}{end}' 2>/dev/null | head -1 || true)"
  [ -n "$host" ] || { echo "警告: $NAMESPACE に Apicurio の Route がありません。互換性ルールの設定をスキップします" >&2; exit 0; }
  url="http://$host"
fi
api="${url%/}/apis/registry/v2/admin/rules"

code="$(curl -s -m 10 -o /tmp/.apicurio-rule.$$ -w '%{http_code}' "$api/COMPATIBILITY" || true)"
body="$(cat /tmp/.apicurio-rule.$$ 2>/dev/null || true)"; rm -f /tmp/.apicurio-rule.$$
case "$code" in
  200)
    current="$(printf '%s' "$body" | sed -n 's/.*"config" *: *"\([A-Z_]*\)".*/\1/p')"
    if [ "$current" = "$COMPAT" ]; then echo "互換性ルールはすでに $COMPAT です。何もしません。"; exit 0; fi
    if [ "$FORCE" != 1 ]; then echo "互換性ルールがすでにあります (${current:-不明})。変更しません (上書きするときは FORCE=1)。"; exit 0; fi
    echo "互換性ルールを ${current:-不明} → $COMPAT に上書きします。"
    method=PUT; target="$api/COMPATIBILITY"; payload="{\"type\":\"COMPATIBILITY\",\"config\":\"$COMPAT\"}" ;;
  404)
    echo "互換性ルールがありません。$COMPAT を設定します。"
    method=POST; target="$api"; payload="{\"type\":\"COMPATIBILITY\",\"config\":\"$COMPAT\"}" ;;
  *)
    echo "警告: Registry に届きませんでした (HTTP ${code:-なし}: $url)。スキップします" >&2; exit 0 ;;
esac
[ "$DRY_RUN" = 1 ] && { echo "DRY_RUN: $method $target $payload"; exit 0; }
rc="$(curl -s -m 10 -o /dev/null -w '%{http_code}' -X "$method" -H 'Content-Type: application/json' -d "$payload" "$target" || true)"
case "$rc" in 200|204) echo "設定しました: COMPATIBILITY=$COMPAT ($url)";; *) echo "警告: 設定に失敗しました (HTTP ${rc:-なし})" >&2; exit 0 ;; esac
