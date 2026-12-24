# 出力の色 (全シェル共通。droneshop.sh と同じ配色)
#   実行するコマンド = 緑 (COLOR_CMD) / コメント・見出し・進行 = 青 (BLUE) / エラー = 赤 (RED) / 警告と結果 = オレンジ (ORANGE)
# 従来の GREEN (成功・結果の表示) と YELLOW (警告) は、結果と警告なので、オレンジにする。
# 端末に出すときだけ色を付ける (ログファイルやパイプには、制御文字を入れない)。NO_COLOR=1 で無効、FORCE_COLOR=1 で強制。
if { [ -t 1 ] || [ -t 2 ] || [ -n "${FORCE_COLOR:-}" ]; } && [ -z "${NO_COLOR:-}" ]; then
    RED=$'\033[31m'; BLUE=$'\033[34m'; ORANGE=$'\033[38;5;208m'; COLOR_CMD=$'\033[32m'; RESET=$'\033[0m'
else
    RED=''; BLUE=''; ORANGE=''; COLOR_CMD=''; RESET=''
fi
GREEN="$ORANGE"; YELLOW="$ORANGE"; CYAN="$BLUE"
