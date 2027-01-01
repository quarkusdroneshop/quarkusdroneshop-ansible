#!/usr/bin/env python3
"""droneshop.sh を、ブラウザーから実行する画面 (自分の PC だけで使う)。

  python3 webui/server.py            # http://127.0.0.1:8765

- 127.0.0.1 だけで受け付ける。Host と Origin を確かめ、POST には専用のヘッダーを求める (ほかのサイトからの操作を防ぐ)。
- 実行できるのは、下の COMMANDS だけ。削除 (down) などは無い。引数はシェルを通さずに渡す。
- 入力待ちには応えない (標準入力は閉じる)。
- ログイン情報 (トークン・パスワード) は、oc login に渡すだけで保存しない。残すのは kubeconfig だけ (init と同じ)。
- ログは、トークンなどを伏せてから、画面に出し、保存する。
- 同時に実行できるのは 1 件。
"""
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = Path(os.environ.get("DRONESHOP_SCRIPT", ROOT / "droneshop.sh"))
STATE = Path(os.environ.get("DRONESHOP_STATE_DIR", ROOT / ".droneshop")) / "webui"
PAGE = Path(__file__).resolve().parent / "index.html"
SITES = ("A", "B", "C", "DH", "F")
COMMANDS = {  # 画面の操作名 → droneshop.sh の引数
    "up": ["up"],
    "publish-apps": ["publish-apps"],
    "status": ["status"],
    "verify": ["verify"],
    "overview": ["overview"],
    "preflight": ["preflight"],
    "history-compare": ["history", "compare"],
    "doctor": ["doctor"],
    "secrets-check": ["secrets", "check"],
    "login": ["login", "--web"],
}
HEADER = "X-Droneshop-UI"
import analyze  # noqa: E402  (droneshop.sh の解析)
import estimate  # noqa: E402  (所要時間の目安)
EXAMPLE = ROOT / "clusters.env.example"
CONFIG = Path(os.environ.get("DRONESHOP_CONFIG", ROOT / "clusters.env"))
# 画面から変えられる設定 (clusters.env の、秘密でないもの)。名前 → (説明, 値の形式)。サイトごとの API URL と AWS プロファイルは、別に扱う
URL = r"https://[A-Za-z0-9.-]+(:[0-9]{2,5})?/?"
CONFIG_VARS = {
    "TOPOLOGY": ("クラスタ構成", r"multi|single|"),
    "PARALLEL": ("サイトの並行実行 (1 で有効)", r"0|1|"),
    "SITES": ("使うサイト (空白区切り)", r"(A|B|C|DH|F)( (A|B|C|DH|F)){0,4}"),
    "DISK_SIZE_GB": ("ノードのディスク (GiB)。空なら広げない", r"[0-9]{2,4}|"),
    "CONSOLE_WATCH_NAMESPACES": ("Kafka Console が監視する Namespace (カンマ区切り)", r"[a-z0-9-]+(,[a-z0-9-]+)*|"),
    "ENABLE_AIAGENT": ("AI Agent Platform も構築する (1/0)", r"[01]"),
    "ENABLE_MCP_GATEWAY": ("MCP の Gateway を作る (1/0。インターネットに公開)", r"[01]"),
    "ENABLE_VLLM": ("vLLM / GPU を構築する (1/0)", r"[01]"),
    "ENABLE_GPU": ("GPU を確保する (1/0。課金が始まる)", r"[01]"),
    "ENSURE_HOURS": ("GPU の自動終了までの時間", r"[0-9]{1,2}"),
    "ENABLE_SERVERLESS": ("Serverless の Operator を入れる (1/0)", r"[01]|"),
    "ENABLE_ACM": ("ACM の Operator を入れる (1/0)", r"[01]|"),
    "ENABLE_GPU_OPERATORS": ("NFD と NVIDIA GPU の Operator を入れる (1/0)", r"[01]|"),
    "ENABLE_RHOAI": ("OpenShift AI と前提の Operator を入れる (1/0)", r"[01]|"),
    "ENABLE_CONNECTIVITY_LINK": ("Connectivity Link の Operator を入れる (1/0)", r"[01]|"),
    "BUILD_IMAGES": ("ローカルソースからイメージをビルドする (1/0)", r"[01]"),
    "APPS_A": ("A サイトのアプリ", r"[a-z0-9-]+( [a-z0-9-]+){0,9}"),
    "APPS_B": ("B サイトのアプリ", r"[a-z0-9-]+( [a-z0-9-]+){0,9}"),
    "APPS_C": ("C サイトのアプリ", r"[a-z0-9-]+( [a-z0-9-]+){0,9}"),
    "APPS_F": ("F (工場) サイトのアプリ", r"[a-z0-9-]+( [a-z0-9-]+){0,9}"),
    "FACTORY_DEMO": ("工場デモを構築する (0/1)", r"[01]"),
    "KEYCLOAK_SITES": ("Keycloak を前提とするサイト", r"(A|B|C|DH|F)( (A|B|C|DH|F)){0,4}"),
    "LLM_API_BASE_URL": ("外部 LLM API の URL", URL + "|"),
    "LLM_MODEL": ("外部 LLM のモデル名", r"[A-Za-z0-9._:/-]{0,60}"),
}
# quay.io から取得するアプリのタグ。空は既定に戻す
for _n, _label in (("DATAMESH_CONSOLE_VERSION", "Console のイメージのタグ"), ("GANGI_VERSION", "Gangi のイメージのタグ"), ("YATA_VERSION", "Yata のイメージのタグ")):
    CONFIG_VARS[_n] = (_label, r"([A-Za-z0-9_][A-Za-z0-9_.-]{0,127})?")

