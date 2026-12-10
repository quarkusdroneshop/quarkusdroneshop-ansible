# Connectivity Link (agent-gateway)

DH クラスターの orchestrator API を、Red Hat Connectivity Link (Kuadrant) の Gateway 配下に置く構成。

## 構成

| 項目 | 内容 |
|---|---|
| 入口 | `https://agent-api.apps.ocp.7pfxz.sandbox213.opentlc.com` (Gateway `agent-gateway`, namespace `connectivitylink`) |
| 転送先 | `ai-agent-platform/ai-agent-orchestrator:8000` (ReferenceGrant で許可) |
| 認証 | AuthPolicy `orchestrator-auth`。Keycloak `ai-agent` レルムの JWT を**全経路で必須**にする |
| DNS | `openshift-ingress/DNSRecord agent-gateway-agent-api` が、このホスト名だけを Gateway の ELB に向ける |
| TLS | Secret `agent-gateway-tls` (デフォルトのワイルドカード証明書のコピー) |
| 定義 | `openshift/agent-gateway.yaml` / 適用: `./script/connectivitylink.sh agent` |

## 使い分け (重要)

**Datamesh Console のブラウザは、この Gateway を使わない。** 従来の Route
(`ai-agent-orchestrator-ai-agent-platform.apps...`) に直接つなぐ。理由:

- ブラウザの CORS プリフライト (`OPTIONS`) は `Authorization` ヘッダーを付けないため、全経路で JWT を要求する
  この Gateway では 401 になり、別オリジンの Console から呼べない。
- Gateway API の CORS フィルターは実験チャンネルの機能で、このクラスターの CRD (v1.4.1 standard) に無い。
- Envoy では認証 (Kuadrant の Wasm) が CORS より先に動くため、EnvoyFilter でも回避できない見込み。
- Console から使う必要が出たら、Console のサーバー経由 (同一オリジン) で中継する方式にする。

ブラウザは Route 経由でも、orchestrator 側の Keycloak 検証 (`AUTH_ENFORCE=true`、401/403) で保護されている。

この Gateway は、**サーバー間の呼び出し** (watcher、Developer Hub、外部 API クライアント) 向け。
いずれも `Authorization: Bearer <Keycloak の JWT>` を付けること。

## 既知の制約

- 認証の除外 (`when` で `OPTIONS`、`/health` を除く) は使えない。RHCL 1.4.3 の Wasm shim が
  `Failed to evaluate message builder: CelError::Resolve { NoSuchOverload }` で接続を切る
  (RateLimitPolicy を外しても再現)。
- RateLimitPolicy (chat を 1 分 20 回/ユーザー) は未適用。
- Gateway の `/health` は 401 になる。ヘルスチェックは Service を直接見ること。

## 運用

```bash
./script/connectivitylink.sh status                       # 状態確認
COPY_DEFAULT_CERT=1 ./script/connectivitylink.sh agent    # 適用 (証明書が無いときだけコピー)
./script/connectivitylink.sh cleanup                      # 関連リソースの削除 (operator 本体は残る)
```
