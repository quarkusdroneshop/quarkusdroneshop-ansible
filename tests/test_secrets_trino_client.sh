#!/usr/bin/env bash
# datamesh-console-trino が無ければ作ってからシークレットを取る。あれば作らない (偽の oc / curl)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/tmp"
sed -n '/^kc_create_trino_client() {/,/^}/p;/^kc_client_secret() {/,/^}/p' "$ROOT/script/secrets.sh" > "$W/f.sh"
cat > "$W/bin/curl" <<'SH'
#!/bin/sh
out=""; url=""; post=0
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; -X) post=1; shift ;; https://*) url="$1" ;; esac; shift; done
case "$url" in
  */token) echo '{"access_token":"t"}' > "$out" ;;
  */client-secret) echo '{"value":"s3"}' > "$out" ;;
  *clientId=*) if [ -f "$W/exists" ]; then echo '[{"id":"u1"}]' > "$out"; else echo '[]' > "$out"; fi ;;
  */clients) [ $post = 1 ] && { echo created >> "$W/posts"; : > "$W/exists"; printf 201; } ;;
esac
SH
chmod +x "$W/bin/curl"
run() { command rm -f "$W/out"; W="$W" PATH="$W/bin:$PATH" bash -c '
  . "$1"; TMP="$W/tmp"; KC_NS=keycloak; KC_REALM=sso; TRINO_CLIENT=datamesh-console-trino
  warn() { echo "$*"; }
  O() { case "$*" in *route*) echo kc.example ;; *) printf dQ== ;; esac; }
  kc_client_secret A "$W/out"' _ "$W/f.sh" >/dev/null 2>&1; }
run; r=$?
check "無ければ作って、シークレットを取る" bash -c "[ $r = 0 ] && [ \"\$(cat '$W/out')\" = s3 ] && [ \$(wc -l < '$W/posts') = 1 ]"
run; r=$?
check "あれば作らない" bash -c "[ $r = 0 ] && [ \$(wc -l < '$W/posts') = 1 ]"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
