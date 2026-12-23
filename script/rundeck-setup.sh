#!/usr/bin/env bash
# =============================================================================
# script/rundeck-setup.sh — Rundeck に、プロジェクトとジョブ (rundeck/jobs.json) を登録する (何度実行しても、重複しない。ジョブは更新する)
#
#   ./script/rundeck-setup.sh [--dry-run]
#
# ログイン: rundeck/.env の RUNDECK_ADMIN / RUNDECK_ADMIN_PASSWORD を、このスクリプトが読む。画面にも引数にも出さない。
# 環境変数: RUNDECK_URL (既定 http://localhost:4440)  RUNDECK_PROJECT (既定 quarkusdroneshop)  RUNDECK_API (既定 61)
# 失敗したとき (API の認証など): 画面の Jobs → Upload Definition で、rundeck/jobs.json を、手で取り込めます。
# =============================================================================
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
URL="${RUNDECK_URL:-http://localhost:4440}"; URL="${URL%/}"
PROJECT="${RUNDECK_PROJECT:-quarkusdroneshop}"
API="${RUNDECK_API:-61}"
ENVF="${RUNDECK_ENV_FILE:-$ROOT/rundeck/.env}"
JOBS="${RUNDECK_JOBS:-$ROOT/rundeck/jobs.json}"
DRY=0; [ "${1:-}" = "--dry-run" ] && DRY=1
die() { echo "エラー: $*" >&2; exit 1; }
say() { echo "$*"; }
command -v curl >/dev/null || die "curl が必要です"
command -v python3 >/dev/null || die "python3 が必要です"
[ -f "$JOBS" ] || die "$JOBS がありません"
NJOBS="$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$JOBS")" || die "$JOBS が、JSON として読めません"
if [ "$DRY" = 1 ]; then
    say "[dry-run] $URL にログインし、プロジェクト '$PROJECT' を作り (あれば、そのまま)、ジョブ ${NJOBS} 件を、取り込みます (同名は更新):"
    python3 -I -c 'import json,sys
for j in json.load(open(sys.argv[1])): print("  -", j.get("group","")+"/"+j["name"])' "$JOBS"
    exit 0
fi
[ -f "$ENVF" ] || die "$ENVF がありません。先に、Rundeck を起動してください (RUNDECK=1 ./droneshop.sh up か、rundeck/README.md)"

TMP="$(mktemp -d)"; chmod 700 "$TMP"; trap 'command rm -rf "$TMP"' EXIT
JAR="$TMP/jar"

# ログイン用のフォーム (権限 600 のファイル。画面にも引数にも出さない)
python3 -I - "$ENVF" "$TMP/login.txt" <<'PY' || die "$ENVF から、RUNDECK_ADMIN_PASSWORD を読めません"
import sys,os,urllib.parse
d={}
for l in open(sys.argv[1]):
    l=l.rstrip("\n")
    if "=" in l and not l.lstrip().startswith("#"):
        k,v=l.split("=",1); d[k.strip()]=v.strip().strip('"').strip("'")
a=d.get("RUNDECK_ADMIN") or "admin"; p=d.get("RUNDECK_ADMIN_PASSWORD")
if not p: sys.exit(1)
fd=os.open(sys.argv[2],os.O_WRONLY|os.O_CREAT,0o600)
os.write(fd,urllib.parse.urlencode({"j_username":a,"j_password":p}).encode()); os.close(fd)
PY

# ログイン (j_security_check)。成功すると、セッションの Cookie が入る。失敗は、ログイン画面 (/user/login や /user/error) に戻る
code="$(curl -s -m 30 -o /dev/null -w '%{http_code} %{redirect_url}' -c "$JAR" -b "$JAR" --data-binary "@$TMP/login.txt" "$URL/j_security_check")" || die "$URL に接続できません。Rundeck は起動していますか"
command rm -f "$TMP/login.txt"
case "$code" in *"/user/error"*|*"/user/login"*) die "ログインできません。rundeck/.env のパスワードと、起動中の Rundeck (realm.properties) が、違うかもしれません。ボリュームを消して、作り直してください" ;; esac
say "ログインしました ($URL)"

jreq() { # METHOD PATH [JSON ファイル]  → 本体は $TMP/resp、HTTP ステータスを標準出力
    local m="$1" p="$2" f="${3:-}"
    if [ -n "$f" ]; then
        curl -s -m 60 -o "$TMP/resp" -w '%{http_code}' -X "$m" -b "$JAR" -c "$JAR" -H 'Content-Type: application/json' -H 'Accept: application/json' --data-binary "@$f" "$URL$p"
    else
        curl -s -m 60 -o "$TMP/resp" -w '%{http_code}' -X "$m" -b "$JAR" -c "$JAR" -H 'Accept: application/json' "$URL$p"
    fi
}
manual() { echo "  API での登録に失敗しました。画面で、Jobs → Upload Definition から、$JOBS を取り込んでください。" >&2; }

st="$(jreq GET "/api/$API/project/$PROJECT")"
case "$st" in
    200) say "プロジェクト: $PROJECT (ある)" ;;
    404)
        python3 -I -c 'import json,sys; print(json.dumps({"name":sys.argv[1],"config":{"project.description":"quarkusdroneshop のプロビジョニング"}}))' "$PROJECT" > "$TMP/proj.json"
        st="$(jreq POST "/api/$API/projects" "$TMP/proj.json")"
        case "$st" in 2*) say "プロジェクト: $PROJECT (作った)" ;; *) manual; die "プロジェクトを作れません (HTTP $st): $(head -c 200 "$TMP/resp")" ;; esac ;;
    *) manual; die "プロジェクトを確認できません (HTTP $st): $(head -c 200 "$TMP/resp")" ;;
esac

st="$(jreq POST "/api/$API/project/$PROJECT/jobs/import?fileformat=json&dupeOption=update&uuidOption=remove" "$JOBS")"
case "$st" in
    2*) python3 -I -c 'import json,sys
d=json.load(open(sys.argv[1]))
for k,l in (("succeeded","取り込んだ"),("failed","失敗した"),("skipped","飛ばした")):
    for j in d.get(k,[]) or []: print("  %s: %s" % (l, j.get("name")))' "$TMP/resp" 2>/dev/null
        python3 -I -c 'import json,sys; sys.exit(1 if json.load(open(sys.argv[1])).get("failed") else 0)' "$TMP/resp" 2>/dev/null || { manual; die "失敗したジョブがあります"; } ;;
    *) manual; die "ジョブを取り込めません (HTTP $st): $(head -c 200 "$TMP/resp")" ;;
esac
say "完了: $URL を開き、プロジェクト '$PROJECT' の Jobs から実行できます (kubeconfig は、先に ./droneshop.sh login で作ってください)"
