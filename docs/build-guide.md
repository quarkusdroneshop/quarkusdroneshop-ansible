# 構築ガイド (プロビジョニングの方法と手順)

droneshop のデモ環境を、空の OpenShift クラスターから構築する手順です。2026-12-26 時点の `droneshop.sh` をもとにしています。

- ブラウザーから操作する場合は [Runner の使い方](runner.md)
- コマンドの詳細、トラブルシュート、制約は [運用手順書](runbook.md)
- アプリを直して反映する手順は、quarkusdroneshop-documentation の `docs/release.md`

## 1. プロビジョニングの方法

入口は `droneshop.sh` の1本です。`up` が、ステージを決まった順に、サイトごとに実行します。

| 層 | 使うもの | 内容 |
|---|---|---|
| 全体の進行 | `droneshop.sh` | ステージの順番、サイトの選択、サイト別の kubeconfig、ログ、記録 |
| Operator の導入 | Ansible (`playbooks/operators.yml`、一覧は `vars/operators.yml`) | 導入済みなら何もしない |
| A・B・C のミドルウェア | Ansible のロール (`tasks/`、`defaults/main.yml`)。podman のコンテナで実行 | AMQ Streams、Crunchy Postgres など |
| サイト間の接続 | シェル (`script/ocpdeploy.sh skupper`) | Skupper と KafkaMirrorMaker2 |
| アプリ | Tekton と Argo CD | Pipeline がビルドと検査をし、Argo CD が配備する |
| データプロダクト | シェル (`dataproducts`) と Argo CD | Flink、Iceberg、Trino |

ステージは何度実行しても、できているものは作り直さない作りです (例外は、運用手順書の表を参照)。

### サイト

| サイト | 役割 | アプリ |
|---|---|---|
| A | 受注 | web、counter |
| B | 生産管理、製造、在庫 | production-control、qdca10、qdca10pro、inventory、(F が無い間) factory |
| C | 本部 | homeoffice-backend、homeoffice-ui、homecustomer-ui |
| DH | Developer Hub、OpenMetadata、Console、AI Agent | |
| F (任意) | 工場 | factory |

- `clusters.env` の `SITE_F_API` を設定すると、F が対象に加わります。無い間は、模擬工場を B で動かします。
- production-control と factory は、`FACTORY_DEMO=1` (既定) のときに加わります。
- API URL が空のサイトは、対象から外れます。
- A・B・C は **OpenShift 4.21** で作ってください。4.22 では、Kafka が Ready になりません。

## 2. 事前準備

### 2.1 ツール

`oc`、`skupper`、`podman`、`ansible` (`ansible-playbook`)、`helm`、`kustomize`、`tkn`、`jq`、`python3`、`curl`。任意で `gh`、`aws`、`figlet`。

```bash
podman machine start
```

コンテナで Runner を使う場合、ホストに必要なのは `podman` と、ログインに使う `oc` です。

### 2.2 このリポジトリを clone する

構築は、`quarkusdroneshop-ansible` の clone から始めます。作業用のフォルダを作り、その中に clone してください。以降のコマンドは、`quarkusdroneshop-ansible` の中で実行します。

```bash
mkdir -p quarkusdroneshop && cd quarkusdroneshop
git clone https://github.com/quarkusdroneshop/quarkusdroneshop-ansible.git
cd quarkusdroneshop-ansible
```

ほかのリポジトリは、このリポジトリと同じ親フォルダに置きます。次の `init` の最後に、無いものを clone します。

```
quarkusdroneshop/
├── quarkusdroneshop-ansible/        ← いま clone したもの
├── tekton-pipelines/                ← 以下は init (または ./droneshop.sh repos) が clone
├── datamesh-dataproducts/
├── developerhub-skeleton/
├── datamesh-ai-agent-platform/
├── datamesh-console/
└── datamesh-gangiperformancesuite/
```

### 2.3 接続先と認証

```bash
./droneshop.sh init
```

