#!/usr/bin/env bash
# Console を quay.io のイメージで配備することを、偽の oc で試す。クラスタには接続しない。
#   使い方: ./tests/test_console_image.sh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
S="$ROOT/script/datamesh-console.sh"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
eval "$(sed -n '/^console_image_ref() {/,/^}/p' "$S")"
RED=; RESET=; IMAGE_REPO=quay.io/x/console; IMAGE_TAG=latest
oc() { echo '{"digest":"sha256:abc"}'; }
check "タグを digest にする" test "$(console_image_ref)" = quay.io/x/console@sha256:abc
oc() { return 1; }
o="$(console_image_ref 2>&1)"; rc=$?
check "取得できなければ、失敗する" test "$rc" != 0
check "公開の方法を出す" grep -q 'push-images.sh' <<<"$o"
check "クラスタでビルドしない" bash -c "! grep -qE 'start-build|kind: BuildConfig|kind: ImageStream' '$S'"
check "Deployment は、そのイメージを使う" grep -q 'image: ${image}' "$S"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