# 入力のヒント: 名前 → (例, 未設定のときの既定, 説明)。画面に、例と説明を出す
CONFIG_HINTS = {
    "TOPOLOGY": ("multi", "multi", "multi: サイトごとに別のクラスタ。single: A・B・C を 1 つのクラスタに集約します。接続先と AWS は 1 つだけ入力します。"),
    "PARALLEL": ("1", "順番に実行", "1 にすると、monitoring、operators、disk、platform (A のあと B と C)、skupper-issue、cicd、factory-prepare を、サイトを並行して実行します。"),
    "SITES": ("A B C DH", "A B C DH", "構築・確認の対象にするサイト。DH を外すなら「A B C」。"),
    "DISK_SIZE_GB": ("250", "広げない", "up の disk ステージが、各ノードのルートディスク (EBS) をこの GiB まで広げます。足りていれば何もしません。"),
    "CONSOLE_WATCH_NAMESPACES": ("", "自動", "Kafka Console の Operator が監視する Namespace。空なら、1 クラスタ構成は openshift-operators と 3 サイトの Namespace、複数クラスタ構成は変えません。operators ステージで反映します。"),
    "ENABLE_AIAGENT": ("1", "1", "1: up で AI Agent Platform もデプロイする。0: 飛ばす。"),
    "ENABLE_MCP_GATEWAY": ("0", "0", "1: up の gateway ステージが、MCP の入口を作ります。インターネットに公開され、デフォルトの証明書と秘密鍵をコピーします。"),
    "ENABLE_SERVERLESS": ("0", "0", "構築の中では使っていません。Knative を試すときは 1。"),
    "ENABLE_ACM": ("0", "0", "script/acmdeploy.sh で複数クラスタを管理するときは 1。"),
    "ENABLE_GPU_OPERATORS": ("", "ENABLE_GPU か ENABLE_VLLM が 1 なら入れる", "DH に NFD と NVIDIA GPU Operator を入れます。"),
    "ENABLE_RHOAI": ("", "ENABLE_AIAGENT と同じ", "DH に OpenShift AI、cert-manager、Service Mesh 3 を入れます。0 にすると aiagent ステージは失敗します。"),
    "ENABLE_CONNECTIVITY_LINK": ("", "ENABLE_MCP_GATEWAY と同じ", "DH に Connectivity Link を入れます (gateway ステージが使います)。"),
    "ENABLE_VLLM": ("0", "0", "1: 旧来の vLLM (GPU ノードの Qwen3) をデプロイする。通常は 0 のままです (Qwen3 は廃止)。"),
    "ENABLE_GPU": ("0", "0", "1: up の gpu ステージが、Qwen4 用の GPU (EC2) を確保します。課金が始まるので、必要なときだけ 1 にします。"),
    "ENSURE_HOURS": ("4", "4", "確保した GPU が、自動で終了するまでの時間 (時間単位、整数)。ENABLE_GPU=1 のときだけ効きます。"),
    "BUILD_IMAGES": ("1", "1", "1: ローカルのソースからイメージをビルドする。0: ビルドを飛ばす (ビルド済みのイメージを使う)。"),
    "DATAMESH_CONSOLE_VERSION": ("0.3.0", "latest", "quay.io/nmushino/datamesh-console のタグ。「イメージの公開 (Quay)」で付けるタグで、console ステージが配備するタグでもあります。"),
    "GANGI_VERSION": ("0.3.0", "latest", "quay.io/nmushino/gangi と gangi-recorder のタグ。「イメージの公開 (Quay)」で付けるタグで、gangi ステージが配備するタグでもあります。"),
    "YATA_VERSION": ("33cceca", "latest (配備は、無ければ最後に公開されたタグ)", "quay.io/nmushino/yata のタグ。「イメージの公開 (Quay)」で付けるタグで、yata ステージが配備するタグでもあります。"),
    "APPS_A": ("web counter", "web counter", "A サイトで確認・起動の対象にするアプリ名 (空白区切り)。"),
    "APPS_B": ("qdca10 qdca10pro inventory", "qdca10 qdca10pro inventory", "B サイトのアプリ名 (空白区切り)。"),
    "APPS_C": ("homeofficebackend homeoffice-ui homecustomer-ui", "homeofficebackend homeoffice-ui homecustomer-ui", "C サイトのアプリ名 (空白区切り)。"),
    "APPS_F": ("factory", "factory", "F (工場) サイトで確認・起動の対象にするアプリ名。F がない間、factory は B で動きます。"),
    "FACTORY_DEMO": ("1", "1", "工場デモ (production-control、factory、サイト間の複製) を構築するか。"),
    "KEYCLOAK_SITES": ("A B C DH", "A B C DH", "Keycloak を前提とするサイト。構築済みなら、自動で飛ばします。"),
    "LLM_API_BASE_URL": ("https://api.anthropic.com/v1/", "(使わない)", "外部の LLM API (OpenAI 互換) の URL。例は Claude (Anthropic) の OpenAI 互換エンドポイントです。GPU が要りません。API キーは、ここに書かず、キーチェーンに入れます。"),
    "LLM_MODEL": ("claude-sonnet-5-6", "(使わない)", "外部 LLM のモデル名。例は Claude Sonnet 5.6 です。"),
}
for _s in SITES:
    CONFIG_HINTS[f"SITE_{_s}_API"] = ("https://api.ocp.xxxxx.sandbox123.opentlc.com:6443", "(空: このサイトは使わない)", "OpenShift の API URL。使うサイトだけ入力します (A・B・C・DH・F のうち、1 つだけでも構いません)。Web コンソールの URL ではありません (console-openshift-console… ではなく api.…:6443)。")
    CONFIG_HINTS[f"SITE_{_s}_AWS_PROFILE"] = (f"droneshop-{_s.lower()}site", "(使わない)", "~/.aws/credentials にあるプロファイルの名前。キー自体は、ここに書きません。disk ステージを使うときだけ必要です。")
for _s in SITES:
    CONFIG_VARS[f"SITE_{_s}_API"] = (f"{_s} の OpenShift API URL", r"https://[A-Za-z0-9.-]+:[0-9]{2,5}|")  # 空: 使わないサイト
    CONFIG_VARS[f"SITE_{_s}_AWS_PROFILE"] = (f"{_s} の AWS プロファイル名", r"[A-Za-z0-9._-]{0,60}")
AWS_KEY_ID = re.compile(r"[A-Z0-9]{16,32}")
AWS_SECRET = re.compile(r"[A-Za-z0-9/+=]{30,80}")


# GitHub のトークン (rhdh-deploy が使う)。書くだけで、値は読み戻さない・返さない
GH_TOKEN = re.compile(r"(gh[pousr]_[A-Za-z0-9]{30,250}|github_pat_[A-Za-z0-9_]{30,250})")


def github_state():
    return {"hasToken": bool(read_config(allowed={"GITHUB_TOKEN": None}).get("GITHUB_TOKEN"))}


def save_github(req):
    token = req.get("token")
    if not isinstance(token, str) or not GH_TOKEN.fullmatch(token.strip()):
        raise ValueError("トークンの形式が合いません (ghp_… / gho_… / github_pat_… で始まります)")
    write_config({"GITHUB_TOKEN": token.strip()}, allowed={"GITHUB_TOKEN": ("GitHub のトークン", GH_TOKEN.pattern)})
    return {"saved": True}


KC_FIELDS = {"initial": "KEYCLOAK_INITIAL_USER_PASSWORD", "users": "KEYCLOAK_USER_PASSWORD"}  # nmushino (管理者) / user1〜user3 (利用者)
KC_PASS = re.compile(r"[\x21\x23-\x5b\x5d-\x7e]{8,128}")  # 印字できる ASCII。空白・引用符 (") ・バックスラッシュは、aiagent.sh が JSON に埋めるため除く


def secrets_env_path():
    return STATE.parent / "secrets.env"


def keycloak_state():
    """Keycloak のパスワードが、secrets.env に保存済みか。値は、読み返さない・返さない"""
    keys = set()
    try:
        for ln in secrets_env_path().read_text(encoding="utf-8").splitlines():
            k, _, v = ln.partition("=")
            if v:
                keys.add(k)
    except OSError:
        pass
    return {n: (k in keys) for n, k in KC_FIELDS.items()}


def save_keycloak(req):
    """nmushino (初期ユーザー=管理者) と user1〜user3 のパスワードを、.droneshop/secrets.env (0600) に保存する。
    droneshop.sh init と同じ場所で、up の aiagent ステージが provision_keycloak に渡す。値は、応答にも、ログにも、出さない"""
    new = {}
    for n, key in KC_FIELDS.items():
        v = req.get(n)
        if v in (None, ""):
            continue
        if not isinstance(v, str) or not KC_PASS.fullmatch(v):
            raise ValueError("パスワードの形式が合いません (8〜128 文字。空白、\" 、\\ は使えません)")
        new[key] = v
    if not new:
        raise ValueError("パスワードを入力してください")
    path = secrets_env_path()
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    try:
        lines = [ln for ln in path.read_text(encoding="utf-8").splitlines() if ln.partition("=")[0] not in new]
    except OSError:
        lines = []
    lines += [f"{k}={v}" for k, v in new.items()]
    old = os.umask(0o077)
    try:
        tmp = path.with_name(path.name + ".tmp")
        tmp.write_text("\n".join(lines) + "\n", encoding="utf-8")
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    finally:
        os.umask(old)
    return {"saved": sorted(n for n, k in KC_FIELDS.items() if k in new)}


def creds_path():
    return Path(os.environ.get("AWS_SHARED_CREDENTIALS_FILE") or Path.home() / ".aws" / "credentials")


def aws_profile(site):
    """サイトの AWS プロファイル名。clusters.env にあればそれ、無ければ droneshop-<サイト> (init と同じ)"""
    return read_config().get(f"SITE_{site}_AWS_PROFILE") or f"droneshop-{site.lower()}"