`init` の最後に、デプロイで使う別リポジトリ (`tekton-pipelines`、`datamesh-dataproducts`、`developerhub-skeleton`、`datamesh-ai-agent-platform`、`datamesh-console`、`datamesh-gangiperformancesuite`、`datamesh-yatasecurityinsight`) のうち、隣に無いものを確認してから clone します。すでにあるフォルダは変えません。あとから実行するときは `./droneshop.sh repos`、確認を省くときは `./droneshop.sh repos --yes` です。

各サイトの API URL を入れて、ログインします。`clusters.env` に残るのは、API URL と kubeconfig のパスです。パスワードは保存しません。

手で作る場合は `clusters.env.example` をコピーします。トークンは、キーチェーンに入れられます。

```bash
./droneshop.sh keychain set <名前>
```

`clusters.env` には `SITE_A_TOKEN=keychain:<名前>` と書きます (コンテナの Runner では使えません)。

### 2.4 主な設定 (`clusters.env`)

| 変数 | 既定 | 内容 |
|---|---|---|
| `SITES` | `A B C DH` | 使うサイト |
| `DISK_SIZE_GB` | 未設定 | ノードのディスクをこのサイズまで広げる。`SITE_<X>_AWS_PROFILE` が必要 |
| `FACTORY_DEMO` | `1` | 工場デモを含める |
| `ENABLE_AIAGENT` | `1` | AI Agent を配備する |
| `ENABLE_MCP_GATEWAY` | `0` | `1` で MCP の Gateway を作る (**インターネットに公開されます**。デフォルトの証明書をコピーします) |
| `ENABLE_GPU` | `0` | `1` で GPU を確保する (**課金が始まります**) |
| `LLM_API_BASE_URL`、`LLM_MODEL`、`LLM_API_KEY` | 未設定 | 外部の LLM API |
| `GITHUB_TOKEN` | 未設定 | 未設定なら `gh auth token` を使う |

人が用意する秘密の値は `.droneshop/secrets.env` に置きます (雛形は `secrets.env.example`)。`clusters.env`、`.droneshop/` は Git に入れません。

## 3. 構築

### 3.1 確認

```bash
./droneshop.sh doctor
```

```bash
./droneshop.sh preflight
```

```bash
./droneshop.sh up --dry-run
```

### 3.2 実行

```bash
./droneshop.sh up
```

初めての環境では、区切って実行すると原因を追いやすくなります。

```bash
./droneshop.sh up --only login,disk,monitoring,operators
```

```bash
./droneshop.sh up --only rhdh-setup,keycloak,platform,factory-platform,registry-rules
```

```bash
./droneshop.sh up --only skupper-issue,skupper-link,skupper-dh
```

```bash
./droneshop.sh up --from config
```

Skupper のトークンは **1時間** で切れるので、`skupper-` の3ステージは続けて実行します。

失敗した場合は、表示されるステージから再開します。

```bash
./droneshop.sh up --from <ステージ>
```

### 3.3 ステージ一覧 (実行順)

