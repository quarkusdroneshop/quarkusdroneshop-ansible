#!/usr/bin/env bash
# 段階を指定しない復元は keycloak を含まない。--only で指定すれば含む (計画表示だけ。クラスターには触れない)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
plan() { KUBECONFIG_A="$W/a" KUBECONFIG_B="$W/b" KUBECONFIG_C="$W/c" KUBECONFIG_DH="$W/d" "$ROOT/script/restore-from-backup.sh" --backup "$W" "$@" 2>&1 | grep -a '段階:'; }
o="$(plan)"
check "既定は keycloak を含まない" bash -c "grep -q 'droneshopdb' <<<'$o' && ! grep -q 'keycloak' <<<'$o'"
check "--only で指定すれば含む" grep -q 'keycloak' <<<"$(plan --only keycloak)"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
