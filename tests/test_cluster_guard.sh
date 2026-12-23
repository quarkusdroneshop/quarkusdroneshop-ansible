#!/usr/bin/env bash
# 接続先の記録 (ガード) と、新規 / 既存の確認を、偽の oc で試す。クラスターにも、本物の .droneshop にも触れない。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/state"
OLD="https://api.ocp.old11.sandbox1.opentlc.com:6443"; NEW="https://api.ocp.new22.sandbox2.opentlc.com:6443"
cat > "$W/bin/oc" <<S
#!/bin/bash
case "\$*" in
 "whoami --show-server") echo "\${FAKE_SERVER:-$NEW}" ;;
 whoami) echo admin ;;
 *login*) exit 0 ;;
esac
S
chmod +x "$W/bin/oc"
KC="$W/state/kubeconfig-A"; : > "$KC"
rec() { printf '%s\t%s\n' "$(cd "$W/state" && pwd)/kubeconfig-A" "$OLD" > "$W/state/expected-servers"; }
# ガード単体 (端末あり: python の pty。入力は $1)
guard_tty() { rec; python3 - "$1" "$ROOT" "$W" "$KC" <<'PY'
import os,pty,sys,signal
ans,root,w,kc=sys.argv[1:5]
signal.alarm(10)
pid,fd=pty.fork()
if pid==0:
    os.environ.update(PATH=w+"/bin:"+os.environ["PATH"],KUBECONFIG=kc,CLUSTER_GUARD_DIR=w+"/state")
    os.execv("/bin/bash",["bash","-c",'. "%s/script/lib/cluster-guard.sh"; cluster_guard; echo GUARD_RC=$?'%root])
os.write(fd,(ans+"\n").encode())
out=b""
try:
    while True:
        d=os.read(fd,4096)
        if not d: break
        out+=d
except OSError: pass
sys.stdout.write(out.decode(errors="replace"))
PY
}
g() { rec; env PATH="$W/bin:$PATH" KUBECONFIG="$KC" CLUSTER_GUARD_DIR="$W/state" "$@" bash -c '. "'"$ROOT"'/script/lib/cluster-guard.sh"; cluster_guard; echo GUARD_RC=$?' </dev/null 2>&1; }

o="$(g)"
check "端末なし: 従来どおり止まり、init での登録し直しを案内する" bash -c "grep -q 'ACCEPT_CLUSTER_CHANGE' <<<'$o' && grep -q 'init' <<<'$o' && ! grep -q GUARD_RC=0 <<<'$o'"
o="$(g env ACCEPT_CLUSTER_CHANGE=1)"
check "ACCEPT_CLUSTER_CHANGE=1: 受け入れる (従来どおり)" grep -q "GUARD_RC=0" <<<"$o"
o="$(guard_tty y)"
check "端末あり y: 記録を更新して続ける" bash -c "grep -q 'GUARD_RC=0' <<<'$o' && grep -q '$NEW' '$W/state/expected-servers'"
o="$(guard_tty "")"
check "端末あり 空 Enter (N): 止める。記録は変えない" bash -c "! grep -q 'GUARD_RC=0' <<<'$o' && grep -q '$OLD' '$W/state/expected-servers'"
o="$(guard_tty n)"
check "端末あり n: 止める" bash -c "! grep -q 'GUARD_RC=0' <<<'$o'"

# init (サイト A だけ。ブラウザでログイン)
init_run() { rec; printf '%s\n1\n\n\n\n\n\n\n\n\n\n\n\n' "$NEW"; }
init() { { printf '%s\n1\n' "$NEW"; printf '%s\n' "$1"; printf '\n\n\n\n\n\n\n\n\n\n\n\n'; } | env PATH="$W/bin:$PATH" DRONESHOP_STATE_DIR="$W/state" "$ROOT/droneshop.sh" init --config "$W/c.env" 2>&1; }
rec; o="$(init y)"
check "init: 別のクラスターなら聞く。y なら、そのサイトの記録を更新する" bash -c "grep -q '別のクラスターです' <<<'$o' && grep -q '新しいクラスターとして記録しました' <<<'$o' && grep -q '$NEW' '$W/state/expected-servers' && ! grep -q '$OLD' '$W/state/expected-servers'"
rec; o="$(init n)"
check "init: N なら、記録を変えない" bash -c "grep -q '$OLD' '$W/state/expected-servers' && grep -q '記録は変えません' <<<'$o'"
printf '%s\t%s\n' "$(cd "$W/state" && pwd)/kubeconfig-A" "$NEW" > "$W/state/expected-servers"; o="$(init y)"
check "init: 同じクラスターなら、聞かない" bash -c "! grep -q '別のクラスターです' <<<'$o'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