def aws_state():
    """サイトごとの、AWS の登録状況。Secret Access Key は、読まない・返さない。Access Key ID は、先頭と末尾だけ"""
    import configparser
    cp = configparser.RawConfigParser()
    try:
        cp.read(creds_path(), encoding="utf-8")
    except (OSError, configparser.Error):
        pass
    out = {}
    for site in SITES:
        p = aws_profile(site)
        kid = cp.get(p, "aws_access_key_id", fallback="") if cp.has_section(p) else ""
        out[site] = {"profile": p, "keyId": (kid[:4] + "…" + kid[-4:]) if len(kid) >= 12 else ("設定済み" if kid else ""),
                     "hasSecret": bool(cp.has_section(p) and cp.get(p, "aws_secret_access_key", fallback=""))}
    return out


def save_aws(req):
    """Access Key ID と Secret Access Key を、AWS 標準の認証情報ファイル (~/.aws/credentials) の、プロファイルに書く (0600)。
    clusters.env には、プロファイル名だけを書く。Secret は、応答にも、ログにも、出さない"""
    import configparser
    site, kid, sec = req.get("site"), req.get("accessKeyId"), req.get("secretAccessKey")
    if site not in SITES:
        raise ValueError("サイトの指定が不正です")
    if not isinstance(kid, str) or not AWS_KEY_ID.fullmatch(kid):
        raise ValueError("Access Key ID の形式が合いません (英大文字と数字、16〜32 文字。例: AKIA…)")
    if not isinstance(sec, str) or not AWS_SECRET.fullmatch(sec):
        raise ValueError("Secret Access Key の形式が合いません (英数字と / + =、30〜80 文字)")
    p = aws_profile(site)
    path = creds_path()
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    cp = configparser.RawConfigParser()
    cp.read(path, encoding="utf-8")
    if not cp.has_section(p):
        cp.add_section(p)
    cp.set(p, "aws_access_key_id", kid)
    cp.set(p, "aws_secret_access_key", sec)
    old = os.umask(0o077)
    try:
        with open(path, "w", encoding="utf-8") as f:
            cp.write(f)
    finally:
        os.umask(old)
    os.chmod(path, 0o600)
    if read_config().get(f"SITE_{site}_AWS_PROFILE") != p:
        write_config({f"SITE_{site}_AWS_PROFILE": p})
    return p


def site_kubeconfig(site):
    """サイトの kubeconfig。clusters.env の SITE_<X>_KUBECONFIG があればそれ、無ければ .droneshop/kubeconfig-<サイト>"""
    try:
        for ln in CONFIG.read_text(encoding="utf-8").splitlines():
            m = re.match(rf"^SITE_{site}_KUBECONFIG=(.*)$", ln)
            if m:
                p = Path(os.path.expandvars(m.group(1).strip().strip('"')))
                # init が書くパスは、ホストの絶対パス。コンテナの中には無いので、同名のファイルが .droneshop/ にあれば、そちらを使う (droneshop.sh の site_kc と同じ)
                alt = STATE.parent / f"kubeconfig-{site}"
                if not p.exists() and p.name == f"kubeconfig-{site}" and alt.exists():
                    return alt
                return p
    except OSError:
        pass
    return STATE.parent / f"kubeconfig-{site}"


def check_login(site):
    """OpenShift に、いまログインできているか (oc whoami。読み取りだけ)。API URL との一致も見る"""
    if site not in SITES:
        raise ValueError("サイトの指定が不正です")
    api = read_config().get(f"SITE_{site}_API", "")
    if not api:
        return {"site": site, "configured": False}
    kc = site_kubeconfig(site)
    if not kc.exists():
        return {"site": site, "configured": True, "ok": False, "api": api, "error": "まだログインしていません"}
    env = {**os.environ, "KUBECONFIG": str(kc)}
    try:
        u = subprocess.run(["oc", "whoami"], capture_output=True, text=True, timeout=15, stdin=subprocess.DEVNULL, env=env)
        v = subprocess.run(["oc", "whoami", "--show-server"], capture_output=True, text=True, timeout=15, stdin=subprocess.DEVNULL, env=env)
    except FileNotFoundError:
        return {"site": site, "configured": True, "ok": False, "api": api, "error": "oc コマンドが見つかりません"}
    except subprocess.TimeoutExpired:
        return {"site": site, "configured": True, "ok": False, "api": api, "error": "15 秒たっても応答がありません (VPN・ネットワークを確認してください)"}
    if u.returncode != 0:
        msg = ((u.stderr or u.stdout).strip().splitlines() or ["ログインしていません"])[-1]
        for m in MASKS:
            msg = m.sub("********", msg)
        return {"site": site, "configured": True, "ok": False, "api": api, "error": "ログインが切れています (トークンの期限切れなど): " + msg[:200]}
    server = v.stdout.strip()
    same = server.rstrip("/") == api.rstrip("/")
    return {"site": site, "configured": True, "ok": same, "api": api, "user": u.stdout.strip(), "server": server,
            "error": None if same else f"別のクラスターにログインしています ({server})。API URL を直したか、クラスターを作り直した場合は、もう一度ログインしてください"}


TOKEN_RE = re.compile(r"[A-Za-z0-9._~+/=][A-Za-z0-9._~+/=-]{7,4095}")
USER_RE = re.compile(r"[^-\s\x00-\x1f][^\x00-\x1f]{0,99}")
PASSWORD_RE = re.compile(r"[^\x00-\x1f]{1,256}")
LOGIN_LOCK = threading.Lock()


def in_container():
    return os.path.exists("/run/.containerenv") or os.path.exists("/.dockerenv")


def config_kubeconfig(site):
    """clusters.env に書かれた SITE_<X>_KUBECONFIG の文字列 (無ければ空)"""
    try:
        for ln in CONFIG.read_text(encoding="utf-8").splitlines():
            m = re.match(rf"^SITE_{site}_KUBECONFIG=(.*)$", ln)
            if m:
                return os.path.expandvars(m.group(1).strip().strip('"'))
    except OSError:
        pass
    return ""


def expected_keys(site, kc):
    """接続先の記録 (expected-servers) のキー。コンテナの中のパスと、clusters.env のホストのパスの両方"""
    keys = [os.path.join(os.path.realpath(kc.parent), kc.name)]
    cfg = config_kubeconfig(site)
    if cfg and cfg not in keys:
        keys.append(cfg)
    return keys


def recorded_server(keys):
    found = {}
    try:
        for ln in (STATE.parent / "expected-servers").read_text(encoding="utf-8").splitlines():
            k, _, v = ln.partition("\t")
            if k in keys:
                found[k] = v
    except OSError:
        pass
    return found


def record_server(keys, server):
    store = STATE.parent / "expected-servers"
    try:
        lines = [ln for ln in store.read_text(encoding="utf-8").splitlines() if ln.partition("\t")[0] not in keys]
    except OSError:
        lines = []
    tmp = store.with_name(store.name + ".tmp")
    tmp.write_text("\n".join(lines + [f"{k}\t{server}" for k in keys]) + "\n", encoding="utf-8")
    os.chmod(tmp, 0o600)
    tmp.replace(store)


