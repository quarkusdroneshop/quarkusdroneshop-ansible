#!/usr/bin/env bash
# up --dry-run: 末尾に結果の要約を出すこと、secrets の承認フロー送信先 (Console の Route 待ち) を、dry-run では失敗にしないことを試す。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/state"
printf '#!/bin/bash\ncase "$*" in "whoami --show-server") echo x ;; whoami) echo u ;; esac\nexit 0\n' > "$W/bin/oc"; chmod +x "$W/bin/oc"
printf 'SITES="A DH"\nSITE_A_API=https://api.ocp.aaaaa.sandbox1.opentlc.com:6443\nSITE_DH_API=https://api.ocp.ddddd.sandbox1.opentlc.com:6443\n' > "$W/c.env"
run() { env PATH="$W/bin:$PATH" DRONESHOP_STATE_DIR="$W/state" "$ROOT/droneshop.sh" up "$@" --config "$W/c.env" 2>&1; echo "rc=$?"; }
o="$(run --dry-run --only disk,gpu)"
check "dry-run の末尾に、結果の要約を出す" grep -q "dry-run の結果: ステージ 2 個 (サイト別に延べ 3 回)" <<<"$o"
check "要約は、何も実行していないことを示す" grep -q "何も実行していません" <<<"$o"
check "終了コードは 0" grep -q "rc=0" <<<"$o"
o="$(run --dry-run --only secrets)"
check "secrets: Console の Route が無くても、dry-run では失敗にしない" bash -c "! grep -q '失敗: \[' <<<'$o' && grep -q 'rc=0' <<<'$o'"
check "secrets: 実行時に Route が作られることを案内する" grep -q "console ステージで作られるため" <<<"$o"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
