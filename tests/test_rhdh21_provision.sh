#!/usr/bin/env bash
# 新規構築の RHDH が 2.1 の経路になっていることと、integrity の書き換え (偽の oc) を試す
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
S="$ROOT/script/developer-hub.sh"
sed -n '/^deploy() {/,/^}/p' "$S" > "$W/deploy"

check "Operator は fast-2.1 チャンネル" grep -qx '  channel: fast-2.1' "$ROOT/openshift/developer-hub-operator.yaml"
check "Backstage CR のイメージは rhdh-hub-custom:2.1" grep -q 'rhdh-hub-custom:2.1$' "$ROOT/openshift/developer-hub.yaml"
check "deploy は 2.1 版の ConfigMap を使い、1.10 版を apply しない" bash -c "grep -q 'app-config-rhdh-2.1.yaml' '$W/deploy' && grep -q 'dynamic-plugins-rhdh-2.1.yaml' '$W/deploy' && ! grep -qE 'oc apply .*(app-config-rhdh|dynamic-plugins-rhdh)\.yaml' '$W/deploy'"
check "deploy は plugin-proxy-server → integrity → ConfigMap → Backstage CR の順" bash -c "
  n() { grep -n \"\$1\" '$W/deploy' | head -1 | cut -d: -f1; }
  a=\$(n 'plugin-server.yaml\" -n'); b=\$(n '_update_integrity_21'); c=\$(n 'oc apply -f \"\$_plugins_tmp\"'); d=\$(n 'developer-hub.yaml\" -n')
  [ \$a -lt \$b ] && [ \$b -lt \$c ] && [ \$c -lt \$d ]"
check "droneshop.sh は 2.1 のイメージを見て、customimage-21 を呼ぶ" bash -c "grep -q 'get istag rhdh-hub-custom:2.1' '$ROOT/droneshop.sh' && grep -q 'developer-hub.sh\" customimage-21 || return 1' '$ROOT/droneshop.sh'"
check "PLUGINS_21 は plugin-server.yaml が固めるプラグインと一致する" bash -c "
  a=\$(sed -n 's/^PLUGINS_21=\"\(.*\)\"/\1/p' '$S' | tr ' ' '\n' | sort)
  b=\$(grep -o 'tarball/internal-plugin-.*-dynamic-0.1.0.tgz' '$ROOT/openshift/plugin-server.yaml' | sed 's|.*internal-plugin-||;s|-dynamic-0.1.0.tgz||' | sort)
  [ -n \"\$a\" ] && [ \"\$a\" = \"\$b\" ]"

check "redeploy rhdh は update-plugin-21 を呼ぶ (1.10 用は呼ばない)" bash -c "grep -q 'developer-hub.sh\" update-plugin-21 ;;' '$ROOT/droneshop.sh' && ! grep -q 'developer-hub.sh\" update-plugin ;;' '$ROOT/droneshop.sh'"

# integrity の書き換え
sed -n '/^PLUGINS_21=/p;/^_update_integrity_21() {/,/^}/p' "$S" > "$W/fn.sh"
mkdir "$W/bin"
cat > "$W/bin/oc" <<'SH'
#!/bin/sh
case "$*" in
  *"get pod"*) echo "plugin-proxy-server-x 1/1 Running 0 1m" ;;
  *exec*)
    case "$*" in *"$MISSING"*) exit 0 ;; esac
    printf 'ab%.0s' $(seq 1 64); echo ;;
