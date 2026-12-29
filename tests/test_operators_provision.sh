#!/bin/bash
# Operator の導入 (すべて Ansible: playbooks/operators.yml、vars/operators.yml) と、シェル側の「入っているかの確認」
# (gitops.sh / ocpdeploy.sh の require_operator)、droneshop.sh のステージを、実クラスターなしで確かめる。偽の oc を使う。
#
#   使い方: ./tests/test_operators_provision.sh      (ansible-playbook が要る)
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  OK   $1"; }
ng()   { FAIL=$((FAIL+1)); echo "  NG   $1"; }
check() { local msg="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$msg"; else ng "$msg"; fi; }
has()   { grep -q -- "$2" "$1"; }
hasnt() { ! grep -q -- "$2" "$1"; }

mkdir -p "$WORK/bin"
cat > "$WORK/bin/oc" <<'FAKE'
#!/bin/bash
# 状態は $ST のファイル。CRD は $ST/crd-<名前>、CSV は $ST/csv。apply の中身 (標準入力) は $ST/applied に残す。
# 導入前の CRD は、apply のあとに現れる (SLOW=1 のときは現れない)。呼ばれたコマンドは $ST/calls に残す
echo "$*" >> "$ST/calls"
case "$1 $2" in
  "get crd")
    shift 2; rc=0
    for a in "$@"; do case "$a" in -o|name) ;; *) [ -f "$ST/crd-$a" ] || rc=1 ;; esac; done
    exit $rc ;;
  "create namespace") echo "kind: Namespace" ;;
  "apply -f")
    body="$(cat)"
    # 実物は、List (JSON) を渡す。以降の確認が、行の形 (name: X) で見られるよう、YAML に直す
    case "$body" in "{"*) body="$(printf '%s' "$body" | python3 -c 'import sys,json,yaml; [print(yaml.safe_dump(i), "---", sep="") for i in json.load(sys.stdin)["items"]]')" ;; esac
    printf '%s\n' "$body" >> "$ST/applied"
    # Subscription は、すぐ現れる。CRD は、あとで現れる (SLOW=1 のときは現れない)
    for n in $(printf '%s\n' "$body" | sed -n 's/^ *name: \(.*\)$/\1/p'); do touch "$ST/sub-$n"; done
    if [ "${SLOW:-0}" != 1 ]; then
        case "$body" in *"name: openshift-gitops-operator"*) touch "$ST/crd-applications.argoproj.io" ;; esac
        case "$body" in *"name: openshift-pipelines-operator-rh"*) touch "$ST/crd-tektonconfigs.operator.tekton.dev" ;; esac
        case "$body" in *"name: skupper-operator"*) touch "$ST/crd-sites.skupper.io" ;; esac
        case "$body" in *"name: flink-kubernetes-operator"*) touch "$ST/crd-flinkdeployments.flink.apache.org" ;; esac
        case "$body" in *"name: amq-streams"*) touch "$ST/crd-kafkas.kafka.strimzi.io" "$ST/crd-kafkanodepools.kafka.strimzi.io" "$ST/crd-kafkatopics.kafka.strimzi.io" ;; esac
        case "$body" in *"name: crunchy-postgres-operator"*) touch "$ST/crd-postgresclusters.postgres-operator.crunchydata.com" ;; esac
        case "$body" in *"name: rhbk-operator"*) touch "$ST/crd-keycloaks.k8s.keycloak.org" ;; esac
        case "$body" in *"name: rhdh-subscription"*) touch "$ST/crd-backstages.rhdh.redhat.com" ;; esac
        case "$body" in *"name: advanced-cluster-management"*) touch "$ST/crd-multiclusterhubs.operator.open-cluster-management.io" ;; esac
        case "$body" in *"name: nfd"*) touch "$ST/crd-nodefeaturediscoveries.nfd.openshift.io" ;; esac
        case "$body" in *"name: gpu-operator-certified"*) touch "$ST/crd-clusterpolicies.nvidia.com" ;; esac
        case "$body" in *"name: openshift-cert-manager-operator"*) touch "$ST/crd-certificates.cert-manager.io" ;; esac
        case "$body" in *"name: servicemeshoperator3"*) touch "$ST/crd-istios.sailoperator.io" ;; esac
        case "$body" in *"name: rhods-operator"*) touch "$ST/crd-datascienceclusters.datasciencecluster.opendatahub.io" ;; esac
        case "$body" in *"name: rhcl-operator"*) touch "$ST/crd-authpolicies.kuadrant.io" ;; esac
        case "$body" in *"name: serverless-operator"*) touch "$ST/crd-knativeservings.operator.knative.dev" "$ST/crd-knativeeventings.operator.knative.dev" ;; esac
    fi
    [ "${NOCSV:-0}" = 1 ] || echo "OK" > "$ST/csv" ;;
  "get csv")
    if [ "$3" = "-n" ]; then [ -f "$ST/csv" ] && while IFS= read -r n; do printf '%s Succeeded\n' "$n"; done <<< "$CSVNAMES"
    else [ -f "$ST/csv" ] && echo Succeeded; fi ;;
  "get packagemanifest") echo "fake-channel-9" ;;
  "get subscription")
    [ -f "$ST/sub-$3" ] || exit 1
    case "$*" in *installedCSV*) echo "$3.v1" ;; esac ;;
  *) echo "偽の oc: 想定外の呼び出し: $*" >&2; exit 99 ;;
