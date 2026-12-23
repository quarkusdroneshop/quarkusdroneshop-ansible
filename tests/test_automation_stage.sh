#!/usr/bin/env bash
# automation: サイトごとに自分のサイトの Application だけを適用し、何も起動・Sync しない (偽の oc)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/dp/pipeline" "$W/dp/release/argocd" "$W/dp/dataproduct/p/deploy/argocd" "$W/tk/common-functions/tasks"
echo "    - {name: SITE, value: asite}     #" > "$W/dp/pipeline/pipelinerun.yaml"
: > "$W/dp/release/argocd/application-common.yaml"; : > "$W/tk/common-functions/tasks/git-clone.yaml"
for s in a b c; do : > "$W/dp/dataproduct/p/deploy/argocd/application-${s}site.yaml"; done
printf '#!/bin/sh\necho "$*" >> "%s/calls"\ncase "$*" in *"get deployment"*) exit 1 ;; "create -f -"*) cat > "'"$W"'/pr"; echo pipelinerun.tekton.dev/r1 ;; *"conditions[0].status"*) echo True ;; esac\n' "$W" > "$W/bin/oc"; chmod +x "$W/bin/oc"
run() { : > "$W/calls"; DATAPRODUCTS_DIR="$W/dp" TEKTON_DIR="$W/tk" PATH="$W/bin:$PATH" "$ROOT/script/automation.sh" "$@" >/dev/null 2>&1; }
run site B; r=$?
check "B は bsite の Application と共通だけを適用する" bash -c "[ $r = 0 ] && grep -q 'application-bsite' '$W/calls' && grep -q 'application-common' '$W/calls' && ! grep -qE 'application-(a|c)site' '$W/calls'"
run hub; r=$?
check "DH は受け入れ検査を適用し、AI Agent が無ければ watcher を飛ばして成功する" bash -c "[ $r = 0 ] && grep -q 'onboarding-pipeline' '$W/calls' && grep -q 'pipeline-access' '$W/calls'"
check "DH では PipelineRun を起動せず、Sync もしない" bash -c "! grep -qE '^create -f|sync|patch' '$W/calls'"
run site C; r=$?
check "サイトの SITE で、検査だけの PipelineRun を起動する" bash -c "[ $r = 0 ] && grep -q 'value: csite' '$W/pr' && ! grep -q AUTO_RELEASE '$W/pr'"
RUN_PIPELINE=0 run site C
check "RUN_PIPELINE=0 なら起動しない" bash -c "! grep -q '^create -f' '$W/calls'"
o="$(DRONESHOP_STATE_DIR="$W/st" "$ROOT/droneshop.sh" up --only automation --dry-run --config <(printf 'SITES="A DH"\nSITE_A_API=https://api.ocp.a.sandbox1.opentlc.com:6443\nSITE_DH_API=https://api.ocp.d.sandbox1.opentlc.com:6443\n') 2>&1)"
check "up のステージに入っている" bash -c "grep -q 'automation.sh site A' <<<'$o' && grep -q 'automation.sh hub' <<<'$o'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
