# デプロイで使う別リポジトリを、quarkusdroneshop-ansible の隣に用意する (droneshop.sh の init / repos)。
# 無いものだけ clone する。すでにあるフォルダには触らない (pull もブランチの切り替えもしない)。
# URL は clusters.env の REPO_URL_<名前> で変えられる (fork を使う場合)。置き場所は REPOS_DIR (既定: ひとつ上)。
# bash 3.2 (macOS) で動くように、連想配列は使わない。

# 形式: フォルダ名|既定の URL|使う処理
REPO_LIST='tekton-pipelines|https://github.com/quarkusdroneshop/tekton-pipelines.git|CI/CD
datamesh-dataproducts|https://github.com/nmushino/datamesh-dataproducts.git|データプロダクト
developerhub-skeleton|https://github.com/quarkusdroneshop/developerhub-skeleton.git|Developer Hub
datamesh-ai-agent-platform|https://github.com/nmushino/enterprise-ai-agent-platform.git|AI Agent
datamesh-console|https://github.com/nmushino/datamesh-console.git|Console
datamesh-gangiperformancesuite|https://github.com/nmushino/datamesh-gangiperformancesuite.git|Gangi
datamesh-yatasecurityinsight|https://github.com/nmushino/datamesh-yatasecurityinsight.git|Yata'

repo_url() { # <フォルダ名> <既定の URL>
    local var="REPO_URL_$(printf '%s' "$1" | tr 'a-z-' 'A-Z_')"
    printf '%s' "${!var:-$2}"
}

repo_clone_missing() {
    local dest="${REPOS_DIR:-$(dirname "$ROOT_DIR")}" name url use missing="" failed="" ans=""
    say "リポジトリの準備 ($dest)"
    while IFS='|' read -r name url use; do
        url="$(repo_url "$name" "$url")"
        if [ -e "$dest/$name" ]; then
            echo "  ✓ $name (あり)"
        else
            echo "  ✗ $name ($use) ← $(printf '%s' "$url" | sed -E 's#(://)[^/@]+@#\1#')"
            missing="$missing $name"
        fi
    done <<< "$REPO_LIST"
    [ -n "$missing" ] || { ok "  すべて揃っています"; return 0; }
    [ "${DRY_RUN:-0}" = 1 ] && return 0
    command -v git >/dev/null 2>&1 || { err "  git がありません"; return 1; }
    if [ "${YES:-0}" != 1 ]; then
        if [ ! -t 0 ]; then warn "  clone していません。端末で ./droneshop.sh repos を実行してください (確認を省くには --yes)"; return 0; fi
        read -rp "  無いリポジトリを clone しますか？ (Y/n): " ans
        case "$ans" in n|N|no|NO) warn "  clone しませんでした (あとで: ./droneshop.sh repos)"; return 0 ;; esac
    fi
    while IFS='|' read -r name url use; do
        case " $missing " in *" $name "*) ;; *) continue ;; esac
        url="$(repo_url "$name" "$url")"
        echo "  → clone: $name"
        # 認証が要る URL で、入力待ちのまま止まらないようにする
        GIT_TERMINAL_PROMPT=0 git clone -q "$url" "$dest/$name" </dev/null || failed="$failed $name"
    done <<< "$REPO_LIST"
    [ -z "$failed" ] || { err "  clone できなかったもの:$failed (URL と権限を確認して、./droneshop.sh repos)"; return 1; }
    ok "  clone しました:$missing"
}