esac
FAKE
chmod +x "$WORK/bin/oc"
CRDS_ALL="applications.argoproj.io tektonconfigs.operator.tekton.dev sites.skupper.io flinkdeployments.flink.apache.org knativeservings.operator.knative.dev knativeeventings.operator.knative.dev"
CSVS_ALL=$'openshift-gitops-operator.v1.15.0\nopenshift-pipelines-operator-rh.v1.18.0\nskupper-operator.v2.1.0\nflink-kubernetes-operator.v1.10.0\nserverless-operator.v1.35.0'
play() { # play <状態ディレクトリ> <サイト> [追加の ansible 引数...]
    local st="$1" site="$2"; shift 2
    ST="$st" CRDS="$CRDS_ALL" CSVNAMES="$CSVS_ALL" PATH="$WORK/bin:$PATH" ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
        ansible-playbook "$ROOT/playbooks/operators.yml" -e "site=$site" -e operator_wait_retries=1 -e operator_wait_delay=0 "$@"
}
if ! command -v ansible-playbook >/dev/null 2>&1; then echo "ansible-playbook がありません。スキップ" ; exit 0; fi

echo "== サイト A: 新しいクラスター (5 つの Operator)"
S1="$WORK/s1"; mkdir -p "$S1"
play "$S1" A >"$WORK/o1" 2>&1; rc=$?
check "終了コード 0" test "$rc" = 0
check "GitOps の Subscription を適用した" has "$S1/applied" "name: openshift-gitops-operator"
check "Pipelines の Subscription を適用した" has "$S1/applied" "name: openshift-pipelines-operator-rh"
check "Pipelines: OperatorGroup を cicd の Namespace に作る" has "$S1/applied" "quarkusdroneshop-cicd-operatorgroup"
check "Pipelines: TektonConfig は、適用しない (シェルが作る)" hasnt "$S1/applied" "kind: TektonConfig"
check "Skupper の Subscription を適用した" has "$S1/applied" "name: skupper-operator"
check "Flink の Subscription を適用した" has "$S1/applied" "name: flink-kubernetes-operator"
check "Serverless の Namespace・OperatorGroup・Subscription を適用した" has "$S1/applied" "name: serverless-operators"
check "Serverless: KnativeServing の実体 (CR) は、作らない" hasnt "$S1/applied" "kind: KnativeServing"
check "cicd の Namespace を作った" has "$S1/calls" "create namespace quarkusdroneshop-cicd"

echo "== サイト A: 導入済み (2 回目)"
: > "$S1/calls"; : > "$S1/applied"
play "$S1" A >"$WORK/o2" 2>&1; rc=$?
check "終了コード 0" test "$rc" = 0
check "何も適用しない (冪等)" test ! -s "$S1/applied"
check "Namespace も作らない" hasnt "$S1/calls" "create namespace"

