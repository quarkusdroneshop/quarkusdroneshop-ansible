# quarkusdroneshop-ansible

quarkusdroneshop を使った **Data Mesh** デモアプリの OpenShift 自動構築リポジトリです。  
Ansible (Operator の導入とミドルウェア) と複数のシェルスクリプトによって、クラスターの準備からアプリデプロイまでを一括管理します。入口は `droneshop.sh` です (下の「クイックスタート」)。

- オリジナルサイト: [quarkusdroneshop.github.io](https://quarkusdroneshop.github.io)

> **4 クラスタの一括構築・停止・再デプロイは [`droneshop.sh`](docs/runbook.md) を使います。** 手順は [運用手順書](docs/runbook.md) を参照してください。
>
> **Operator の導入は、すべて Ansible です** (`droneshop.sh up` の `operators` ステージ。`vars/operators.yml` に一覧があり、`ansible-playbook playbooks/operators.yml -e site=<A|B|C|DH>` でも単独で動きます)。各シェルは、入っているかを確かめるだけです。

## 動作確認済み環境

> 前回の構築で確認した値です。クラスターの再作成後に、実際の値で更新してください。

| コンポーネント | バージョン |
|---|---|
| OpenShift | 4.21.41 |
| OpenShift Pipelines (Tekton) | 1.18.0 |
| AMQ Streams | 2.9.0-2 (Operator: v3.2.0-26) |
| AMQ Streams Console | v3.2.0-12 |
| Crunchy Postgres Operator | v5.8.7 |
| Apicurio Service Registry | v2.6.10 |
| PostgreSQL | 17 |

---

## クイックスタート (`droneshop.sh`)

- [構築ガイド](docs/build-guide.md) — プロビジョニングの方法と、構築の手順
- [Runner の使い方](docs/runner.md) — ブラウザーから構築する

4 クラスター (A / B / C / DH) の構築は、`droneshop.sh` で行います。詳しくは [運用手順書](docs/runbook.md) を参照してください。

はじめに、作業用のフォルダを作り、このリポジトリを clone します。ほかのリポジトリは、`init` がこの隣に clone します。

```bash
mkdir -p quarkusdroneshop && cd quarkusdroneshop
git clone https://github.com/quarkusdroneshop/quarkusdroneshop-ansible.git
cd quarkusdroneshop-ansible
```

続けて、登録と構築を行います。

```bash
./droneshop.sh init            # クラスターの API と認証を登録。ディスク拡張の AWS キー (~/.aws/credentials に保存)、GitHub 認証も確認 (どちらも任意)
./droneshop.sh doctor          # 前提ツール・設定・ログイン状態の点検
./droneshop.sh up --dry-run    # 何をどのクラスターで実行するかだけ表示
./droneshop.sh up              # 構築
```

`init` の最後に、デプロイで使う別リポジトリ (`tekton-pipelines`、`datamesh-dataproducts`、`developerhub-skeleton`、`datamesh-ai-agent-platform`、`datamesh-console`、`datamesh-gangiperformancesuite`、`datamesh-yatasecurityinsight`) のうち、隣に無いものを確認してから clone します。すでにあるフォルダは変えません。あとから実行するときは `./droneshop.sh repos`、確認を省くときは `./droneshop.sh repos --yes` です。

`up` のステージ順: `login` → `disk` → `monitoring` → `operators` → `rhdh-setup` → `keycloak` → `platform` → … (一覧は `./droneshop.sh stages`)。

| 知りたいこと | 見る場所 |
|---|---|
| Operator の導入 (どれを、どのサイトに、どの channel で) | `vars/operators.yml` と `openshift/*.yaml`。`operators` ステージが、Ansible (`playbooks/operators.yml`) で入れる。シェルは、入っているかを確かめるだけ |
| A・B・C の AMQ Streams / Crunchy / Apicurio の設定 | `defaults/main.yml` (`platform` ステージのロールが読む) |
| 接続先・ディスクの目標サイズ・AWS プロファイル | `clusters.env` (`init` が作る。Git には入れない) |
| ノードのディスク拡張 | `DISK_SIZE_GB` と `SITE_<X>_AWS_PROFILE` を指定すると、`disk` ステージが各ノードの EBS を広げる (`script/node-disk-expand.sh`) |
| LLM の接続先 (AI Agent) | `LLM_API_BASE_URL` と `LLM_API_KEY`。vLLM (Qwen3) は廃止。使うときだけ `ENABLE_VLLM=1`。Qwen4 の GPU は、`script/gpu-acquire.sh` で、米国のクラスター → APAC の EC2 の順に確保する。`up` に含めるなら `ENABLE_GPU=1` (`gpu` ステージ。`down` は、APAC の EC2 も終了する) ([運用手順書](docs/runbook.md)) |

> `source.env` は、`platform` ステージが、ロールを podman で動かすときに渡す、フラグと接続情報です。Operator の設定ではありません。`droneshop.sh` が自動で作ります。

---

## 全体アーキテクチャ（3サイト Data Mesh）

```
[Aサイト]                    [Bサイト]                [Cサイト]
quarkusdroneshop-web         production-control      homeoffice-backend
quarkusdroneshop-counter     qdca10 / qdca10pro      homeoffice-ui
                             inventory               homecustomer-ui
                             factory (模擬工場)

         ↕ Skupper (VAN)  ↕ KafkaMirrorMaker2 ↕

[RHDHサイト (オプション)]
  Red Hat Developer Hub (Backstage)
  OpenMetadata
  AI Agent Platform
```

---

## Keycloak のユーザー

Console のログインに使う標準のユーザーと、追加の方法は [docs/keycloak-users.md](docs/keycloak-users.md) にまとめています。

## 事前条件

Mac で実行することを前提にしています。以下のツールが必要です。

```
oc          # OpenShift CLI
podman      # コンテナランタイム (platform ステージがロールを動かす)
ansible     # Operator の導入 (ansible-playbook)
figlet      # バナー表示
kustomize   # Pipeline デプロイ用
tkn         # Tekton CLI
skupper     # Skupper (Interconnect 2.0)
helm        # Helm (OpenMetadata / AI Agent 用)
jq          # JSON 処理
gh          # 任意: GitHub のトークンを自動で取得
aws         # 任意: ディスク拡張 (disk ステージ) の AWS 接続確認
```

---

## デプロイ手順

> 以下は、ステージを 1 つずつ手で実行する場合の手順です。通常は、上の `droneshop.sh up` を使います。

### 1. 環境設定ファイルの作成

`source.env` をディレクトリ直下に作成します（`droneshop.sh` が無ければ作り、`script/ocpdeploy.sh setup` が接続情報を自動更新します）。

```bash
AMQ_STREAMS=y
CONFIGURE_POSTGRES=y
DELETE_DEPLOYMENT=false
DEBUG=-v
```

### 2. OCP 環境セットアップ（Aサイト / Bサイト / Cサイト 共通）

AMQ Streams・Crunchy PostgreSQL Operator をインストールし (A・B・C は、このロールが入れます)、`quarkusdroneshop-demo` プロジェクトを作成します。  
内部で Podman イメージをビルドして Ansible Playbook を実行します。

```bash
./script/ocpdeploy.sh setup
```

最初に、Prometheus の保持を 3 日・5GB に絞ります (`script/monitoring-retention.sh`。既定の 15 日・上限なしだと、単一ノードで DiskPressure になるため)。`droneshop.sh up` では `monitoring` ステージが同じことを先に行います。値は `RETENTION` / `RETENTION_SIZE` で変えられます。

### 3. Data Mesh ネットワーク構築

各サイトで実行してください。サイト種別 (`A` / `B` / `C` / `DH`) を選択するメニューが表示されます。  
Skupper VAN の構築と KafkaMirrorMaker2 の設定を自動的に行います。

```bash
./script/ocpdeploy.sh skupper deploy
```

### 4. Pipeline セットアップとアプリデプロイ

`quarkusdroneshop-cicd` プロジェクトに Tekton Pipeline をデプロイします。

```bash
# Tekton の準備 (Operator は `droneshop.sh up` の operators ステージで導入済みであること)
./script/ocpdeploy.sh pipeline setup

# Pipeline (kustomize) デプロイ ← デプロイするアプリをメニューで選択
./script/ocpdeploy.sh pipeline deploy

# Demo 用 ConfigMap 適用
./script/ocpdeploy.sh pipeline config
```

**推奨デプロイ構成**

| サイト | デプロイアプリ |
|---|---|
| **Aサイト** | web, counter |
| **Bサイト** | production-control, qdca10, qdca10pro, inventory, factory (工場クラスタ F が無い間) |
| **Cサイト** | homeoffice-backend, homeoffice-ui, homecustomer-ui |

Pipeline 実行後は OpenShift コンソールの `quarkusdroneshop-cicd` プロジェクトから各 Pipeline を手動実行します。

---

## シェルスクリプト一覧

> すべてのシェルスクリプトは `script/` ディレクトリ配下にあります（例: `./script/ocpdeploy.sh setup`）。

### `script/ocpdeploy.sh` — メイン統合管理スクリプト

| コマンド | 内容 |
|---|---|
| `setup` | OCP 環境セットアップ（Podman + Ansible でミドルウェアをインストール） |
| `cleanup` | `quarkusdroneshop-demo` プロジェクトの全リソース削除 |
| `pipeline setup` | Tekton Operator の確認・coschedule 無効化 (Operator の導入は Ansible: `droneshop.sh up` の `operators` ステージ) |
| `pipeline deploy` | Pipeline kustomize デプロイ（メニュー形式でアプリ選択） |
| `pipeline config` | Demo 用 ConfigMap 適用 |
| `pipeline cleanup` | `quarkusdroneshop-cicd` プロジェクト削除 |
| `skupper deploy` | Skupper サイト作成・トークン発行・Kafka リスナー/コネクター設定・MirrorMaker2 適用 |
| `skupper retoken` | Skupper アクセストークン再発行・再接続 |
| `skupper status` | Skupper サイト / リンク / リスナー / コネクター状態確認 |
| `skupper console` | Skupper Network Observer デプロイ |
| `skupper cleanup` | Skupper 全リソース削除・MirrorMaker2 削除 |
| `dataproducts setup` | Flink Kubernetes Operator の確認 + Trino (Helm chart) デプロイ |
| `dataproducts deploy [--site asite\|bsite\|csite] [product...]` | Flink Session Cluster 起動 + `datamesh-dataproducts/dataproduct/*/flink/*.sql` を依存順(OrderEvents → 後続)で投入 |
| `dataproducts schemas` | `datamesh-dataproducts/dataproduct/*/schema/*.avsc` を Apicurio Service Registry へ登録(Keycloak OIDC 認証) |
| `dataproducts lakekeeper` | Lakekeeper OSS (Iceberg REST Catalog) をこのサイトに構築 |
| `dataproducts debezium` | inventory Outbox 用 Kafka Connect (Debezium) のビルド + コネクタ登録 |
| `dataproducts cleanup` | Flink Session Cluster・投入ジョブ・Trino (Helm) の削除 |

`dataproducts` サブコマンドは、隣のリポジトリ [`datamesh-dataproducts`](../datamesh-dataproducts/README.md) に定義された 10 のデータプロダクト (OrderEvents / Real-time Sales Trends / Inventory Event / Inventory Analytics / Assembly Order Work / Assembly Line QDCA10・QDCA10pro / Assembly Lead Time QDCA10・QDCA10pro / Customer 360) の基盤を、Apache Flink・Apache Iceberg・Trino 上に構築するためのもの。設計方針(ドメイン越境はデータプロダクト経由に限定、Kafka を中心に据える、Apicurio Service Registry でスキーマ管理、認証は Keycloak に一元化・認可は Trino のアクセス制御)は [`datamesh-dataproducts/README.md`](../datamesh-dataproducts/README.md) を参照。プロダクト自体のリリースは、サイトごとの ArgoCD (`datamesh-<name>`、手動 Sync) が正規の経路 ([`docs/argocd-release.md`](../datamesh-dataproducts/docs/argocd-release.md))。

### `script/developer-hub.sh` — Red Hat Developer Hub (RHDH) 管理

| コマンド | 内容 |
|---|---|
| `setup` | RHDH 名前空間・前提リソース作成 (Operator は Ansible が導入。入っていなければ、案内して失敗) |
| `deploy` | RHDH アプリデプロイ (ConfigMap / Secret / BackstageInstance 適用) |
| `keycloak` | Keycloak の realm / client / ユーザー設定 |
| `regithubtoken` | GitHub トークン再発行・Secret 更新 |
| `target-token <domain>` | 対象クラスタの SA 永続トークン作成 |
| `system-token` | A/B/C 全クラスタの SA トークン取得・Secret 更新 |
| `customimage` | カスタム RHDH イメージのビルド (1.10 用。新規構築では使わない) |
| `customimage-21` | RHDH 2.1 のカスタムイメージのビルド (新規構築の `rhdh-deploy` が使う。成果物が無ければ Node 24 でローカルビルド) |
| `resetcustombuild` | カスタムイメージのリセット＆再ビルド |
| `update-plugin` | test-report / data-catalog / kafka-topic-request / skupper-console プラグイン再ビルド・integrity ハッシュ更新・RHDH 再起動 |
| `cleanup` | RHDH 全リソース削除 |

### `script/openmetadata.sh` — OpenMetadata 管理

| コマンド | 内容 |
|---|---|
| `deploy` | `openmetadata` プロジェクト作成・Secrets・SCC 付与・Helm で依存サービス + 本体をインストール |
| `cleanup` | Helm アンインストール・プロジェクト削除 |

### `script/aiagent.sh` — Datamesh AI Agent Platform 管理

| コマンド | 内容 |
|---|---|
| `setup` | 前提ミドルウェアのインストール (Operator は Ansible が導入。Kafka クラスター `aiagent-cluster` と DataScienceCluster は、ここで作る) |
| `deploy` | AI Agent Platform を dev overlay でデプロイ |
| `deploy-prod` | AI Agent Platform を prod overlay でデプロイ |
| `vllm` | GPU ノード上の素の vLLM (Qwen3-32B-FP8) をデプロイ。Qwen3 は廃止のため、`droneshop.sh up` では、既定で動かない (`ENABLE_VLLM=1` のときだけ) |
| `status` | 全コンポーネントの状態確認 |
| `logs` | AI Agent の最新ログ表示 |
| `cleanup` | AI Agent Platform 全削除 |

### メンテナンス用シェル

| シェル | 内容 |
|---|---|
| `script/postgres.sh` | PostgreSQL Pod へのポートフォワード (5432) を開き、接続パスワードを表示 |
| `script/podman.sh` | ローカルで Kafka + PostgreSQL + Kafdrop を Podman コンテナとして起動 |
| `script/kafka-delete-topic.sh` | `shop-asite.*` / `shop-bsite.*` / `shop-csite.*` の全 Kafka トピックを削除 |
| `script/delete-project.sh <namespace>` | Terminating のまま残るプロジェクトの finalizer を除去して強制削除 |
| `script/sqldump.sh` | OpenMetadata の MySQL をポートフォワード経由でダンプ (`openmetadata_backup.sql`) |
| `script/sqlimport.sh` | ダンプファイルを OpenMetadata MySQL へインポート |
| `script/get-rhtoken.sh <refresh_token>` | Red Hat SSO のリフレッシュトークンからアクセストークンを取得 |
| `ansible-playbook playbooks/publish-apps.yml` | Console、Gangi、Yata のイメージをビルドして `quay.io` に公開する (クラスタは使わない。手元の Mac で実行)。タグは `-e console_tag=` `-e gangi_tag=` `-e yata_tag=`、ビルドだけなら `-e push=false` |
| `droneshop.sh publish-apps` | Console、Gangi、Yata のイメージをビルドして `quay.io` にアップロードする。`Runner` では、コマンドの「イメージの公開 (Quay)」(`./runner.sh start` が起動する Mac 側の受け付け役が実行する) |
| `droneshop.sh update-apps` | Console、Gangi、Yata をクラスタに配備し直す |
| `ansible-playbook playbooks/update-apps.yml` | Console、Gangi、Yata をまとめて更新する (`quay.io` のイメージ)。タグは `-e console_tag=` `-e gangi_tag=` `-e yata_tag=`、一部だけなら `-e apps=console,yata`、計画の確認は `--check` |
| `script/datamesh-console.sh deploy` | Datamesh Console を DH クラスターにデプロイ (イメージは `quay.io/nmushino/datamesh-console` から取得。クラスタではビルドしない。画面を直したら、先に `datamesh-console` の `deploy/push-images.sh latest` などで公開する)。環境変数は、デプロイ前後で保たれているか確かめる |
| `script/backup-for-rebuild.sh` | クラスター再構築の前に、OpenMetadata (MySQL)・Developer Hub (Postgres)・Console の `/data`・Keycloak と、A/B/C の Postgres・MinIO・YAML をローカルへ保存する (読み取りのみ。既定の出力先は `../../backup-dh-export`。**Secret を含むので Git に入れない**) |
| `script/restore-from-backup.sh` | 再構築後に、上のバックアップを戻す。既定はドライラン。`--apply` で実行、`--only` で段階を、`--sites` でサイトを絞る |
| `script/delete-reward.sh` | reward アプリと、関連するトピックの削除 (MirrorMaker2 を止めてから消す) |
| `script/node-disk-expand.sh` | ノードの EBS を拡張する (`droneshop.sh` の `disk` ステージが呼ぶ) |
| `script/gpu-acquire.sh` | Qwen4 (Qwen4-35B-A3B-FP8) の GPU を確保する。米国のクラスター (`gpu-setup.sh node`) を試し、だめなら APAC の EC2 (`gpu-ec2-vllm.sh up`) を順に試す。`APPLY=1` のときだけ実行 (GPU の課金が始まる) |
| `script/gpu-ec2-vllm.sh` | APAC のリージョンの単体 EC2 で、Qwen4 (vLLM + TLS) を動かす。`scan` / `up` / `status` / `down`。`ENSURE_HOURS` (既定 4) で自動終了 |
| `script/gpu-iam.sh` | AI Agent が APAC の EC2 を確保するための、専用の IAM ユーザーを作り、キーを DH の Secret `aws-gpu-agent` に入れる (`plan` / `apply` / `delete`。キーは出力しない) |

---

## Ansible Playbook

### `playbooks/operators.yml` — Operator の導入

`vars/operators.yml` の一覧から、サイトごとの Operator を入れます (`droneshop.sh up` の `operators` ステージ)。導入済み (CRD がある) ものは、何もしません。

```bash
ansible-playbook playbooks/operators.yml -e site=DH     # A / B / C / DH
```

| サイト | 入る Operator |
|---|---|
| A・B・C | GitOps・Pipelines・Skupper・Flink・Serverless (Knative) |
| DH | GitOps・Skupper・Pipelines (Subscription のみ)・AMQ Streams・同 Console・Crunchy・Keycloak (RHBK)・Developer Hub (RHDH)・Connectivity Link・ACM・NFD・NVIDIA GPU・RHOAI |

次の Operator は、環境変数 (`clusters.env` か Runner の設定) で切り替えます。`0` は入れないだけで、入っているものは消しません。

| 設定 | Operator | 既定 |
|---|---|---|
| `ENABLE_SERVERLESS` | Serverless (Knative) | 入れない |
| `ENABLE_ACM` | ACM | 入れない |
| `ENABLE_GPU_OPERATORS` | NFD・NVIDIA GPU | `ENABLE_GPU` か `ENABLE_VLLM` が 1 なら入れる |
| `ENABLE_RHOAI` | RHOAI・cert-manager・Service Mesh 3 | `ENABLE_AIAGENT` と同じ |
| `ENABLE_CONNECTIVITY_LINK` | Connectivity Link | `ENABLE_MCP_GATEWAY` と同じ |

channel は、マニフェストの値のほか、`channel_from_catalog` を書くと、PackageManifest の既定を使います (ACM・NFD・GPU)。Kafka や DataScienceCluster などの CR は、各シェルが作ります。

### `tasks/main.yml` — ロールのタスクフロー (`platform` ステージ)

```
1. クラスタログイン
2. プロジェクト作成 (quarkusdroneshop-demo)
3. AMQ Streams インストール (Kafka・Topic・Console・Apicurio Registry)
4. Crunchy Postgres Operator インストール
5. PostgreSQL データベース設定
6. DB ウォッチドッグ CronJob デプロイ
```

---

## 主要な変数 (`defaults/main.yml`)

| 変数 | デフォルト値 | 説明 |
|---|---|---|
| `project_namespace` | `quarkusdroneshop-demo` | デプロイ先プロジェクト |
| `kafka_cluster_name` | `shop-cluster` | Kafka クラスター名 |
| `pgsql_username` | `droneshopadmin` | PostgreSQL ユーザー名 |
| `postgres_password` | `postgres` | PostgreSQL パスワード（**変更必須**） |

---

## openshift/ ディレクトリの YAML

| カテゴリ | ファイル | 内容 |
|---|---|---|
| **アプリ設定** | `droneshop-configmap.yaml` | 全アプリ共通の環境変数 ConfigMap |
| **アプリ設定** | `*-development.yaml` | 各マイクロサービスの Deployment/Service/Route |
| **Operator** | `openshift-gitops.yaml` `openshift-pipline.yaml` `skupper-operator.yaml` `flink-operator.yaml` `openshift-serverless.yaml` `amq-streams-*.yaml` `crunchy-postgres-operator.yaml` `keycloak-operator.yaml` `developer-hub-operator.yaml` `connectivitylink-operator.yaml` `acm-operator.yaml` `nfd-operator.yaml` `nvidia-gpu-operator.yaml` `cert-manager-operator.yaml` `servicemesh3-operator.yaml` `rhoai-operator.yaml` | `vars/operators.yml` が参照する Subscription (Operator の導入) |
| **Tekton** | `tektonconfig.yaml` | TektonConfig (coschedule 無効化) |
| **Tekton** | `tekton-configmap.yaml` | Pipeline 実行用 ConfigMap |
| **Skupper** | `skupper-network-observer.yaml` | Skupper コンソール (Network Observer) |
| **Kafka** | `droneshop-cluster-kafka-bootstrap-listeners-*.yaml` | A/B/C サイトの Kafka ブートストラップリスナー |
| **Kafka** | `kafka-mm2-*.yaml` | A/B/C サイトの KafkaMirrorMaker2 設定 |
| **RHDH** | `developer-hub.yaml` | Backstage インスタンス定義 |
| **RHDH** | `app-config-rhdh.yaml` | RHDH アプリ設定 ConfigMap |
| **RHDH** | `dynamic-plugins-rhdh.yaml` | 動的プラグイン設定 |
| **RHDH** | `secrets-rhdh.yaml` | RHDH 用 Secret テンプレート |
| **OpenMetadata** | `values-openmetadata.yaml` | OpenMetadata Helm values |
| **OpenMetadata** | `values-openmetadata-dependencies.yaml` | 依存サービス (MySQL/Airflow 等) Helm values |
| **AI Agent** | `values-ai-agent.yaml` | AI Agent Platform Helm values |
| **AI Agent** | `ai-agent-scc.yaml` | AI Agent 用 SCC 設定 |
| **その他** | `catalog-info.yaml` | Backstage カタログ定義 |
| **その他** | `postgres-ingress.yaml` | PostgreSQL 外部アクセス用 Ingress |

---

## アプリへのアクセス

デプロイ後、以下の URL でアクセスします（`<DOMAIN>` は実際のクラスタドメインに置き換え）。

```
Web フロント:   http://quarkusdroneshop-web-quarkusdroneshop-demo.apps.<DOMAIN>/
Dashboard:      http://homeoffice-ui-quarkusdroneshop-demo.apps.<DOMAIN>/
GraphQL UI:     https://homeoffice-backend-quarkusdroneshop-demo.apps.<DOMAIN>/q/graphql-ui
OpenMetadata:   http://openmetadata-openmetadata.apps.<DOMAIN>/
```

### 手動で注文を投入する

```bash
export ENDPOINT="quarkusdroneshop-web-quarkusdroneshop-demo.apps.<DOMAIN>"
curl --request POST http://${ENDPOINT}/order \
  --header 'Content-Type: application/json' \
  -d '{
    "beverages": [
      {"item": "DRONE_WITH_ROOM", "name": "Mickey"},
      {"item": "CAPPUCCINO", "name": "Minnie"}
    ],
    "QDCA10ProOrders": [
      {"item": "CAKEPOP", "name": "Mickey"},
      {"item": "CROISSANT", "name": "Minnie"}
    ]
  }'
```

---

## バックアップと復元

```bash
./script/backup-for-rebuild.sh
```

- DH の OpenMetadata・Developer Hub・Console と、A・B・C の DB・MinIO・YAML を保存します。クラスタは読み取るだけです。
- 保存先は `../backup-dh-export/<日時>/` です。前の分は消しません (1 回で約 1GB)。**Secret を含むので、Git に入れたり外へ出したりしないでください。**
- 全部の段階と A・B・C のすべてを取れた回だけ、`.complete` を置きます。
- 構築と復元は、`.complete` のある最新のフォルダを使います。`BACKUP_DIR` や `--backup` を指定すると、そちらが優先です。

## デモのデータの初期化と、システム画面の権限

| スクリプト | 内容 |
|---|---|
| `script/pod-monitor-setup.sh --apply` | 本社のシステム画面が A・B・C の Pod の状態を読む権限と Secret を作る (`up` の `config` 段階で実行) |
| `script/data-reset-setup.sh --apply` | 画面からの初期化に使う権限、CronJob、合言葉の Secret を作る。合言葉 (12 文字以上) を入力するので、**構築のあとに手動で 1 回**実行する |

- 初期化の本体は `openshift/data-reset/data-reset.sh` です。Kafka のレコード、DB のデータ、Iceberg の内容を消し、表は残します。**元に戻せません。**
- 直接実行するときは、既定が試行 (`DRY_RUN=true`) です。画面のボタンは実際に消します。
- `data-reset.sh` を変えたら、`data-reset-setup.sh --apply` をもう一度実行してください。
- 2026-12-28 の時点で、実環境では試していません。

## OpenMetadata の登録

`up` の `openmetadata` の段階 (DB の復元を含む) の後の `openmetadata-register` で、git にあるデータプロダクト、用語、契約の説明を登録します。すでにあるものは上書きしません。失敗しても構築は続きます。

```bash
KUBECONFIG=.droneshop/kubeconfig-DH ./script/openmetadata-register-all.sh
```

引数なしは計画の表示だけで、`--apply` で登録します。

## GitHub トークンの設定 (`regithubtoken`)

RHDH の GitHub Integration (カタログの GitHub Org Provider / Scaffolder の GitHub Publish) が使う `GITHUB_TOKEN` は、
`secrets-rhdh.yaml` には**意図的に定義されていません**(このファイルを `oc apply` するたびに固定値へ巻き戻り、
GitHub API が 401 Unauthorized になる事故が過去にあったため)。

新規クラスタへのデプロイ後、および `secrets-rhdh` Secret を作り直した後は、必ず以下を実行してトークンを設定してください。

```bash
# 1. 手元の gh CLI トークンを使う場合
export GITHUB_TOKEN=$(gh auth token)
./script/developer-hub.sh regithubtoken

# 2. 対話的に入力する場合 (環境変数を設定しなければ入力プロンプトが出ます)
./script/developer-hub.sh regithubtoken
```

`regithubtoken` は `secrets-rhdh` Secret への直接 `oc patch`(YAMLファイルの apply ではない)でトークンを設定し、
`backstage-developer-hub` Deployment を自動的にロールアウト再起動します。

**未設定のまま放置すると起きること:**
- GitHub API が未認証扱いになり、レート制限が 5000 回/時間 → 60 回/時間に低下する
- カタログの GitHub Org Provider (`quarkusdroneshop` org の定期クロール、既定 30 分間隔) がレート制限で失敗し続け、
  カタログエンティティの `catalog-info.yaml` の場所などが**古いまま更新されなくなる**
  (例: 「Unable to read url, no matching files found for .../src/main/resources/catalog-info.yaml」のような、
  実際には存在しないパスを指すエラーがカタログ画面に表示され続ける)
- Scaffolder の `publish:github` アクション (GitHubへのPush) が
  `No token available for host: github.com` で失敗する

設定後、`oc exec` でPod内から `curl -H "Authorization: token $GITHUB_TOKEN" https://api.github.com/rate_limit` を
叩けば、認証済みレート制限 (`"limit": 5000`) になっているか確認できます。

---

## RHDH データベースの復元

> クラスター再構築の通常の経路は、`script/backup-for-rebuild.sh` で取ったバックアップ (`backup-dh-export/rhdh/postgres-all.sql.gz`) を、`script/restore-from-backup.sh --only rhdh` で戻す方法です。以下は、`pg_dumpall` のダンプを手で戻すときのチェックと手順です。
> `developer-hub.sh deploy` も、同じ `backup-dh-export/rhdh/` のダンプを自動で復元します (DB の PVC ごとに 1 回。`RESTORE_DATA=n` で省略)。やり直すときは `./script/developer-hub.sh restore` (場所は `DEVELOPERHUB_EXPORT_DIR`、ファイルは `DEVELOPERHUB_DUMP` で変更できます)。

`pg_dumpall` によるフルバックアップを、新規クラスタや再デプロイ後にインポートする際は、以下のチェック・手順を必ず踏んでください。

### 1. インポート前のダンプファイルチェック

複数のダンプファイルがある場合、`.tmp` サフィックスのファイルや、取得中に中断されたものが混在していることが
あります。**必ず末尾が正常に終端しているか確認してから使うファイルを選ぶこと。**

```bash
tail -c 500 backstage_psql_dump_<timestamp>.sql
# 正常なファイルは以下で終わっている:
#   -- PostgreSQL database dump complete
#   -- PostgreSQL database cluster dump complete
```

途中で切れている(バイナリデータの途中で終わっている等)ファイルは不完全なダンプなので使用しないこと。

### 2. 復元先が「空」であることを確認する

`deploy` 実行直後の新規クラスタでは、Backstage 自身が起動時に空のスキーマ/テーブルを既に作成済みです。
この状態にそのまま `pg_dumpall` の出力を流し込むと、`CREATE TABLE` が "already exists" で全て失敗し、
さらに外部キー制約違反で実データ (`final_entities` 等) が 0 件のまま復元が"見かけ上成功"してしまいます
(`psql` はデフォルトでエラーを無視して次の文へ進み続けるため、終了コードは 0 になり気づきにくい)。

**復元前に必ず対象データベース群を削除して空にすること:**

```bash
# 1. Backstage を停止 (DBへの接続・マイグレーションを止める)
oc scale deployment/backstage-developer-hub -n quarkusdroneshop-rhdh --replicas=0

# 2. 既存の backstage_plugin_* データベースを列挙して削除
oc exec -i backstage-psql-developer-hub-0 -n quarkusdroneshop-rhdh -- \
  bash -c 'PGPASSWORD="$POSTGRES_PASSWORD" psql -U "$PGUSER" -h 127.0.0.1 -tAc \
    "SELECT datname FROM pg_database WHERE datname LIKE '"'"'backstage_plugin_%'"'"';"'

for db in <上記で列挙されたDB名から backstage_plugin_ を除いた部分を並べる>; do
  oc exec -i backstage-psql-developer-hub-0 -n quarkusdroneshop-rhdh -- \
    bash -c "PGPASSWORD=\"\$POSTGRES_PASSWORD\" psql -U \"\$PGUSER\" -h 127.0.0.1 -c \"DROP DATABASE IF EXISTS \\\"backstage_plugin_${db}\\\" WITH (FORCE);\""
done

# 3. developerhub-export/README.md の手順でダンプを流し込む
```

### 3. 復元後は必ずデータ件数を検証する

エラーが出ていなくても実データが入っていないことがあるため、必ず件数を確認する。

```bash
oc exec -i backstage-psql-developer-hub-0 -n quarkusdroneshop-rhdh -- \
  bash -c 'PGPASSWORD="$POSTGRES_PASSWORD" psql -U "$PGUSER" -h 127.0.0.1 -d backstage_plugin_catalog -tAc "SELECT count(*) FROM final_entities;"'
# 0 件なら復元失敗 (手順2をやり直す)
```

### 4. `postgres` ロールのパスワードを復元する

`pg_dumpall` の出力には `ALTER ROLE postgres ... PASSWORD ...` が含まれており、**復元すると `postgres` ロールの
実パスワードがダンプ取得元(古いクラスタ)の値に上書きされる。** そのままだと `backstage-backend` が
`password authentication failed for user "postgres"` でクラッシュループする。

復元直後に、今のクラスタの Pod が実際に持っている `POSTGRES_PASSWORD` へ必ず戻すこと:

```bash
oc exec -i backstage-psql-developer-hub-0 -n quarkusdroneshop-rhdh -- \
  bash -c 'psql -U "$PGUSER" -h 127.0.0.1 -c "ALTER ROLE postgres WITH PASSWORD '"'"'${POSTGRES_PASSWORD}'"'"';"'
```

### 5. Backstage を再起動して確認

```bash
oc scale deployment/backstage-developer-hub -n quarkusdroneshop-rhdh --replicas=1
oc rollout status deployment/backstage-developer-hub -n quarkusdroneshop-rhdh --timeout=300s
```

再起動後、上記「GitHub トークンの設定」も必ず確認すること。カタログの GitHub Org Provider が
GITHUB_TOKEN 未設定/レート制限で再クロールできないと、復元した古いダンプに含まれる**古いカタログ情報
(存在しないファイルパス等)がいつまでも更新されない**ため、復元後の初回確認では特にセットで確認する。

---

## トラブルシューティング

### Operator バージョン不一致でインストールが失敗する

AMQ Streams・Crunchy・ACM の CSV は、実行時に PackageManifest から解決します (固定の値は、ありません)。Apicurio Registry は `defaults/main.yml` の `registry_channel` (3.3.x) で指定します。CSV は固定していません。

2.x が入っているクラスタでは、playbook が止まります。先にスキーマを移してください (`--apply` を付けるまで何も変えません)。

```bash
KUBECONFIG=<対象クラスタ> ./script/registry-migrate.sh --apply
```

### Kafka CRD が残留して削除できない

```bash
oc get crds -o name | grep '.*\.strimzi\.io' | xargs -r -n 1 oc delete
```

### Kafka トピックをすべて削除したい

```bash
./script/kafka-delete-topic.sh
```

shop-asite.* / shop-bsite.* / shop-csite.* の全トピックを Kafka Pod 内から直接削除します。

### プロジェクトが Terminating のまま消えない

```bash
./script/delete-project.sh quarkusdroneshop-demo
```

finalizer を除去して強制削除します。`jq` が必要です。

### Skupper の接続がうまくいかない

```bash
./script/ocpdeploy.sh skupper status     # 状態確認
./script/ocpdeploy.sh skupper retoken    # トークン再発行・再接続
```

### Pipeline 実行後に Demo ConfigMap が見つからない

```bash
./script/ocpdeploy.sh pipeline config
```

### PostgreSQL にローカルから接続したい

```bash
./script/postgres.sh   # パスワード表示 + ポートフォワード (5432)
```

### ローカルで Kafka + PostgreSQL + Kafdrop を動かしたい

```bash
./script/podman.sh
# Kafka:   localhost:9092
# Postgres: localhost:5432
# Kafdrop:  http://localhost:9000
```

---

## テスト

シェルのテストは、`tests/` にあります。偽の `aws` / `oc` で動くため、AWS にもクラスターにも接続しません。

```bash
for t in tests/test_*.sh; do echo "$t: $("$t" 2>&1 | tail -1)"; done
```

| テスト | 内容 |
|---|---|
| `test_operators_provision.sh` | Operator の導入 (`operators` ステージ) |
| `test_disk_stage.sh` | ディスク拡張 (`disk` ステージ) |
| `test_single_parallel.sh` | 1 クラスタ構成で並行するステージと、DH の Operator をまとめて入れること |
| `test_web_after_deps.sh` | `web` の Pipeline を、依存するアプリの配備後に作ること |
| `test_gitops_console_rbac.sh` | `datamesh-console` の権限を用意してから、Argo CD の Application を登録すること |
| `test_colocate_pipeline.sh` | 1 クラスタ構成で、同じ PipelineRun の Pod を同じノードに置くこと (別のノードだと、ディスクを持ち合って止まる) |
| `test_clock_check.sh` | 時計がずれていたら、AWS を使う前に止めて、直し方を出すこと |
| `test_rhdh_single_boot.sh` | 作りたての Developer Hub を、復元とトークンの設定の後に 1 回だけ起動すること |
| `test_publish_agent.sh` | `Runner` からのアップロードの依頼を Mac 側が検査して実行し、ログと結果を返すこと |
| `test_publish_apps.sh` | `publish-apps.yml` が、各リポジトリの公開スクリプトを、指定のタグで呼ぶこと |
| `test_update_apps.sh` | `update-apps.yml` で、対象とタグが `droneshop.sh` に渡り、`clusters.env` より優先されること |
| `test_yata.sh` | Yata の配備で、公開済みのイメージのタグを選び、データベースのパスワードを保ち、チャートが展開できること |
| `test_console_image.sh` | Console をクラスタでビルドせず、`quay.io` のイメージを digest 指定で配備すること |
| `test_split_maven_cache.sh` | 1 クラスタ構成で、Maven のキャッシュ PVC をアプリごとに分けること (共有すると、同時に動く Pipeline が待ち合って時間切れになる) |
| `test_skip_redundant.sh` | 不要な Pod 上限の引き上げと、single の重複するディスク確認を飛ばすこと |
| `test_volume_slots.sh` | 1 クラスタ構成の、ボリュームの接続枠の確認 |
| `test_single_kubeconfig_share.sh` | 1 クラスタ構成の kubeconfig の写し (現在の Namespace を変えない) |
| `test_platform_role_source.sh` | `platform` ステージが手元のロールを使うこと |
| `test_init_aws.sh` | `init` の AWS キーと GitHub 認証の確認 |
| `test_site_detect.sh` | サイトの自動判定 |
| `test_gpu_ec2_vllm.sh` / `test_gpu_acquire.sh` / `test_gpu_stage.sh` / `test_init_llm.sh` / `test_cluster_guard.sh` / `test_node_disk_expand.sh` | APAC の EC2 の確保・終了、米国 → APAC の順の確保、IAM ユーザーの作成、`up` の `gpu` ステージと `down` の `gpu-down` |

`test_gitops_provision.sh` には、既知の失敗が 1 件あります (「品質ゲートの RBAC は、8 つのリポジトリで同一」)。

---

## ライセンス

GPLv3

## 作成者

- 2020: [Tosin Akinosho](https://github.com/tosin2013)
- 2025–2026: [Noriaki Mushino](https://github.com/nmushino)
