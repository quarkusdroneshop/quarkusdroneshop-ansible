#!/usr/bin/env bash
# platform ステージのロールの入れ方 (install_role) を、偽の ansible-galaxy で試す。
#   使い方: ./tests/test_platform_role_source.sh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/home" "$W/repo/files" "$W/repo/tasks" "$W/repo/templates"
printf '#!/bin/sh\necho "$@" >> "%s/galaxy.log"\n' "$W" > "$W/bin/ansible-galaxy"; chmod +x "$W/bin/ansible-galaxy"
sed -n '/^function install_role(){/,/^}/p' "$ROOT/files/deploy-quarkusdroneshop-ansible.sh" > "$W/repo/files/fn.sh"
echo "- local" > "$W/repo/tasks/main.yml"; echo x > "$W/repo/templates/a.j2"
R="$W/home/.ansible/roles/quarkusdroneshop-ansible"
run() { env HOME="$W/home" PATH="$W/bin:$PATH" USE_SUDO= "$@" bash -c 'source "$0"; install_role' "$W/repo/files/fn.sh" >/dev/null; }
mkdir -p "$R/tasks"; echo old > "$R/tasks/stale.yml"
run
check "手元の tasks を使う" grep -q local "$R/tasks/main.yml"
check "templates も写す" test -f "$R/templates/a.j2"
check "前のロールは残さない" test ! -e "$R/tasks/stale.yml"
check "GitHub には取りに行かない" test ! -e "$W/galaxy.log"
run ROLE_SOURCE=git
check "ROLE_SOURCE=git は GitHub から取る" grep -q 'git+https' "$W/galaxy.log"
run ROLE_SOURCE=git DEVELOPMENT=true
check "DEVELOPMENT=true は dev ブランチ" grep -q '\.git,dev$' "$W/galaxy.log"
command rm -f "$W/galaxy.log" "$W/repo/tasks/main.yml"; run
check "手元にロールが無ければ GitHub から取る" grep -q 'git+https' "$W/galaxy.log"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
