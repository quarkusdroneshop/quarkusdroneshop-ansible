#!/usr/bin/env bash
# この端末の時計と、AWS の時刻を比べる。EC2 は 5 分ほどのずれで AuthFailure になり、キーの誤りに見える。
# Mac のスリープの後は、Podman の仮想マシン (Runner) の時計が遅れることがある。
# 時刻が取れないときは、止めない。   CLOCK_MAX_SKEW (秒、既定 240)
clock_skew_check() {
    local max="${CLOCK_MAX_SKEW:-240}" remote skew
    remote="$(curl -sI --max-time 10 "${CLOCK_CHECK_URL:-https://sts.amazonaws.com}" 2>/dev/null | tr -d '\r' | sed -n 's/^[Dd]ate: *//p' | head -1)"
    [ -n "$remote" ] || return 0
    skew="$(python3 -c 'import sys,time,email.utils; print(int(time.time()-email.utils.parsedate_to_datetime(sys.argv[1]).timestamp()))' "$remote" 2>/dev/null)" || return 0
    [ "${skew#-}" -le "$max" ] && return 0
    {
        echo "エラー: この端末の時計が、AWS の時刻と ${skew#-} 秒ずれています。AWS の認証が失敗するので、ここで止めます。"
        if [ -n "${RUNNER_IN_CONTAINER:-}" ]; then
            echo "  Mac の端末で、次を実行してから、もう一度実行してください (コンテナは止まりません)。"
            echo "    podman machine ssh sudo systemctl restart chronyd"
        else
            echo "  端末の時刻を合わせてから、もう一度実行してください。"
        fi
    } >&2
    return 1
}
