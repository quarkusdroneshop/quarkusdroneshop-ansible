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

## MCP の入口 (mcp-gateway)

`./script/connectivitylink.sh deploy` は、`mcp.<apps ドメイン>` の Gateway、mcp-server への HTTPRoute、AuthPolicy
(Keycloak `ai-agent` レルムの JWT。orchestrator の入口と同じ) と認可 (レルムロール `admin` を持つ利用者だけ) を適用する。証明書と DNSRecord の扱いは `agent` と同じ
(証明書が無いときは `COPY_DEFAULT_CERT=1`)。ドメインサービスの REST / GraphQL API は載せない。レート制限は、下の不具合のため適用しない。

監査ログは 2 か所で見る。誰が何を呼んだかは mcp-server のログ (`"event": "mcp_audit"` の行)、
拒否された呼び出し (401 / 403) は Gateway の Pod のアクセスログ。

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
- RateLimitPolicy (chat を 1 分 20 回/ユーザー) は未適用。原因と経緯は、次の「不具合の記録」を参照。
- Gateway の `/health` は 401 になる。ヘルスチェックは Service を直接見ること。

## 不具合の記録: RateLimitPolicy (RHCL 1.4.3)

- 記録日: 2026-12-10
- 対象: Red Hat Connectivity Link (`rhcl-operator`) v1.4.3 / Istio 1.28.10 (OCP の Gateway API)
- 状態: **未解決**。ユーザー単位のレート制限は、まだ使えない。

**症状**
- ユーザー単位 (`auth.identity.sub`) の RateLimitPolicy を付けると、Wasm shim が次のエラーを出し、接続が切れる。
  - `EvaluationError` (認証されていないリクエストで `auth.identity.sub` を評価できない)
  - `Failed to evaluate message builder: CelError::Resolve { NoSuchOverload }`
- 認証の除外 (`when` で `OPTIONS`、`/health`) でも、同じ `NoSuchOverload` が出る。RateLimitPolicy を外しても再現する。

**試して、だめだったこと**
1. `has()` で守ったカウンター: 同じエラー。
2. HTTPRoute を 2 つに分ける: Kuadrant は、Gateway API の優先順位に関係なく、一致するすべてのルートにポリシーを適用する。
3. ルール単位の `sectionName` 指定: 効かない。
4. Gateway API の CORS フィルター: 入っている CRD (v1.4.1 standard channel) に無い。

**いまの運用**
- AuthPolicy `orchestrator-auth` だけを適用する (全経路で Keycloak の JWT が必須。除外なし)。
- Console のブラウザは、従来の Route を使い続ける (プリフライトは認証ヘッダーが付かず、401 になるため)。
- レート制限は Gateway では行わない。必要になるまで、orchestrator 側の対策で代替する。

**再開の条件 (どちらかが入ったら、もう一度試す)**
- RHCL の 1.4.x の更新、または 1.5 以降。リリースノートで、Wasm shim の CEL の評価 (`NoSuchOverload`) の修正を確認する。
- 試すときは、先に `has(auth.identity)` で守ったカウンターを、除外なしの AuthPolicy と組み合わせて検証する。

## 運用

```bash
./script/connectivitylink.sh status                       # 状態確認
COPY_DEFAULT_CERT=1 ./script/connectivitylink.sh agent    # 適用 (証明書が無いときだけコピー)
./script/connectivitylink.sh cleanup                      # 関連リソースの削除 (operator 本体は残る)
```