def login(req):
    """画面で入力したトークンか、ユーザー名とパスワードで oc login し、サイトの kubeconfig (0600) に残す。
    入力した値は、保存・応答・ログに出さない。失敗したら、いまの kubeconfig は変えない"""
    site, method = req.get("site"), req.get("method")
    if site not in SITES:
        raise ValueError("サイトの指定が不正です")
    api = read_config().get(f"SITE_{site}_API", "")
    if not api:
        raise ValueError("先に API URL を入力して、保存してください")
    token, user, password = req.get("token"), req.get("user"), req.get("password")
    cmd = ["oc", "login", api, "--insecure-skip-tls-verify=true"]  # TLS の扱いは init と同じ
    stdin = None
    if method == "token":
        token = token.strip() if isinstance(token, str) else ""
        if not TOKEN_RE.fullmatch(token):
            raise ValueError("トークンの形式が合いません (sha256~… の値を貼り付けてください)")
        cmd.append(f"--token={token}")
        secret = token
    elif method == "password":
        if not isinstance(user, str) or not USER_RE.fullmatch(user):
            raise ValueError("ユーザー名の形式が合いません")
        if not isinstance(password, str) or not PASSWORD_RE.fullmatch(password):
            raise ValueError("パスワードを入力してください")
        cmd += ["-u", user]
        stdin, secret = password + "\n", password  # パスワードは引数にせず、標準入力で渡す
    else:
        raise ValueError("ログインの方法が不正です")

    name = f"kubeconfig-{site}"
    kc = site_kubeconfig(site)
    if kc.name != name:
        raise ValueError(f"clusters.env の SITE_{site}_KUBECONFIG が、別のファイル ({kc}) を指しています。画面からは書き換えません")
    if not kc.parent.is_dir():
        kc = STATE.parent / name

    with LOGIN_LOCK:
        if RUNS.current:
            raise RuntimeError("実行中の処理があります。終わってから、ログインしてください")
        keys = expected_keys(site, kc)
        old = sorted({v for v in recorded_server(keys).values() if v.rstrip("/") != api.rstrip("/")})
        if old and req.get("acceptClusterChange") is not True:
            return {"ok": False, "site": site, "confirmCluster": {"recorded": old[0], "api": api}}
        kc.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        fd, tmp = tempfile.mkstemp(prefix=f".{name}.", dir=kc.parent)  # 0600 で作られる
        os.close(fd)
        env = {**os.environ, "KUBECONFIG": tmp}

        def fail(msg):
            msg = msg.replace(secret, "********") if len(secret) >= 4 else msg
            return {"ok": False, "site": site, "error": mask_plain(msg)[:300]}

        def oc(args, **kw):
            if "input" not in kw:
                kw["stdin"] = subprocess.DEVNULL
            return subprocess.run(args, capture_output=True, text=True, timeout=30, env=env, **kw)

        try:
            r = oc(cmd, **({"input": stdin} if stdin else {}))
            if r.returncode != 0:
                lines = [x for x in (r.stderr + "\n" + r.stdout).splitlines() if x.strip() and "Password:" not in x]
                return fail(" / ".join(lines[-3:]) or "oc login に失敗しました")
            who = oc(["oc", "whoami"])
            srv = oc(["oc", "whoami", "--show-server"])
            if who.returncode != 0 or srv.returncode != 0 or not srv.stdout.strip():
                return fail("ログインの確認 (oc whoami) に失敗しました")
            os.chmod(tmp, 0o600)
            os.replace(tmp, kc)
            record_server(keys, srv.stdout.strip())
            return {"ok": True, "site": site, "user": who.stdout.strip()}
        except FileNotFoundError:
            return fail("oc コマンドが見つかりません")
        except subprocess.TimeoutExpired:  # 例外の文にはコマンド (トークン) が入るので、使わない
            return fail("30 秒たっても応答がありません (API URL・ネットワークを確認してください)")
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)


def check_aws(site):
    """aws sts get-caller-identity で、接続を確かめる (読み取りだけ)。結果は、アカウントと ARN。エラーは、伏せ字にしてから返す"""
    if site not in SITES:
        raise ValueError("サイトの指定が不正です")
    p = aws_profile(site)
    try:
        r = subprocess.run(["aws", "sts", "get-caller-identity", "--profile", p, "--output", "json"], capture_output=True,
                           text=True, timeout=25, stdin=subprocess.DEVNULL, env={**os.environ, "AWS_PAGER": ""})
    except FileNotFoundError:
        return {"ok": False, "profile": p, "error": "aws CLI が見つかりません (brew install awscli)"}
    except subprocess.TimeoutExpired:
        return {"ok": False, "profile": p, "error": "25 秒たっても応答がありません (ネットワークを確認してください)"}
    if r.returncode != 0:
        msg = ((r.stderr or r.stdout).strip().splitlines() or ["失敗しました"])[-1]
        for m in MASKS:
            msg = m.sub("********", msg)
        return {"ok": False, "profile": p, "error": msg[:300]}
    try:
        j = json.loads(r.stdout)
    except ValueError:
        return {"ok": False, "profile": p, "error": "応答を読めません"}
    return {"ok": True, "profile": p, "account": j.get("Account"), "arn": j.get("Arn")}


# source.env (platform ステージが、ロールを podman で動かすときに渡す、フラグ)。値は、podman の --env-file が、そのまま読む (引用符は付けない)。
# CLUSTER_DOMAIN_NAME と TOKEN は、script/ocpdeploy.sh setup が自動で書くので、画面では扱わない (読まない・返さない)
SOURCE_ENV = Path(os.environ.get("DRONESHOP_SOURCE_ENV", ROOT / "source.env"))
SOURCE_VARS = {
    "AMQ_STREAMS": ("AMQ Streams (Kafka) を入れる", r"[yn]"),
    "CONFIGURE_POSTGRES": ("Crunchy PostgreSQL を設定する", r"[yn]"),
    "DELETE_DEPLOYMENT": ("デプロイを削除する (通常は false)", r"true|false"),
    "DEBUG": ("ansible-playbook の詳細表示", r"-v{1,5}"),
}
SOURCE_HINTS = {
    "AMQ_STREAMS": ("y", "y", "y: platform ステージが、AMQ Streams Operator を入れる。A・B・C は、y のままにします。"),
    "CONFIGURE_POSTGRES": ("y", "y", "y: Crunchy PostgreSQL Operator を入れて、設定する。"),
    "DELETE_DEPLOYMENT": ("false", "false", "true にすると、ロールが、デプロイしたものを削除します。通常は false のままです。"),
    "DEBUG": ("-v", "-v", "ansible-playbook に渡すオプション。-v (標準) から -vvvvv (最も詳しい) まで。失敗の調査のときに増やします。"),
}

LINE = re.compile(r"^\s*#?\s*([A-Z][A-Z0-9_]*)=(.*)$")


def read_config(path=None, allowed=None):
    """clusters.env から、画面で変えられる設定の、いまの値を読む (秘密は読まない・返さない)"""
    path = path or CONFIG
    allowed = CONFIG_VARS if allowed is None else allowed
    vals = {}
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError:
        lines = []
    for ln in lines:
        m = re.match(r"^([A-Z][A-Z0-9_]*)=(.*)$", ln)  # コメントアウトされた行は、未設定
        if m and m.group(1) in allowed:
            vals[m.group(1)] = m.group(2).strip().strip('"')
    return vals


def write_config(changes, path=None, allowed=None, quote=True):
    """検査した値だけを、clusters.env に書く。ほかの行 (コメント・秘密・未知の設定) は、そのまま残す。変更前は .bak に退避する"""
    path = path or CONFIG
    allowed = CONFIG_VARS if allowed is None else allowed
    if not isinstance(changes, dict) or not changes:
        raise ValueError("変更がありません")
    for k, v in changes.items():
        if k not in allowed:
            raise ValueError(f"変更できない設定です: {k}")
        if not isinstance(v, str) or not re.fullmatch(allowed[k][1], v):
            raise ValueError(f"値の形式が合いません: {k}")
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError:
        lines = []
    lines = re.sub(r"^(DEBUG=-v+)(?=[A-Z][A-Z0-9_]*=)", r"\1\n", "\n".join(lines), flags=re.M).split("\n")  # つながった行 (DEBUG=-vCLUSTER_…) を直す
    done = set()
    for i, ln in enumerate(lines):
        m = re.match(r"^([A-Z][A-Z0-9_]*)=", ln)
        if m and m.group(1) in changes:
            v = changes[m.group(1)]
            lines[i] = f'{m.group(1)}="{v}"' if quote and " " in v else f"{m.group(1)}={v}"
            done.add(m.group(1))
    for k, v in changes.items():
        if k not in done:
            lines.append(f'{k}="{v}"' if quote and " " in v else f"{k}={v}")
    if path.exists():
        bak = path.with_name(path.name + ".bak")
        bak.write_bytes(path.read_bytes()); os.chmod(bak, 0o600)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text("\n".join(lines) + "\n", encoding="utf-8"); os.chmod(tmp, 0o600)
    tmp.replace(path)
    return sorted(changes)
