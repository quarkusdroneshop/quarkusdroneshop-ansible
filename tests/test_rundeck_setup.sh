#!/usr/bin/env bash
# script/rundeck-setup.sh を、偽の Rundeck (Python の HTTP サーバー) で試す。本物の Rundeck にも Docker にも、触らない。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'kill $SRV 2>/dev/null; command rm -rf "$W"' EXIT
PW="TEST-PW-5551"
printf 'RUNDECK_ADMIN=admin\nRUNDECK_ADMIN_PASSWORD=%s\n' "$PW" > "$W/env"
cat > "$W/srv.py" <<'PY'
import json,sys,urllib.parse
from http.server import BaseHTTPRequestHandler,HTTPServer
projects=set(); log=open(sys.argv[2],"a"); PW=sys.argv[3]
class H(BaseHTTPRequestHandler):
    def log_message(self,*a): pass
    def _j(self,c,o):
        b=json.dumps(o).encode(); self.send_response(c); self.send_header("Content-Type","application/json"); self.send_header("Content-Length",str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        log.write("GET %s\n"%self.path); log.flush()
        n=self.path.rsplit("/",1)[-1]
        self._j(200 if n in projects else 404,{"name":n} if n in projects else {"error":True})
    def do_POST(self):
        n=int(self.headers.get("Content-Length",0)); raw=self.rfile.read(n).decode()
        if self.path=="/j_security_check":
            f=urllib.parse.parse_qs(raw); ok=f.get("j_password",[""])[0]==PW
            log.write("LOGIN %s\n"%("ok" if ok else "ng")); log.flush()
            self.send_response(302); self.send_header("Location","/menu/home" if ok else "/user/error")
            if ok: self.send_header("Set-Cookie","JSESSIONID=abc; Path=/")
            self.send_header("Content-Length","0"); self.end_headers(); return
        log.write("POST %s %s\n"%(self.path,raw)); log.flush()
        if self.path.endswith("/projects"): projects.add(json.loads(raw)["name"]); return self._j(201,{})
        if "/jobs/import" in self.path:
            return self._j(200,{"succeeded":[{"name":j["name"]} for j in json.loads(raw)],"failed":[],"skipped":[]})
        self._j(404,{})
HTTPServer(("127.0.0.1",int(sys.argv[1])),H).serve_forever()
PY
PORT=$((20000 + RANDOM % 20000))
python3 "$W/srv.py" "$PORT" "$W/log" "$PW" & SRV=$!
for i in $(seq 1 30); do curl -s -o /dev/null "http://127.0.0.1:$PORT/x" && break; sleep 0.2; done
run() { RUNDECK_URL="http://127.0.0.1:$PORT" RUNDECK_ENV_FILE="${ENVF:-$W/env}" "$ROOT/script/rundeck-setup.sh" "$@" 2>&1; }

o="$(run --dry-run)"
check "dry-run: サーバーに接続せず、ジョブの一覧を表示する" bash -c "grep -q 'Operator の導入' <<<'$o' && ! grep -qE 'LOGIN|POST' '$W/log' 2>/dev/null"
o="$(run)"
check "ログインして、プロジェクトを作り、ジョブを取り込む" bash -c "grep -q 'LOGIN ok' '$W/log' && grep -q 'POST /api/61/projects' '$W/log' && grep -q 'POST /api/61/project/quarkusdroneshop/jobs/import?fileformat=json&dupeOption=update' '$W/log'"
check "取り込んだジョブを、表示する" grep -q "取り込んだ: Operator の導入 (Ansible)" <<<"$o"
check "パスワードを、画面に出さない" bash -c "! grep -q '$PW' <<<'$o'"
n1="$(grep -c '^POST /api/61/projects' "$W/log")"
o="$(run)"
check "2 回目は、プロジェクトを作らない (冪等)。ジョブは、更新で取り込む" bash -c "[ \"\$(grep -c '^POST /api/61/projects' '$W/log')\" = '$n1' ] && grep -q 'プロジェクト: quarkusdroneshop (ある)' <<<'$o'"
printf 'RUNDECK_ADMIN=admin\nRUNDECK_ADMIN_PASSWORD=wrong\n' > "$W/env2"
o="$(ENVF="$W/env2" run)"
check "パスワードが違えば、ログインできないと言って止まる" grep -q "ログインできません" <<<"$o"
check "自動で登録できないときの、手で取り込む案内がある" grep -q "Upload Definition" "$ROOT/script/rundeck-setup.sh"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