esac
SH
chmod +x "$W/bin/oc"
run() { # mode missing
    cp "$ROOT/openshift/dynamic-plugins-rhdh-2.1.yaml" "$W/p.yaml"
    MISSING="$2" PATH="$W/bin:$PATH" bash -c '. "$2"; . "$1"; RHDH_NAMESPACE=ns; _update_integrity_21 "$2" "$3" $PLUGINS_21' _ "$W/fn.sh" "$W/p.yaml" "$1" >"$W/out" 2>&1
}
want="sha512-$(python3 -c 'import base64;print(base64.b64encode(bytes.fromhex("ab"*64)).decode())')"
run strict __none__; rc=$?
check "5 つの integrity が、配信される tgz の値になる" bash -c "[ $rc = 0 ] && [ \$(grep -c \"integrity: '$want'\" '$W/p.yaml') = 5 ]"
run strict data-catalog; rc=$?
check "strict: tgz が 1 つでも無ければ失敗し、yaml は変えない" bash -c "[ $rc != 0 ] && cmp -s '$W/p.yaml' '$ROOT/openshift/dynamic-plugins-rhdh-2.1.yaml'"
run skip-missing data-catalog; rc=$?
check "skip-missing: 無いものを飛ばして、残りを更新する" bash -c "[ $rc = 0 ] && [ \$(grep -c \"integrity: '$want'\" '$W/p.yaml') = 4 ]"
# 前提の確認 (偽の oc)
sed -n '/^_check_rhdh21_prereq() {/,/^}/p' "$S" > "$W/pre.sh"
printf '#!/bin/sh\ncase "$*" in *"get csv"*) echo "$CSV Succeeded" ;; *statefulset*) echo "$DBIMG" ;; esac\n' > "$W/bin/oc"
pre() { CSV="$1" DBIMG="$2" PATH="$W/bin:$PATH" bash -c '. "$1"; RHDH_NAMESPACE=ns; _check_rhdh21_prereq' _ "$W/pre.sh" >/dev/null 2>&1; }
pre rhdh-operator.v1.10.10 ""; r1=$?
pre rhdh-operator.v2.1.1 "x/postgresql-15@sha256:a"; r2=$?
pre rhdh-operator.v2.1.1 ""; r3=$?
pre rhdh-operator.v2.1.1 "x/postgresql-18@sha256:a"; r4=$?
check "1.10 の Operator では止まる" [ $r1 != 0 ]
check "PostgreSQL 15 の DB が残っていれば止まる" [ $r2 != 0 ]
check "2.1 で、DB が無いか 18 なら通る" [ "$r3$r4" = 00 ]
# AI Agent の仮の値 (偽の oc)
sed -n '/^_ensure_aiagent_placeholder() {/,/^}/p' "$S" > "$W/ph.sh"
printf '#!/bin/sh\ncase "$*" in "get secret"*) printf "%%s" "$CUR" ;; patch*) echo "$*" >> "$W/patched" ;; esac\n' > "$W/bin/oc"
ph() { rm -f "$W/patched"; W="$W" CUR="$1" PATH="$W/bin:$PATH" bash -c '. "$1"; RHDH_NAMESPACE=ns; _ensure_aiagent_placeholder' _ "$W/ph.sh" >/dev/null 2>&1; }
ph ""
check "AI Agent のシークレットが空なら、仮の値を入れる" grep -q 'not-configured' "$W/patched"
ph "c2VjcmV0"
check "値があれば変えない" [ ! -e "$W/patched" ]
# DB の復元 (偽の oc)
sed -n '/^_find_rhdh_dump() {/,/^}/p;/^_auto_restore_data() {/,/^}/p' "$S" > "$W/rs.sh"
mkdir -p "$W/repo/a" "$W/repo/backup-dh-export/rhdh"
: > "$W/repo/backup-dh-export/rhdh/postgres-all.sql.gz"
found="$(bash -c '. "$3"; . "$1"; REPO_ROOT="$2"; _find_rhdh_dump' _ "$W/rs.sh" "$W/repo/a" "$(dirname "$S")/lib/backup-dir.sh")"
check "既定で backup-dh-export/rhdh/postgres-all.sql.gz を見つける" bash -c "[ \"$found\" -ef '$W/repo/backup-dh-export/rhdh/postgres-all.sql.gz' ]"
printf '#!/bin/sh\nprintf "%%s" "$MARK"\n' > "$W/bin/oc"
ar() { MARK="$1" PATH="$W/bin:$PATH" bash -c '. "$1"; RHDH_NAMESPACE=ns; restore_data() { echo RESTORED; }; _auto_restore_data' _ "$W/rs.sh" "$(dirname "$S")/lib/backup-dir.sh"; }
check "復元済みなら自動では復元しない" bash -c "! grep -q RESTORED <<<'$(ar postgres-all.sql.gz)'"
check "未復元なら復元する" grep -q RESTORED <<<"$(ar '')"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