TEMPLATES_FILE = Path(__file__).resolve().parent / "templates.json"
VAR_NAME = re.compile(r"[A-Z][A-Z0-9_]{0,40}")
SECRETISH = re.compile(r"TOKEN|PASSWORD|PASSWD|SECRET|KEY|CREDENTIAL", re.I)


def user_file():
    return STATE.parent / "webui-templates.json"  # 画面から保存した分 (コミットされない、自分用)。STATE の中に置くと、履歴の一覧が実行の記録と取り違える


def load_json_list(path):
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return []
    return data if isinstance(data, list) else []


def templates():
    """テンプレート (templates.json + 画面から保存した分)。秘密らしい名前の変数は、読み込まない (秘密は、キーチェーンに入れる)"""
    out = []
    cur = current_analysis()
    cmds = {**COMMANDS, **allowed_commands(cur)}
    mine = [dict(t, user=True) for t in load_json_list(user_file()) if isinstance(t, dict)]
    for t in load_json_list(TEMPLATES_FILE) + mine:
        if not isinstance(t, dict) or not isinstance(t.get("id"), str):
            continue
        t["problems"] = template_problems(t, cur, cmds)  # いまの droneshop.sh と合わない点 (画面に ⚠ で出す)
        if t.get("command") not in cmds:
            continue
        t["vars"] = [v for v in t.get("vars", []) if isinstance(v, dict) and VAR_NAME.fullmatch(str(v.get("name", "")))
                     and not SECRETISH.search(v["name"])]
        out.append(t)
    return out


def save_template(req):
    """画面の現在の条件を、テンプレートとして保存する。条件は、実行のときと同じ検査を通す"""
    name = req.get("name")
    if not isinstance(name, str) or not 1 <= len(name.strip()) <= 40:
        raise ValueError("名前は 1〜40 文字で入力してください")
    build_args(req)  # 操作・サイト・ステージの検査
    base = next((x for x in templates() if x["id"] == req.get("template")), None)
    given = build_vars(req) if base else {}
    vars_ = [dict(v, default=given.get(v["name"], v.get("default"))) for v in (base["vars"] if base else [])]
    mine = load_json_list(user_file())
    if len(mine) >= 50:
        raise ValueError("保存できるのは 50 件までです。不要なものを削除してください")
    t = {"id": "u-" + time.strftime("%Y%m%d%H%M%S") + f"-{len(mine)}", "name": name.strip(), "command": req["command"],
         "sites": req.get("sites") or [], "stages": req.get("stages") or [], "fromHere": bool(req.get("fromHere")),
         "dryRun": req.get("dryRun", True) is not False, "vars": vars_}
    user_file().parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    user_file().write_text(json.dumps(mine + [t], ensure_ascii=False, indent=1), encoding="utf-8")
    return t


def delete_template(tid):
    mine = load_json_list(user_file())
    keep = [t for t in mine if not (isinstance(t, dict) and t.get("id") == tid)]
    if len(keep) == len(mine):
        raise ValueError("削除できるのは、画面から保存したテンプレートだけです")
    user_file().write_text(json.dumps(keep, ensure_ascii=False, indent=1), encoding="utf-8")


def build_vars(req):
    """テンプレートの変数を検査して、{名前: 値} にする。定義にない名前・選択肢にない値・形式に合わない値は ValueError"""
    given = req.get("vars") or {}
    if not given:
        return {}
    t = next((x for x in templates() if x["id"] == req.get("template")), None)
    if not t or not isinstance(given, dict):
        raise ValueError("入力項目が不正です")
    defs = {v["name"]: v for v in t["vars"]}
    out = {}
    for k, val in given.items():
        d = defs.get(k)
        if d is None or not isinstance(val, str) or len(val) > 100 or re.search(r"[\x00-\x1f]", val):
            raise ValueError(f"入力項目が不正です: {k}")
        if "choices" in d and val not in d["choices"]:
            raise ValueError(f"選べない値です: {k}")
        if "pattern" in d and not re.fullmatch(d["pattern"], val):
            raise ValueError(f"形式が合いません: {k}")
        out[k] = val
    return out

ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
NOT_COLOR = re.compile(r"\x1b\[[0-9;?]*[A-Za-ln-z]")  # 色 (…m) 以外の制御
MASKS = [
    re.compile(r"sha256~[A-Za-z0-9_\-]+"),
    re.compile(r"eyJ[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+"),
    re.compile(r"gh[pousr]_[A-Za-z0-9]{20,}"),
    re.compile(r"github_pat_[A-Za-z0-9_]{20,}"),
    re.compile(r"(?:AKIA|ASIA)[A-Z0-9]{16}"),
    re.compile(r"(?i)(?<=bearer )[A-Za-z0-9._~+/=\-]{8,}"),
    re.compile(r"(?i)(?:(?<=password=)|(?<=password: )|(?<=token=)|(?<=token: )|(?<=secret=)|(?<=secret: )|(?<=--password )|(?<=--token )|(?<=--token=))[^\s\"',]+"),
]


def mask(line):
    """秘密の値を伏せる。色の指定は残す (伏せた行は、色を外す。色の指定で値が分かれると、見落とすため)"""
    plain = ANSI.sub("", line)
    masked = plain
    for m in MASKS:
        masked = m.sub("********", masked)
    return masked if masked != plain else NOT_COLOR.sub("", line)


def topology():
    """画面の表示を合わせるための、構成と、single で飛ばすステージ (droneshop.sh の SINGLE_SKIP_STAGES)"""
    m = re.search(r'^SINGLE_SKIP_STAGES="([^"]*)"', SCRIPT.read_text(encoding="utf-8"), re.M)
    return {"name": "single" if read_config().get("TOPOLOGY") == "single" else "multi", "skip": m.group(1).split() if m else []}


def stages():
    """droneshop.sh の PLAN_UP を読む (画面と本体がずれないように)"""
    m = re.search(r'^PLAN_UP="([^"]*)"', SCRIPT.read_text(encoding="utf-8"), re.M)
    return [s.split(":")[0] for s in m.group(1).split()] if m else []


# ---- droneshop.sh の解析 (マニフェスト) と、実行を許可したコマンド ----------------------------------------------------
def manifest_file():
    return STATE.parent / "webui-manifest.json"   # 「採用」した解析結果。差の確認と、テンプレートの古さの検査に使う


def allow_file():
    return STATE.parent / "webui-allow.json"      # 実行を許可したコマンド {名前: {"enabled": true, "args": "固定の引数"}}


def current_analysis():
    return analyze.analyze(SCRIPT, EXAMPLE)