echo "== サイト DH: GitOps・Skupper・Pipelines (Subscription だけ)・AMQ Streams・Console・Crunchy"
S2="$WORK/s2"; mkdir -p "$S2"
play "$S2" DH >"$WORK/o3" 2>&1; rc=$?
check "終了コード 0" test "$rc" = 0
check "GitOps を入れた" has "$S2/applied" "name: openshift-gitops-operator"
check "Skupper を入れた" has "$S2/applied" "name: skupper-operator"
check "Flink は、入れない (A・B・C だけ)" hasnt "$S2/applied" "flink-kubernetes-operator"
check "Serverless は、入れない (A・B・C だけ)" hasnt "$S2/applied" "serverless-operator"
check "Pipelines の Subscription を入れた" has "$S2/applied" "name: openshift-pipelines-operator-rh"
check "Pipelines: DH では、TektonConfig も、Pipelines 用の OperatorGroup も作らない (OperatorGroup は、Pipelines 以外の 7 つだけ)" bash -c "! grep -q 'kind: TektonConfig' '$S2/applied' && [ \"\$(grep -c 'kind: OperatorGroup' '$S2/applied')\" = 7 ]"
check "AMQ Streams の Subscription を入れた" has "$S2/applied" "name: amq-streams$"
check "AMQ Streams Console の Subscription を入れた" has "$S2/applied" "name: amq-streams-console"
check "Crunchy Postgres の Subscription を入れた" has "$S2/applied" "name: crunchy-postgres-operator"
check "Keycloak (RHBK) の Subscription と OperatorGroup を入れた" has "$S2/applied" "name: rhbk-operator"
check "RHDH の Subscription を入れた" has "$S2/applied" "name: rhdh-subscription"
check "Connectivity Link の Subscription を入れた" has "$S2/applied" "name: rhcl-operator"
check "ACM の Subscription を入れた" has "$S2/applied" "name: advanced-cluster-management"
check "NFD の Subscription を入れた" has "$S2/applied" "name: nfd"
check "NVIDIA GPU の Subscription を入れた" has "$S2/applied" "name: gpu-operator-certified"
check "cert-manager の Subscription を入れた" has "$S2/applied" "name: openshift-cert-manager-operator"
check "Service Mesh 3 の Subscription を入れた" has "$S2/applied" "name: servicemeshoperator3"
check "RHOAI の Subscription を入れた" has "$S2/applied" "name: rhods-operator"
check "channel_from_catalog: カタログの既定の channel に置き換わる (ACM・NFD・GPU の 3 つ)" bash -c "[ \"\$(grep -c 'channel: fake-channel-9' '$S2/applied')\" = 3 ]"
check "channel を書かない Operator (RHOAI) は、マニフェストの channel のまま" bash -c "grep -A8 'name: rhods-operator' '$S2/applied' | grep -q 'channel: stable-3.x'"
check "gpu-setup.sh / acmdeploy.sh / aiagent.sh: Operator を入れず、確認だけ" bash -c "! grep -qE 'install_operator |kind: Subscription' '$ROOT/script/gpu-setup.sh' '$ROOT/script/acmdeploy.sh' && ! grep -q 'name: rhods-operator' '$ROOT/script/aiagent.sh'"
check "developer-hub.sh / connectivitylink.sh: Operator を入れず、確認だけ" bash -c "! grep -qE 'oc apply -f .*(keycloak-operator|developer-hub-operator|connectivitylink-operator)\.yaml' '$ROOT/script/developer-hub.sh' '$ROOT/script/connectivitylink.sh'"
: > "$S2/calls"; : > "$S2/applied"; play "$S2" DH >"$WORK/o3b" 2>&1
check "DH: 2 回目は、何も適用しない (CRD のないもの (Console) は、Subscription で判断する)" test ! -s "$S2/applied"

echo "== operator_only で 1 つだけ"
S3="$WORK/s3"; mkdir -p "$S3"
play "$S3" B -e operator_only=Serverless >"$WORK/o4" 2>&1
check "Serverless だけ入れた" has "$S3/applied" "serverless-operator"
check "ほかは、入れない" hasnt "$S3/applied" "openshift-gitops-operator"

echo "== 失敗: CRD が現れない / CSV が Succeeded にならない / site 未指定"
S4="$WORK/s4"; mkdir -p "$S4"
SLOW=1 play "$S4" A >"$WORK/o5" 2>&1; check "CRD が現れないと、失敗する" test "$?" != 0
S5="$WORK/s5"; mkdir -p "$S5"
NOCSV=1 play "$S5" A >"$WORK/o6" 2>&1; check "CSV が揃わないと、失敗する" test "$?" != 0
ST="$WORK/s6" PATH="$WORK/bin:$PATH" ansible-playbook "$ROOT/playbooks/operators.yml" >"$WORK/o7" 2>&1; check "site 未指定は、失敗する" test "$?" != 0

echo "== シェル側: 入れずに、確認だけ (入っていなければ、案内して失敗する)"
S7="$WORK/s7"; mkdir -p "$S7"
ST="$S7" PATH="$WORK/bin:$PATH" "$ROOT/script/gitops.sh" setup >"$WORK/o8" 2>&1; rc=$?
check "gitops.sh: Operator が無いと失敗する" test "$rc" != 0
check "gitops.sh: Ansible で入れるよう案内する" has "$WORK/o8" "operators"
check "gitops.sh: Operator を入れようとしない (apply しない)" hasnt "$S7/calls" "apply"
check "ocpdeploy.sh: require_operator がある" grep -q "^require_operator()" "$ROOT/script/ocpdeploy.sh"
for crd in tektonconfigs.operator.tekton.dev sites.skupper.io flinkdeployments.flink.apache.org; do
    check "ocpdeploy.sh: $crd を確認する" grep -q "require_operator .* $crd" "$ROOT/script/ocpdeploy.sh"
