#!/usr/bin/env bash
# platform をサイトごとに並行して動かしても、トークン・作業フォルダー・一時ファイルが混ざらないこと
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W="$(mktemp -d /tmp/plat.XXXXXX)"; trap 'command rm -rf "$W"' EXIT
mkdir -p "$W/repo/files" "$W/ws"; ln -s "$W/ws" "$W/link"; : > "$W/repo/files/env.variables"
printf '#!/bin/bash\nsleep 1\necho "$TOKEN $CLUSTER_DOMAIN_NAME $HOME $PLATFORM_TMP $PWD"\n' > "$W/repo/files/quickstart.sh"; chmod +x "$W/repo/files/quickstart.sh"
for s in A B; do printf 'TOKEN=tok-%s\nCLUSTER_DOMAIN_NAME=dom-%s\n' $s $s > "$W/env-$s"; done
sed -n '/^platform_native() {/,/^}/p' "$ROOT/script/ocpdeploy.sh" | sed -e "s#ws=/opt/workspace#ws=$W/link#" -e "s#in /tmp/\*)#in /tmp/*|/private/tmp/*)#" > "$W/fn.sh"   # macOS は /tmp が /private/tmp
for s in A B; do
  ( RED=; RESET=; REPO_ROOT="$W/repo"; ENV_FILE=source.env; ENV_PATH="$W/env-$s"; PLATFORM_SITE=$s; NATIVE_HOME="$W/home"; . "$W/fn.sh"; platform_native > "$W/out-$s" 2>&1 ) &
done
wait
ng=0
check() { if eval "$2"; then echo "  OK   $1"; else echo "  NG   $1"; ng=1; fi; }
for s in A B; do
  l="$(tail -1 "$W/out-$s")"
  check "$s: 自分のトークンとドメイン" '[[ "$l" == "tok-'$s' dom-'$s' "* ]]'
  check "$s: 自分の HOME・一時ファイル・作業フォルダー" '[[ "$l" == *"/home-'$s' "*"/home-'$s'/tmp "*"/ws-'$s'" ]]'
done
check "一時ファイルの固定名が残っていない" '! grep -nE "/tmp/(tags|deploy-quarkus)" "$ROOT/files/deploy-quarkusdroneshop-ansible.sh"'
exit $ng