def adopted_manifest():
    try:
        return json.loads(manifest_file().read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def allowed_commands(cur=None):
    """許可したコマンド → droneshop.sh の引数。いまの droneshop.sh に分岐があり、対話が要らないものだけ (消えたコマンドは、自動で無効)"""
    try:
        allow = json.loads(allow_file().read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    cur = cur or current_analysis()
    ok = {c["name"]: c for c in cur["commands"] if c["runnable"]}
    out = {}
    for name, a in (allow if isinstance(allow, dict) else {}).items():
        if isinstance(a, dict) and a.get("enabled") and name in ok and name not in COMMANDS:
            out[name] = [name, *str(a.get("args", "")).split()]
    return out


def commands():
    return {**COMMANDS, **allowed_commands()}


ARGS_OK = re.compile(r"[A-Za-z0-9 ._:/=,-]{0,60}")


def save_adoption(req):
    """解析結果を採用する。許可するコマンドは、いまの解析で実行できるものだけ。固定の引数は、検査する"""
    cur = current_analysis()
    ok = {c["name"]: c for c in cur["commands"] if c["runnable"]}
    allow = req.get("allow") or {}
    if not isinstance(allow, dict):
        raise ValueError("許可の指定が不正です")
    clean = {}
    for name, a in allow.items():
        if name in COMMANDS:
            continue  # 最初から使えるものは、対象外
        if name not in ok or not isinstance(a, dict):
            raise ValueError(f"許可できないコマンドです: {name}")
        args = a.get("args", "")
        if not isinstance(args, str) or not ARGS_OK.fullmatch(args) or any(t.startswith("-") and t not in ("--dry-run", "--yes") and not re.fullmatch(r"--[a-z-]+", t) for t in args.split()):
            raise ValueError(f"固定の引数が不正です: {name}")
        clean[name] = {"enabled": bool(a.get("enabled")), "args": args.strip()}
    base = STATE.parent
    base.mkdir(parents=True, exist_ok=True, mode=0o700)
    manifest_file().write_text(json.dumps(cur, ensure_ascii=False, indent=1), encoding="utf-8")
    allow_file().write_text(json.dumps(clean, ensure_ascii=False, indent=1), encoding="utf-8")
    extend_config_vars()
    return {"adopted": True, "enabled": sorted(k for k, v in clean.items() if v["enabled"])}


MAX_UPLOAD = 512 * 1024


def analyze_upload(req):
    """画面で選んだ (ドラッグした) シェルを、解析だけする。実行も保存もしない。許可・採用・テンプレートの対象にもならない (Runner が実行するのは、droneshop.sh だけ)"""
    name, text = req.get("name"), req.get("text")
    if not isinstance(name, str) or not isinstance(text, str) or not name:
        raise ValueError("ファイルの指定が不正です")
    raw = text.encode("utf-8")
    if len(raw) > MAX_UPLOAD:
        raise ValueError("大きすぎます (512KB まで)")
    if "\x00" in text or not (text.startswith("#!") or ".sh" in name.lower() or ".bash" in name.lower()):
        raise ValueError("シェルのファイル (.sh など。先頭が #!) を選んでください")
    return {"current": analyze.analyze_bytes(raw, Path(name).name[:80]), "uploaded": True, "adoptedAt": None, "diff": {"first": True}, "builtin": []}


def analysis_view():
    cur = current_analysis()
    old = adopted_manifest()
    try:
        allow = json.loads(allow_file().read_text(encoding="utf-8"))
    except (OSError, ValueError):
        allow = {}
    for c in cur["commands"]:
        c["builtin"] = c["name"] in COMMANDS
        c["allowed"] = bool((allow.get(c["name"]) or {}).get("enabled")) if not c["builtin"] else True
        c["fixedArgs"] = (allow.get(c["name"]) or {}).get("args", "")
    return {"current": cur, "adoptedAt": old.get("analyzedAt") if old else None, "diff": analyze.diff(old, cur), "builtin": list(COMMANDS)}


def extend_config_vars():
    """採用した解析で見つかった設定変数を、設定画面で編集できるようにする (形式は、安全な文字だけ。秘密らしい名前は、解析の時点で除く)"""
    m = adopted_manifest()
    for v in (m or {}).get("vars", []):
        n = v["name"]
        if n not in CONFIG_VARS and not SECRETISH.search(n) and not analyze.AUTO_VALUE.match(n) and VAR_NAME.fullmatch(n):
            CONFIG_VARS[n] = (v.get("description") or n, r"[A-Za-z0-9 ._:/,=+-]{0,200}")
            CONFIG_HINTS.setdefault(n, (v.get("default") or "", v.get("default") or "(未設定)", (v.get("description") or "解析で見つかった設定です") + " (解析で追加)"))


def template_problems(t, cur=None, cmds=None):
    """テンプレートが、いまの droneshop.sh と合っているか。合わない点を、文で返す (空なら、合っている)"""
    cur = cur or current_analysis()
    out = []
    if t.get("command") not in (cmds or commands()):
        out.append(f"コマンド {t.get('command')} が、いまは使えません")
    known = cur["stages"]
    for s in t.get("stages") or []:
        if s not in known:
            out.append(f"ステージ {s} が、いまの droneshop.sh にありません")
    base = t.get("baseline")
    if base:
        added = [s for s in known if s not in base.get("stages", [])]
        gone = [s for s in base.get("stages", []) if s not in known]
        if gone:
            out.append("解析のときから無くなったステージ: " + ", ".join(gone))
        if added:
            out.append("解析のときから増えたステージ: " + ", ".join(added))
    return out


def save_analysis_template(req):
    """いまの解析結果 (全ステージの順番・設定変数の既定値・オプション) を、テンプレートとして登録する"""
    name = req.get("name")
    if not isinstance(name, str) or not 1 <= len(name.strip()) <= 40:
        raise ValueError("名前は 1〜40 文字で入力してください")
    cur = current_analysis()
    mine = load_json_list(user_file())
    if len(mine) >= 50:
        raise ValueError("保存できるのは 50 件までです。不要なものを削除してください")
    t = {"id": "a-" + time.strftime("%Y%m%d%H%M%S") + f"-{len(mine)}", "name": name.strip(), "command": "up", "sites": [], "stages": [],
         "fromHere": False, "dryRun": True, "vars": [],
         "baseline": {"scriptSha256": cur["scriptSha256"], "analyzedAt": cur["analyzedAt"], "stages": cur["stages"],
                      "options": [o["flag"] for o in cur["options"]], "vars": {v["name"]: v["default"] for v in cur["vars"]}}}
    user_file().parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    user_file().write_text(json.dumps(mine + [t], ensure_ascii=False, indent=1), encoding="utf-8")
    return t


def build_args(req):
    """画面からの指定を、droneshop.sh の引数にする。知らない値は ValueError"""
    command = req.get("command")
    table = commands()
    if command not in table:
        raise ValueError("実行できない操作です")
    args = list(table[command])
    sites = req.get("sites") or []
    if not isinstance(sites, list) or any(s not in SITES for s in sites):
        raise ValueError("サイトの指定が不正です")
    if sites:
        args += ["--site", ",".join(sites)]
    if command == "up":
        known = stages()
        only = req.get("stages") or []
        if not isinstance(only, list) or any(s not in known for s in only):
            raise ValueError("ステージの指定が不正です")
        if only and req.get("fromHere"):
            # 先頭のチェックから、最後まで (--from)。複数チェックしても、いちばん上のものから
            first = min(only, key=known.index) if isinstance(known, list) else only[0]
            args += ["--from", first]
        elif only:
            args += ["--only", ",".join(only)]
        if req.get("dryRun", True) is not False:
            args.append("--dry-run")
    elif command == "publish-apps":
        # quay.io への公開は、取り消せない。指定が無ければ確認だけにする
        if req.get("dryRun", True) is not False:
            args.append("--dry-run")
    elif command not in COMMANDS:
        # 解析で見つかって、許可したコマンド。変更するもの (change・danger) は、既定で --dry-run。実際の実行は、画面で確認した印 (confirmDanger) が要る
        risk = analyze.risk_of(command)
        if risk != "safe":
            if req.get("dryRun", True) is not False:
                args.append("--dry-run")
            else:
                if risk == "danger" and req.get("confirmDanger") is not True:
                    raise ValueError("破壊的になりうる操作です。画面で確認してから実行してください")
                if risk == "danger":
                    args.append("--yes")
    return args


def estimate_plan(req):
    return estimate.plan(SCRIPT, CONFIG, req.get("sites") or [], req.get("stages") or [], bool(req.get("fromHere")))


def estimate_run(req):
    """実行前の目安。構築 (up) だけ。"""
    build_args(req)  # 指定の検査
    if req.get("command") != "up":
        return {"steps": 0}
    steps = estimate_plan(req)
    seconds, unknown = estimate.total(steps, estimate.history(STATE.parent), estimate.parallel_stages(CONFIG))
    return {"steps": len(steps), "seconds": seconds, "unknown": unknown}


def run_eta(meta, step):
    """実行中の構築の、残り時間と完了予定。"""
    req = meta.get("req") or {}
    if not step or req.get("command") != "up" or req.get("dryRun", True) is not False:
        return None
    now = time.time()
    left = estimate.remaining(estimate_plan(req), estimate.history(STATE.parent),
                              step["number"], step["stage"], step["site"], now - step["since"],
                              estimate.parallel_stages(CONFIG), step.get("done", ()))
    return left and {**left, "finishAt": int(now) + left["seconds"]}


def run_result(run_id):
    """構築 (up) の結果。droneshop.sh が残した実行の記録 (runs/<時刻>.json。タグ = この画面の実行 ID) と、起動確認・ログから作る"""
    if not re.fullmatch(r"\d{8}-\d{6}-\d{3}", run_id):
        raise ValueError("ID が不正です")
    base = STATE.parent
    recs = []
    for f in sorted((base / "runs").glob("*.json")):
        try:
            recs.append(json.loads(f.read_text(encoding="utf-8")))
        except ValueError:
            pass
    idx = next((i for i, r in enumerate(recs) if r.get("tag") == run_id), None)
    if idx is None:
        return {"available": False}
    r = recs[idx]
    cols = []
    for st in r["stages"]:
        if st["stage"] not in cols:
            cols.append(st["stage"])
    verify, links = {}, []
    for v in r.get("verify", []):
        d = verify.setdefault(v["site"], {"deploy_ok": 0, "deploy_total": 0, "stopped": [], "ng": [], "routes": [], "data_ok": 0, "data_total": 0, "data_ng": []})
        if v["kind"] == "deploy":
            if v["state"] == "stopped":
                d["stopped"].append(v["name"])
            else:
                d["deploy_total"] += 1
                d["deploy_ok"] += v["state"] == "ok"
                if v["state"] != "ok":
                    d["ng"].append(f'{v["name"]} {v["detail"]}')
        elif v["kind"] == "data":
            d["data_total"] += 1
            d["data_ok"] += v["state"] == "ok"
            if v["state"] != "ok":
                d["data_ng"].append(v["name"])
        elif v["kind"] == "route":
            d["routes"].append({"name": v["name"], "state": v["state"], "code": v["detail"].replace("HTTP-", "")})
            if v.get("host") and v["state"] == "ok":
                links.append({"site": v["site"], "name": v["name"].split("/")[-1], "url": f'https://{v["host"]}/'})
        else:
            d["ng"].append(f'{v["kind"]} {v["detail"]}')
    failure = None
    bad = next((st for st in r["stages"] if st["state"] in ("fail", "timeout")), None)
    if bad:
        tail = ""
        lf = base / "logs" / f'{r["id"]}-{bad["stage"]}-{bad["site"]}.log'
        if lf.exists():
            lines = [ANSI.sub("", x) for x in lf.read_text(encoding="utf-8", errors="replace").splitlines() if x.strip()][-8:]
            tail = "\n".join(mask_plain(x) for x in lines)
        failure = {"stage": bad["stage"], "site": bad["site"], "state": bad["state"], "seconds": bad["seconds"], "tail": tail, "rc": r.get("rc")}
    compare = ""
    if idx > 0:
        p = subprocess.run([sys.executable, "-I", str(ROOT / "script" / "lib" / "run-record.py"), "compare", str(base), recs[idx - 1]["id"], r["id"]],
                           capture_output=True, text=True, timeout=20)
        compare = p.stdout.strip()
    return {"available": True, "id": r["id"], "result": r["result"], "rc": r.get("rc"), "seconds": r["seconds"], "started": r["started"],
            "command": r["command"], "args": r["args"], "sites": r["sites"], "git": r.get("git", {}), "vars": r.get("vars", {}),
            "stages": r["stages"], "columns": cols, "verify": verify, "links": links, "failure": failure, "compare": compare}


def mask_plain(line):
    for m in MASKS:
        line = m.sub("********", line)
    return line


# droneshop.sh が出す、ステージの見出し「━━ [stage] site=X (n/N) ━━」
ANSI = re.compile(r"\x1b\[[0-9;]*m")
STEP_LINE = re.compile(r"^━━ \[([^\]]+)\] site=(\S+) \((\d+)/\d+\)")

DONE_LINE = re.compile(r"^✓ \[([^\]]+)\] site=(\S+) ")


class Runs:
    def __init__(self):
        self.lock = threading.Lock()
        self.current = None  # {"id", "proc"}

    def path(self, run_id, ext):
        if not re.fullmatch(r"\d{8}-\d{6}-\d{3}", run_id):
            raise ValueError("ID が不正です")
        return STATE / f"{run_id}.{ext}"

    def save(self, meta):
        self.path(meta["id"], "json").write_text(json.dumps(meta, ensure_ascii=False), encoding="utf-8")

    def list(self, limit=30):
        out = []
        for f in sorted(STATE.glob("*.json"), reverse=True)[:limit]:
            meta = json.loads(f.read_text(encoding="utf-8"))
            if meta["status"] == "running" and (not self.current or self.current["id"] != meta["id"]):
                meta["status"] = "unknown"  # サーバーを止めたときに実行中だったもの
            out.append(meta)
        return out

    def delete(self, run_id):
        """終わった実行の、記録とログを消す (実行中のものは消さない)"""
        with self.lock:
            if self.current and self.current["id"] == run_id:
                raise RuntimeError("実行中のものは消せません。先に停止してください")
            n = 0
            for ext in ("json", "log"):
                f = self.path(run_id, ext)
                if f.exists():
                    f.unlink(); n += 1
            return n

    def prune(self, keep):
        """新しい keep 件を残して、終わった実行を消す"""
        done = [m["id"] for m in self.list(limit=10000) if m["status"] != "running"]
        old = done[keep:]
        for rid in old:
            self.delete(rid)
        return len(old)

    def start(self, args, env_vars=None, req=None):
        with self.lock:
            if self.current:
                raise RuntimeError("別の実行が終わっていません")
            STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
            now = time.time()
            run_id = time.strftime("%Y%m%d-%H%M%S", time.localtime(now)) + f"-{int(now * 1000) % 1000:03d}"
            proc = subprocess.Popen(["bash", str(SCRIPT), *args], cwd=SCRIPT.parent, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True,
                                    # パイプでも色を付ける (script/lib/colors.sh は、端末のときだけ色を付けるため)
                                    env={**os.environ, "FORCE_COLOR": "1", "DRONESHOP_RUN_TAG": run_id, **(env_vars or {}),
                                         # 実行の記録 (droneshop.sh history) に、変数を残す。秘密は入れない
                                         "DRONESHOP_RUN_VARS": "\x1f".join(f"{k}={v}" for k, v in (env_vars or {}).items())})
            meta = {"id": run_id, "args": args, "status": "running", "rc": None,
                    "started": int(now), "finished": None, "req": req}
            self.current = {"id": run_id, "proc": proc, "stopped": False}
            self.save(meta)
        threading.Thread(target=self._collect, args=(meta, proc), daemon=True).start()
        return meta

    def _collect(self, meta, proc):
        log = self.path(meta["id"], "log")
        with open(log, "w", encoding="utf-8") as out:
            os.chmod(log, 0o600)
            for raw in proc.stdout:
                line = raw.decode("utf-8", "replace")
                plain = ANSI.sub("", line)
                head, end = STEP_LINE.match(plain), DONE_LINE.match(plain)
                if head:
                    prev = self.current.get("step")
                    same = prev and prev["stage"] == head[1] and "∥" in plain
                    self.current["step"] = {"stage": head[1], "site": head[2], "number": int(head[3]),
                                            "since": prev["since"] if same else time.time(), "done": []}
                elif end and self.current.get("step", {}).get("stage") == end[1]:
                    self.current["step"]["done"].append(end[2])
                out.write(mask(line))
                out.flush()
        rc = proc.wait()
        with self.lock:
            stopped = self.current["stopped"]
            meta.update(status="stopped" if stopped else "ok" if rc == 0 else "failed", rc=rc, finished=int(time.time()))
            self.save(meta)
            self.current = None

    def stop(self):
        with self.lock:
            if not self.current:
                return False
            self.current["stopped"] = True
            try:
                os.killpg(self.current["proc"].pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            return True

    def log(self, run_id, offset):
        path = self.path(run_id, "log")
        if not path.exists():
            return "", 0
        with open(path, "rb") as f:
            f.seek(offset)
            data = f.read(512 * 1024)
        data = data[: data.rfind(b"\n") + 1] or data  # 行の途中 (多バイト文字の途中) で切らない
        return data.decode("utf-8", "replace"), offset + len(data)


RUNS = Runs()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def send(self, code, body, ctype="application/json; charset=utf-8"):
        data = body if isinstance(body, bytes) else json.dumps(body, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Content-Security-Policy", "default-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'")
        self.end_headers()
        self.wfile.write(data)

    def local_host(self):
        port = self.server.server_address[1]
        return self.headers.get("Host") in (f"127.0.0.1:{port}", f"localhost:{port}")

    def do_GET(self):
        if not self.local_host():
            return self.send(403, {"error": "forbidden"})
        path, _, query = self.path.partition("?")
        try:
            if path == "/":
                return self.send(200, PAGE.read_bytes(), "text/html; charset=utf-8")
            if path == "/api/meta":
                return self.send(200, {"container": bool(os.environ.get("RUNNER_IN_CONTAINER")), "sites": SITES, "stages": stages(), "topology": topology(), "commands": list(commands()), "risk": {c: analyze.risk_of(c) for c in commands() if c not in COMMANDS}, "templates": templates()})
            if path == "/api/runs":
                runs = RUNS.list()
                current = RUNS.current
                for meta in runs:
                    if current and meta["id"] == current["id"]:
                        meta["eta"] = run_eta(meta, current.get("step"))
                return self.send(200, {"runs": runs})
            m = re.fullmatch(r"/api/login-status/([A-Z]+)", path)
            if m:
                return self.send(200, check_login(m.group(1)))
            if path == "/api/analysis":
                return self.send(200, analysis_view())
            if path == "/api/config":
                return self.send(200, {"values": read_config(), "vars": {k: v[0] for k, v in CONFIG_VARS.items()}, "hints": CONFIG_HINTS, "source": {"values": read_config(SOURCE_ENV, SOURCE_VARS), "vars": {k: v[0] for k, v in SOURCE_VARS.items()},
                                                                      "hints": SOURCE_HINTS, "exists": SOURCE_ENV.exists()}, "aws": aws_state(), "github": github_state(), "keycloak": keycloak_state(), "sites": list(SITES), "loginForm": True, "browserLogin": not in_container(),
                                       "exists": CONFIG.exists()})
            m = re.fullmatch(r"/api/runs/([0-9-]+)/result", path)
            if m:
                return self.send(200, run_result(m.group(1)))
            m = re.fullmatch(r"/api/runs/([0-9-]+)/log", path)
            if m:
                o = re.search(r"offset=(\d+)", query)
                text, offset = RUNS.log(m.group(1), int(o.group(1)) if o else 0)
                return self.send(200, {"text": text, "offset": offset})
        except ValueError as e:
            return self.send(400, {"error": str(e)})
        self.send(404, {"error": "not found"})

    def do_POST(self):
        port = self.server.server_address[1]
        origin = self.headers.get("Origin")
        if (not self.local_host() or self.headers.get(HEADER) != "1"
                or origin not in (None, f"http://127.0.0.1:{port}", f"http://localhost:{port}")):
            return self.send(403, {"error": "forbidden"})
        try:
            length = int(self.headers.get("Content-Length") or 0)
            if length > (MAX_UPLOAD * 3 if self.path == "/api/analysis/upload" else 10000):  # 解析するシェルは、大きくてよい (日本語は、JSON で長くなる)
                raise ValueError("大きすぎます")
            req = json.loads(self.rfile.read(length) or b"{}")
            if not isinstance(req, dict):
                raise ValueError("形式が不正です")
            if self.path == "/api/estimate":
                return self.send(200, estimate_run(req))
            if self.path == "/api/runs":
                return self.send(201, RUNS.start(build_args(req), build_vars(req), {k: req.get(k) for k in ("command", "sites", "stages", "dryRun", "fromHere", "template", "vars")}))
            m = re.fullmatch(r"/api/runs/([0-9-]+)/delete", self.path)
            if m:
                return self.send(200, {"deleted": RUNS.delete(m.group(1))})
            if self.path == "/api/login":  # 応答に、入力した値は含めない
                return self.send(200, login(req))
            if self.path == "/api/github":  # 応答に、トークンは含めない
                return self.send(200, save_github(req))
            if self.path == "/api/keycloak":  # 応答に、パスワードは含めない
                return self.send(200, save_keycloak(req))
            if self.path == "/api/config":
                return self.send(200, {"changed": write_config(req.get("set"))})
            if self.path == "/api/analysis/upload":
                return self.send(200, analyze_upload(req))
            if self.path == "/api/analysis/adopt":
                return self.send(200, save_adoption(req))
            if self.path == "/api/analysis/template":
                return self.send(201, save_analysis_template(req))
            if self.path == "/api/source-env":
                return self.send(200, {"changed": write_config(req.get("set"), SOURCE_ENV, SOURCE_VARS, quote=False)})
            if self.path == "/api/aws":  # 保存して、接続を確かめる。応答に Secret は含めない
                p = save_aws(req)
                return self.send(200, {"saved": p, **check_aws(req["site"])})
            if self.path == "/api/aws/check":
                return self.send(200, check_aws(req.get("site")))
            if self.path == "/api/templates":
                return self.send(201, save_template(req))
            m = re.fullmatch(r"/api/templates/([A-Za-z0-9-]+)/delete", self.path)
            if m:
                delete_template(m.group(1))
                return self.send(200, {"deleted": 1})
            if self.path == "/api/runs/prune":
                keep = req.get("keep")
                if not isinstance(keep, int) or isinstance(keep, bool) or not 0 <= keep <= 1000:
                    raise ValueError("残す件数が不正です")
                return self.send(200, {"deleted": RUNS.prune(keep)})
            if self.path == "/api/stop":
                return self.send(200, {"stopped": RUNS.stop()})
        except ValueError as e:
            return self.send(400, {"error": str(e)})
        except RuntimeError as e:
            return self.send(409, {"error": str(e)})
        self.send(404, {"error": "not found"})


extend_config_vars()  # 採用済みの解析で見つかった設定変数を、設定画面に出す


def main():
    port = int(os.environ.get("PORT", "8765"))
    # 既定は、127.0.0.1 だけ。コンテナの中では、RUNNER_BIND=0.0.0.0 にする (ホスト側で、127.0.0.1 だけに公開する。runner.sh start)。
    # どちらでも、Host が localhost / 127.0.0.1 でないものは、断る
    server = ThreadingHTTPServer((os.environ.get("RUNNER_BIND", "127.0.0.1"), port), Handler)
    print(f"droneshop の画面: http://127.0.0.1:{port}  (Ctrl+C で終了)", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        RUNS.stop()


if __name__ == "__main__":
    sys.exit(main())
