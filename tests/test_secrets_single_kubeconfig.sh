#!/usr/bin/env bash
# secrets.sh の kc(): single は、どのサイトも A の接続情報を使う。クラスタには触れない。
cd "$(dirname "$0")/.."
NG=0; check() { if [ "$2" = "$3" ]; then echo "  OK   $1"; else echo "  NG   $1 ($2)"; NG=1; fi; }
STATE_DIR=/state
eval "$(grep '^kc()  {' script/secrets.sh)"
SITE_KUBECONFIG_A=/k/a SITE_KUBECONFIG_B=/k/b
check "multi は、サイトの接続情報" "$(TOPOLOGY=multi kc B)" /k/b
check "single は、A の接続情報" "$(TOPOLOGY=single kc B)" /k/a
check "single の DH も、A" "$(TOPOLOGY=single kc DH)" /k/a
unset SITE_KUBECONFIG_A
check "指定が無ければ、既定の A" "$(TOPOLOGY=single kc C)" /state/kubeconfig-A
exit $NG