| # | ステージ | サイト | 内容 |
|---|---|---|---|
| 1 | `login` | 全部 | ログインの確認 |
| 2 | `disk` | 全部 | ディスクの拡張 (`DISK_SIZE_GB` があるとき) |
| 3 | `monitoring` | 全部 | Prometheus の保持を3日・5GB にする |
| 4 | `operators` | 全部 | Operator の導入 (Ansible) |
| 5 | `rhdh-setup` | DH | Developer Hub の前提を作る |
| 6 | `keycloak` | `KEYCLOAK_SITES` | realm、クライアント、ユーザー |
| 7 | `platform` | A B C | Kafka、Postgres、Flink、MinIO、Trino |
| 8 | `factory-platform` | F | 工場の Kafka とスキーマレジストリ |
| 9 | `registry-rules` | A B C F | Apicurio の互換性ルール (BACKWARD) |
| 10 | `skupper-issue` | A B C | サイトとトークンの作成 |
| 11 | `skupper-link` | A B C | サイトの接続、MirrorMaker2 |
| 12 | `skupper-dh` | DH | DH から A B C への接続 |
| 13 | `config` | A B C | `droneshop-config` に他サイトの URL を設定 |
| 14 | `factory-link` | F B A | 工場デモのサイト間の接続 |
| 15 | `gitops-setup` | A B C F | GitOps の Operator、ラベル、権限 |
| 16 | `cicd` | A B C F | Argo CD の Application と Pipeline を作り、実行を始める (B は、先に生産管理の DB を用意) |
| 17 | `dataproducts` | A B C | データプロダクトの基盤とジョブ |
| 18 | `cicd-web` | A | `counter`、`qdca10`、`qdca10pro`、`inventory` が動くのを待ってから、`web` の Pipeline を作る (`web` のテストが注文を処理させるため) |
| 19 | `factory-prepare` | B A F C | 工場デモのトピック、スキーマ、Secret、DB (C はトピックだけ) |
| 20 | `rhdh-deploy` | DH | Developer Hub |
| 21 | `openmetadata` | DH | OpenMetadata |
| 22 | `console` | DH | Datamesh Console |
| 23 | `gpu` | DH | GPU の確保 (`ENABLE_GPU=1` のときだけ) |
| 24 | `aiagent` | DH | AI Agent |
| 25 | `secrets` | DH | 足りない Secret を作る |
| 26 | `automation` | A B C DH | テーブルの用意、リリース用の Pipeline と Application、検査 |
| 27 | `factory-enable` | B A | 工場連携を有効にする (有効化済みなら何もしない) |
| 28 | `gitops` | DH | DH の Application |

### 3.4 `up` のあとに手で行うこと

`up` だけでは終わりません。

1. **Pipeline の完了を待つ。** `cicd` は実行を始めるだけです。
2. **Argo CD で Sync する。** 品質ゲートを通らなかったアプリと、データプロダクト (`datamesh-*`) は、人が Sync します。
3. **工場連携** は、`factory-enable` ステージが B、A の順に有効にする。アプリが未配備でも先に設定するので、後からパイプラインや Sync で配備されても、有効な状態で起動する。失敗の警告が出たときは、このステージを実行し直す。

4. **生産管理の担当者ログイン** (B) は、`cicd` ステージが作る (担当者は `admin`)。失敗したときや、担当者を変えるときは、手で実行する。

```bash
KUBECONFIG=.droneshop/kubeconfig-B ./script/production-oidc.sh
```

### 3.5 確認

```bash
./droneshop.sh verify
```

Deployment が揃っているかと、Route が応答するかを確かめます (読み取りだけ)。注文などの画面の動きは、操作マニュアルに沿って確かめます。

## 4. 構築後の操作

| 目的 | コマンド |
|---|---|
| 状態を見る | `./droneshop.sh status`、`./droneshop.sh overview` |
| アプリを一時停止 / 再開 | `./droneshop.sh stop` / `start` |
| アプリを再ビルドして配備 (A B C) | `./droneshop.sh redeploy apps --site A --apps web` |
| Skupper をつなぎ直す | `./droneshop.sh redeploy skupper` |
| 実行の記録を比べる | `./droneshop.sh history compare` |
| 撤去 (**破壊的**) | 先に `./droneshop.sh down --dry-run` で内容を確認する |

クラスターを作り直すときは、先に `script/backup-for-rebuild.sh` でデータを保存し、構築後に `script/restore-from-backup.sh` で戻します (既定は試行。保存先は Secret を含むので、Git に入れません)。

## 5. 確認できていないこと

- `up` を、空のクラスターから最後まで一度で通した記録はありません。2026-12-24〜25 の実行で起きた問題は [作業記録](worklog-2026-12-24-25.md) にあります。
- F クラスターは未作成のため、F を使う手順は未実行です。