done
check "aiagent.sh: Operator を入れず、確認だけ" bash -c "grep -q '_require_operator \"OpenShift Pipelines' '$ROOT/script/aiagent.sh' && grep -q '_require_operator \"Streams for Apache Kafka\"' '$ROOT/script/aiagent.sh' && grep -q '_require_subscription \"Streams for Apache Kafka Console\"' '$ROOT/script/aiagent.sh'"
check "developer-hub.sh: Crunchy を入れず、確認だけ" bash -c "! grep -q 'oc apply -f .*crunchy-postgres-operator.yaml' '$ROOT/script/developer-hub.sh'"
for m in acm-operator nfd-operator nvidia-gpu-operator rhoai-operator keycloak-operator developer-hub-operator connectivitylink-operator openshift-pipline openshift-gitops skupper-operator flink-operator crunchy-postgres-operator amq-streams-operator amq-streams-console-operator; do
    check "シェルは、$m のマニフェストを適用しない" bash -c "! grep -n 'oc apply -f .*$m' '$ROOT'/script/ocpdeploy.sh '$ROOT'/script/gitops.sh '$ROOT'/script/aiagent.sh '$ROOT'/script/developer-hub.sh | grep -v '^.*#'"
done

echo "== droneshop.sh: ステージ"
up="$("$ROOT/droneshop.sh" stages 2>&1 | sed -n 's/^up: *//p')"
pos() { echo "$1" | tr ' ' '\n' | grep -n -x "$2" | cut -d: -f1; }
check "up: operators は、platform の前" test "$(pos "$up" operators)" -lt "$(pos "$up" platform)"
check "up: operators は、gitops-setup・skupper-issue の前" test "$(pos "$up" operators)" -lt "$(pos "$up" skupper-issue)"
check "up: operators は、login の後" test "$(pos "$up" operators)" -gt "$(pos "$up" login)"
check "up: serverless (シェル) のステージは、もう無い" test -z "$(pos "$up" serverless)"
check "droneshop.sh が playbooks/operators.yml を呼ぶ" grep -q 'playbooks/operators.yml' "$ROOT/droneshop.sh"

echo "== 一覧と、マニフェスト"
python3 - "$ROOT" >"$WORK/yaml.out" 2>&1 <<'PY'
import sys,yaml,os
r=sys.argv[1]
ops=yaml.safe_load(open(f"{r}/vars/operators.yml"))["operators"]
bad=[]
for o in ops:
    p=f"{r}/{o['manifest']}"
    if not os.path.exists(p): bad.append(o["name"]+": manifest なし"); continue
    docs=[d for d in yaml.safe_load_all(open(p)) if d]
    subs=[d for d in docs if d["kind"]=="Subscription"]
    if len(subs)!=1: bad.append(o["name"]+": Subscription が 1 つではない")
    else:
        key=o.get("subscription") or o.get("csv_prefix")
        if not key: bad.append(o["name"]+": subscription も csv_prefix もない")
        elif subs[0]["metadata"]["name"]!=key and not subs[0]["metadata"]["name"].startswith(key) and subs[0]["spec"]["name"]!=key: bad.append(o["name"]+": 待ち先が Subscription と合わない")
    if not o.get("crds") and not o.get("subscription"): bad.append(o["name"]+": crds も subscription もない")
    for k in ("sites","csv_namespace"):
        if not o.get(k): bad.append(o["name"]+": "+k+" がない")
print("ok" if not bad else "; ".join(bad))
# Ansible ロール側の Serverless のテンプレートと、マニフェストが同じ
a=list(yaml.safe_load_all(open(f"{r}/openshift/openshift-serverless.yaml")))
b=list(yaml.safe_load_all(open(f"{r}/templates/openshift-serverless-sub.yaml.j2")))
print("same" if a==b else "different")
PY
check "一覧の全 Operator に、マニフェスト・CRD・サイトがある" has "$WORK/yaml.out" "^ok$"
check "Serverless: ロールのテンプレートと、マニフェストが同じ" has "$WORK/yaml.out" "^same$"

echo
echo "結果: ${PASS} 件 OK / ${FAIL} 件 NG"
[ "$FAIL" = 0 ]
