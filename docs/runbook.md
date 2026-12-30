# 運用手順書 — 4 クラスタ一括構築 (`droneshop.sh`)

A / B / C / DH の 4 つの OpenShift クラスタに対する構築・停止・再デプロイを、
ラッパー `droneshop.sh` 1 本で行うための手順書です。

> **ステータス**: 構文チェックと `--dry-run`、コードの机上レビューまで実施済み。
> 実クラスタでの通し実行は未実施です。初回は「[4. 初回構築](#4-初回構築)」の段階実行で進めてください。

## 1. 構成

| サイト | 役割 | 既定のアプリ |
|---|---|---|
| **A** | 注文受付 | web, counter |
| **B** | 生産管理・製造・在庫 | production-control, qdca10, qdca10pro, inventory, factory (F が無い間) |
| **C** | ホームオフィス | homeoffice-backend, homeoffice-ui, homecustomer-ui |
| **DH** | Developer Hub / OpenMetadata / AI Agent | (RHDH, OpenMetadata, 任意で AI Agent) |
| **F** (任意) | 工場 | factory |

production-control と factory は `FACTORY_DEMO=1` (既定) のときに加わります。

A/B/C は Skupper (VAN) と KafkaMirrorMaker2 で接続し、DH は A/B/C へ Skupper リンクを張ります。

### 仕組み

- `droneshop.sh` が **クラスタごとに別の kubeconfig** (`.droneshop/kubeconfig-<SITE>`) を使うため、
  `oc login` で他クラスタのログインを上書きしません。
- 実処理は従来どおり `script/*.sh` です。`droneshop.sh` が環境変数で確認プロンプトを自動応答します
  (`script/lib/noninteractive.sh`)。**スクリプトを単体で実行した場合は従来どおり対話式です。**
- 各ステージのログは `.droneshop/logs/<日時>-<ステージ>-<サイト>.log` に保存されます。
- 設定ファイル `clusters.env` と `.droneshop/` は `.gitignore` 済みです (トークンを含むため)。

## 2. 事前準備

### 2.1 必要なツール (Mac)

`oc` `skupper` `podman` `helm` `kustomize` `tkn` `figlet` `jq` `python3` `curl`、任意で `gh`。
`podman machine` が起動していること (`ocpdeploy.sh setup` が Ansible をコンテナで実行します)。

### 2.2 リポジトリの配置

次のリポジトリを、このリポジトリと同じ親ディレクトリに clone しておきます (相対パスで参照されます)。

```
tekton-pipelines/  datamesh-dataproducts/  developerhub-skeleton/  datamesh-ai-agent-platform/
```

### 2.3 設定ファイル

**推奨: `init` で対話的に作成します。** 4 クラスタの API URL を順に入力すると、その場で `oc login` して
`clusters.env` を生成します (使わないサイトは空 Enter でスキップ)。

```bash
./droneshop.sh init
```

- 認証方法は、1) **ブラウザでログイン** (既定。`oc login --web`)、2) ユーザー/パスワード、3) トークン、4) 現在ログイン中の `~/.kube/config`、から選べます。
  - 1 は、既定のブラウザが開き、そのクラスターのログイン画面が出ます。ログインすると、トークンが、サイト別の kubeconfig に保存されます。パスワードも、トークンも、ターミナルには入力しません。
  - ブラウザが開けない環境や、クラスターが非対応のときは、警告して、2 (ユーザー/パスワード) に、自動で切り替わります。ポートを固定するときは、`LOGIN_CALLBACK_PORT` を指定します。
  - `./droneshop.sh login` も、トークンとユーザー/パスワードが未設定のサイトは、既定でブラウザでログインします。`--web` で、常にブラウザ。`LOGIN_WEB=0` で、ブラウザを使いません。
- ユーザー名は既定で `admin` です (変更は `./droneshop.sh init --user NAME`)。パスワードの入力を求める行を表示してから `oc login` が `Password:` を出します。
- **パスワードはどこにも保存しません** (`oc login` の標準プロンプトで入力)。`clusters.env` には API URL と
  kubeconfig のパスだけが入ります。セッションが切れたら `./droneshop.sh login` で再入力します。
- サイトの登録のあと、続けて、次の 2 つを確認します (どちらも任意)。
  - **ディスク拡張**: 目標サイズ (GiB) を聞きます。サイズを入れると、サイトごとに **Access Key ID** と **Secret Access Key** (非表示) を聞き、AWS 標準の認証情報ファイル (`~/.aws/credentials`、権限 0600。`AWS_SHARED_CREDENTIALS_FILE` があればそちら) の、プロファイル `droneshop-<asite|bsite|csite|dhsite>` に保存します。Access Key ID が空なら、既存のプロファイル名を聞きます (それも空なら、そのサイトは飛ばす)。`aws sts get-caller-identity --profile <名前>` で接続を確かめ、アカウントを表示します。`clusters.env` に書くのは、`DISK_SIZE_GB` と `SITE_<X>_AWS_PROFILE` (プロファイル名) だけで、**キーは書きません**。サイズが空なら、広げません。
  - **接続先の取り違え防止**: 各サイトの接続先 (API URL) は、`.droneshop/expected-servers` に記録され、違うクラスターを指すと、処理が止まります。`init` でログインしたとき、記録と違えば、「新しく作り直したクラスターですか」と聞きます。y ならそのサイトの記録だけを更新し、N (既定) なら変えません。`up` の途中で止まったときも、端末なら、同じことを画面で聞きます (端末が無い実行では、止まって、`ACCEPT_CLUSTER_CHANGE=1` の案内を出します)。
  - **AI Agent の LLM の接続先** (`aiagent` ステージに必須): 1) GPU を確保して Qwen4 を動かす (`ENABLE_GPU=1` と `ENSURE_HOURS` を書く)、2) 外部の LLM API (`LLM_API_BASE_URL` と `LLM_MODEL` を `clusters.env` に、`LLM_API_KEY` を `.droneshop/secrets.env` (権限 600) に書く。キーは `clusters.env` に書かず、画面にも出さない)、3) 後で決める (変えない)。2 → 1 のように選び直すと、古い接続先は消えます。`ENABLE_AIAGENT=0` のときは、聞きません。
  - **GitHub の認証**: `GITHUB_TOKEN` の環境変数か、`gh auth login` 済みかを確かめるだけです。**トークンは、聞かず、保存しません。**
- 再実行すると既存の `clusters.env` を `clusters.env.bak` に退避し、`SITE_*` 以外の設定 (`APPS_*` など) は引き継ぎます。

手で作る場合:

```bash
cp clusters.env.example clusters.env
chmod 600 clusters.env
```

`clusters.env` に最低限、4 クラスタの API URL と認証を記入します。

```bash
SITE_A_API=https://api.ocp.XXXXX.sandboxNNN.opentlc.com:6443
SITE_A_TOKEN=sha256~...        # または SITE_A_USER / SITE_A_PASSWORD
# B / C / DH も同様
```

主な任意設定:

| 変数 | 既定 | 用途 |
|---|---|---|
| `SITES` | `A B C DH` | 使うサイト (例: `"A B C"` で DH を除外) |
| `APPS_A` / `APPS_B` / `APPS_C` | 上表のとおり | サイトごとに Pipeline で配備するアプリ |
| `KEYCLOAK_SITES` | `A B C DH` | Keycloak を構築するサイト (構築済みなら自動スキップ) |
| `ENABLE_AIAGENT` | `1` | `0` で AI Agent Platform の配備を飛ばす |
| `GITHUB_TOKEN` | 未設定 | 未設定なら `gh auth token`、無ければ deploy 中に入力 |
| `POSTGRESQL_PASSWORD` / `OPENMETADATA_JWT_TOKEN` | 未設定 | `ENABLE_AIAGENT=1` のとき入力待ちを避けるために設定 |
| `ASITE_APICURIO_REGISTRY_URL` ほか | 自動取得 | データプロダクトのクロスサイト設定 (取得できない場合に指定) |

### 2.4 点検

```bash
./droneshop.sh doctor
```

ツール、設定ファイル、各クラスタのログイン状態、関連リポジトリの有無を確認します。

## 3. コマンド一覧

```bash
./droneshop.sh <command> [options]
```

| コマンド | 内容 |
|---|---|
| `up` | 構築 (下記ステージ順) |
| `down` | 撤去 (`up` の逆順。破壊的。`--yes` か確認入力が必要) |
| `stop` / `start` | アプリを replicas=0 にする / 元の数に戻す (クラスタ・オペレーターは残す) |
| `redeploy [apps\|dataproducts\|skupper\|rhdh\|all]` | 部分的な再デプロイ (既定: `apps`) |
| `status` | 各クラスタの状態確認 |
| `verify` | 起動確認 (読み取りだけ)。Deployment が揃っているか (replicas=0 は「停止中」)、Route が応答するか (HTTP。401/403/302 は応答あり、000 と 5xx は NG) を、サイトごとに確かめる。NG があれば終了コード 1。`up` の最後にも自動で実行する (`VERIFY_AFTER=0` で省く)。結果は `.droneshop/logs/<時刻>.verify` に `@@VERIFY …` で残る |
| `init` | 対話で 4 クラスタを登録し `clusters.env` を作成 |
| `login` | 各クラスタへ `oc login` (サイト別 kubeconfig に保存)。トークンやパスワードが未設定なら、ブラウザでログイン (`--web`) |
| `doctor` | 前提ツール・設定・ログイン状態の点検 |
| `stages` | ステージ一覧 |

| オプション | 内容 |
|---|---|
| `--site A,B` | 対象サイトを絞る |
| `--only s1,s2` / `--skip s1,s2` | 指定ステージだけ実行 / 飛ばす |
| `--from <stage>` | 指定ステージから再開 |
| `--apps web,counter` | `redeploy apps` の対象アプリを絞る |
| `-n`, `--dry-run` | 実行せず、何をどのクラスタで実行するかだけ表示 |
| `-y`, `--yes` | `down` の確認を省略 |
| `--config FILE` | 設定ファイル (既定: `./clusters.env`) |

### 出力の色

実行するコマンド (`[dry-run] …`) は緑、見出し・説明は青、エラーは赤、警告と結果はオレンジです。端末に出すときだけ色が付き、ログファイルやパイプには入りません。`NO_COLOR=1` で無効、`FORCE_COLOR=1` で強制できます。

### 進み具合・所要時間・二重実行の防止・タイムアウト

- 各ステージの前に `(n/全体)` を出し、終わると `✓ [stage] site=X 0:32 (n/全体)` を出します。最後に、ステージごとの所要時間と合計を出します。
- 実行ごとに、機械が読める記録 `.droneshop/logs/<時刻>.stages` (`@@STAGE <時刻> <ステージ> <サイト> start|ok|fail|timeout <秒>`) を残します。画面にも出すには `STAGE_MARKERS=1`。
- 失敗したら、ステージ・サイト・何番目か・ログの末尾 8 行・ここまでの所要時間と、`--from` の再開コマンドを出します。
- 同じサイトへの実行が動いている間は、次の実行を止めます (`.droneshop/lock-<サイト>`。異常終了の残りは、PID が無ければ回収します)。`--dry-run` はロックしません。
- ステージには上限があります (既定 3600 秒。`STAGE_TIMEOUT` か `STAGE_TIMEOUT_<ステージ名の大文字、- は _>` で変更。0 は無制限。`gpu` と `aiagent` は、中に待ち時間を持つので、既定では無制限 (`STAGE_TIMEOUT_LONG`))。超えると、そのステージを止めて、終了コード 124 で終わります。

### `up` のステージ順

| # | ステージ | 対象 | 実体 |
|---|---|---|---|
| 1 | `login` | 全サイト | `oc login` |
| 2 | `disk` | 全サイト | `node-disk-expand.sh` (`DISK_SIZE_GB` を指定したとき、各ノードのルートディスク (EBS) を、その GiB まで広げる。足りていれば何もしない。未設定、または AWS の認証情報 (`SITE_<X>_AWS_PROFILE` / `AWS_PROFILE` / `AWS_ACCESS_KEY_ID`) が無いサイトは、警告して飛ばす。EBS は、拡張から約 6 時間は再変更できない) |
| 3 | `monitoring` | 全サイト | `monitoring-retention.sh` (Prometheus の保持を 3 日・5GB に絞る。既存の `cluster-monitoring-config` は他の設定を残してマージ。冪等。Pod が作り直され、メトリクス履歴は消える) |
| 4 | `operators` | 全サイト | `ansible-playbook playbooks/operators.yml -e site=<サイト>` (Operator の導入は、すべて Ansible。一覧は `vars/operators.yml`: GitOps・Skupper は A,B,C,DH / Pipelines・Flink・Serverless (Knative) は A,B,C / DH だけ: Pipelines (Subscription のみ)・Streams for Apache Kafka・同 Console・Crunchy Postgres・Keycloak (RHBK)・Developer Hub (RHDH)・Connectivity Link・ACM・NFD・NVIDIA GPU・RHOAI (ACM・NFD・GPU の channel は、カタログの既定)。A,B,C の AMQ Streams・Crunchy は、`platform` ステージが Ansible のロール (podman) で入れる。CRD と CSV が揃うまで待つ。導入済みなら何もしない。KnativeServing などの CR と、TektonConfig は作らない。`down` でも Operator は残す。ほかの Operator は、順に移す) |
| 5 | `rhdh-setup` | DH | `developer-hub.sh setup` |
| 6 | `keycloak` | `KEYCLOAK_SITES` | `developer-hub.sh keycloak` (構築済みならスキップ) |
| 7 | `platform` | A,B,C | `ocpdeploy.sh setup` (AMQ Streams / Crunchy Postgres / Tekton の設定 / Flink・MinIO・Trino。Skupper・Tekton・Flink の Operator は、`operators` ステージで入れ済みのものを使う) |
| 8 | `registry-rules` | A,B,C | `apicurio-compat-rule.sh` (Apicurio の全体の互換性ルールを `BACKWARD` にする。すでにルールがあれば変更しない。互換でないスキーマを自動登録するアプリは、登録に失敗するようになる) |
| 9 | `skupper-issue` | A,B,C | site 作成 + トークン発行 |
| 10 | `skupper-link` | A,B,C | 他サイトのトークンを redeem + リスナー/コネクター + MirrorMaker2 |
| 11 | `skupper-dh` | DH | A/B/C へリンク |
| 12 | `config` | A,B,C | `droneshop-config` に他サイトの URL (Registry / Inventory / ヘルス URL / 購読トピック) を事前設定 |
| 13 | `gitops-setup` | A,B,C | `gitops.sh setup` (OpenShift GitOps の Operator、アプリの Namespace のラベル、品質ゲートの RBAC) |
| 14 | `cicd` | A,B,C | `pipeline config` + `pipeline deploy` (サイト別アプリ。Application を作ってから Pipeline を適用) |
| 15 | `dataproducts` | A,B,C | Flink Session / Lakekeeper / スキーマ登録 / ジョブ投入 / クロスサイト env 同期 |
| 16 | `rhdh-deploy` | DH | カスタムイメージ (無ければビルド) → `deploy` → A/B/C の SA トークン更新 |
| 17 | `openmetadata` | DH | `openmetadata.sh deploy` |
| 18 | `gpu` | DH | `ENABLE_GPU=1` のときのみ (既定は飛ばす)。`gpu-acquire.sh` で、Qwen4 の GPU を確保する (米国のクラスター → APAC の EC2)。APAC で確保したときは、接続先を `LLM_API_BASE_URL` / `LLM_MODEL` / `LLM_API_KEY` に設定し、応答を待つ (数十分)。`LLM_API_BASE_URL` を指定済みなら、飛ばす。GPU の課金が始まる (自動終了: `ENSURE_HOURS`、既定 4 時間)。APAC には `SITE_DH_AWS_PROFILE` (または `AWS_PROFILE`) が要る |
| 19 | `aiagent` | DH | `ENABLE_AIAGENT=1` のときのみ。`gpu` ステージで APAC に確保した記録 (`.droneshop/gpu-llm.env`) があれば、その接続先を、LLM として使う (`--only aiagent` の再実行でも) |
| 19b | `gateway` | DH | `ENABLE_MCP_GATEWAY=1` のときのみ (既定は飛ばす)。`connectivitylink.sh setup` と `deploy` で、MCP の Gateway を作る。インターネットに公開され、デフォルトのワイルドカード証明書 (秘密鍵を含む) を `connectivitylink` にコピーする |

`down` には、最初に `gpu-down` があります。APAC の EC2 の記録 (`.droneshop/gpu-llm.env`) があれば、`gpu-ec2-vllm.sh down` で終了します (クラスターの外にあるため、クラスターを消しても残り、課金が続くからです)。AWS の認証情報が無ければ、課金が続くと警告します。

`up --dry-run` は、末尾に「dry-run の結果: ステージ N 個 … 失敗: 0」と要約を出します。何も実行していません。オレンジの行 (警告) は、実行時に必要な設定や、後で決める項目です。`secrets` の承認フロー送信先は、Console の Route が `console` ステージで作られるため、dry-run では判定しません (失敗にしません)。

`config` は `cicd` の前に必須です。Tekton の `push-oc-apps` は `droneshop-config` の値を Deployment の env に
焼き込むため、他サイトの URL が未設定のままデプロイすると `Registry API URL 'http:///apis/registry/v2' is not well-formed`
で起動に失敗します。

`gitops-setup` は `cicd` の前に必須です。各アプリの Pipeline は最後に `argocd-release` で、品質ゲートの結果を Argo CD の
Application に反映します (通れば自動で Sync、通らなければ人が Sync)。そのため、Operator・Namespace のラベル・RBAC を
`gitops-setup` が先に用意し、`pipeline deploy` が Pipeline を適用する前に、アプリの Application (`<アプリのリポジトリ>/argocd/application.yaml`、
既にあれば変更しない) を作ります。`pipeline deploy` は PipelineRun も同時に起動するので、Application が後だと `argocd-release` が失敗します。
新しいクラスターでは、本番の Deployment は、最初の Sync で Git の定義から作られます (`oc new-app` で作った Deployment の引き継ぎは要りません)。
最初の PipelineRun で品質ゲートが通らなかったときは、Application が OutOfSync のままなので、人が Argo CD の画面で Sync してください。
DH の `gitops` ステージ (最後) は、DH の Application (`datamesh-console` など) 用で、そのまま残っています。
Ansible だけで構築する場合は、`tasks/gitops-install.yml` (タグ `gitops`) が Operator とラベルまでを入れます。RBAC と Application は、シェル側です。
`down` では、`gitops-setup-down` がアプリの Application を消します (Operator は残します)。確認: `./tests/test_gitops_provision.sh`
(偽の `oc` を使い、実クラスターには触れません。新規構築で通ることは、次回の構築まで確認できていません)。

Skupper を `issue` と `link` の 2 段階に分けているのは、トークン発行が全サイトで済んでから結合するためです
(従来は先に実行したサイトが、まだ無い他サイトのトークンを redeem して失敗していました)。
**トークンの有効期限は 1 時間**なので、`skupper-issue` から `skupper-dh` までは続けて実行してください。

### Operator の設定は、どこにあるか

| 知りたいこと | 見る場所 |
|---|---|
| どの Operator を、どのサイトに入れるか。channel・ソース・導入の判定 (CRD) | **`vars/operators.yml`** (一覧) と、そこから参照する **`openshift/*.yaml`** (Subscription など)。`droneshop.sh up` の `operators` ステージ (`playbooks/operators.yml`) が読む |
| channel を、カタログの既定にしたい | `vars/operators.yml` の `channel_from_catalog` (ACM・NFD・NVIDIA GPU が使う) |
| A・B・C の AMQ Streams・同 Console・Crunchy Postgres・Apicurio の channel・バージョン | **`defaults/main.yml`** (`amqchannel`、`consolechannel`、`registry_channel`、`postgres_version`、`kafka_cluster_name` など)。`platform` ステージのロール (`tasks/*-install.yml`) が読む |
| Operator のインスタンス (Kafka・DataScienceCluster・MultiClusterHub など、CR) | 各シェル (`aiagent.sh`、`acmdeploy.sh`、`gpu-setup.sh` など)。Operator 本体は、Ansible が入れ、CR だけを、シェルが作る |
| どのサイトに接続するか、ディスクの目標サイズ、AWS プロファイル | `clusters.env` (`SITE_<X>_API`、`DISK_SIZE_GB`、`SITE_<X>_AWS_PROFILE`)。Git には入れない |

**`source.env` は、Operator の設定ではありません。** `platform` ステージが、A・B・C のロールを podman で動かすときに渡す、「どのモジュールを動かすか」のフラグ (`AMQ_STREAMS`、`CONFIGURE_POSTGRES` など) と、接続情報 (`CLUSTER_DOMAIN_NAME`、`TOKEN`) です。トークンを含むため、Git には入れません。Operator の一覧や channel を、ここには書かないでください。

## 4. 初回構築

最初は dry-run で計画を確認し、サイト 1 つ・ステージ数個ずつ進めるのを推奨します。

```bash
# 1) 計画の確認 (何も実行しない)
./droneshop.sh up --dry-run

# 2) ログインと A サイトのミドルウェア
./droneshop.sh login
./droneshop.sh up --site A --only login,platform

# 3) 問題なければ B, C も
./droneshop.sh up --site B,C --only login,platform

# 4) Skupper (ここは 1 時間以内に続けて)
./droneshop.sh up --only skupper-issue,skupper-link,skupper-dh

# 5) 以降を一括
./droneshop.sh up --from cicd
```

慣れたら一括実行できます。

```bash
./droneshop.sh up
```

**失敗した場合**: 失敗したステージ名と再開コマンドが表示されます。原因を解消して、そのステージから再開します。

```bash
./droneshop.sh up --from dataproducts
```

### 構築後の確認

```bash
./droneshop.sh status
```

Pipeline は `quarkusdroneshop-cicd` プロジェクトに投入されます。ビルド・デプロイの完了は OpenShift コンソールか
`tkn pipelinerun list -n quarkusdroneshop-cicd` で確認してください。

## 5. 日常運用

### 一時停止 / 再開 (クラスタは残す)

```bash
./droneshop.sh stop            # アプリを replicas=0 (元の replicas は annotation に記録)
./droneshop.sh start           # 元の replicas に復元
./droneshop.sh stop --site A   # サイトを絞る
```

対象はアプリと RHDH (`backstage-developer-hub`) のみです。Kafka・Postgres・オペレーターは止めません。

### 再デプロイ

```bash
./droneshop.sh redeploy                          # アプリを Pipeline で再ビルド・再配備
./droneshop.sh redeploy apps --apps web,counter --site A
./droneshop.sh redeploy dataproducts             # Flink ジョブ・スキーマ・クロスサイト設定を再適用
./droneshop.sh redeploy skupper                  # トークン再発行・再リンク (期限切れ時)
./droneshop.sh redeploy rhdh                     # プラグイン再ビルド + RHDH 再起動
./droneshop.sh redeploy all
```

### 撤去

```bash
./droneshop.sh down --dry-run     # まず内容を確認
./droneshop.sh down               # 確認プロンプトあり
./droneshop.sh down --yes --site A
```

`down` は `ocpdeploy.sh cleanup` を含み、`openshift-operators` の Operator 削除などを行います。
**破壊的操作**なので対象サイトを必ず確認してください。

## 6. トラブルシュート

| 症状 | 対処 |
|---|---|
| `oc login に失敗` | トークンは通常 24 時間で失効します。`clusters.env` を更新して `./droneshop.sh login` |
| `podman machine が起動していません` | `podman machine start` |
| Skupper の redeem が失敗 | トークン期限切れ。`./droneshop.sh redeploy skupper` |
| `dataproducts` で Keycloak が見つからない | `keycloak` ステージが未実施。`./droneshop.sh up --only keycloak --site <SITE>` |
| `ASITE_APICURIO_REGISTRY_URL を自動取得できません` | A サイトの Apicurio Route を確認し、`clusters.env` に直接指定 |
| RHDH で GitHub 401 | `GITHUB_TOKEN` を設定して `./script/developer-hub.sh regithubtoken` (詳細は README) |
| アプリが `Registry API URL ... not well-formed` で CrashLoop | `droneshop-config` の URL が空のままデプロイされた。`./droneshop.sh up --only config` → `up --only cicd --apps <app>` |
| PipelineRun が Running のまま進まない (`invalid list of done tasks`) | 同名 PipelineRun の再作成で古い TaskRun が残った。`cicd` ステージは両方を削除してから作り直します |
| Sandbox を作り直した | `clusters.env` の API/トークンを更新 → `./droneshop.sh up` |
| ノード再起動のあと、Postgres の Pod が作り直せない (SCC が `fsGroup: 26` を拒否 / 3 サイトで同時に停止) | PGO (Crunchy Postgres Operator) が起動直後に OpenShift を誤判定した。`oc -n quarkusdroneshop-demo rollout restart deploy/pgo` で復旧。確認は `oc -n quarkusdroneshop-demo logs deploy/pgo \| grep "connected to Kubernetes"` が `openshift=true` になっていること (下の「7. 既知の前提・制約」参照) |
| RHDH のログインが `Unknown auth provider 'oidc'` で失敗する | 2.1 稼働中の `dynamic-plugins-rhdh` ConfigMap を **1.10 版** (`openshift/dynamic-plugins-rhdh.yaml`) で上書きした。`openshift/dynamic-plugins-rhdh-2.1.yaml` を `oc apply` して RHDH を再起動。プラグインの再ビルドは `./script/developer-hub.sh update-plugin-21` (旧 `update-plugin` は 2.1 では停止します) |

## 7. 既知の前提・制約

- **OpenShift バージョン**: A/B/C は **OCP 4.21** で作成してください。OCP 4.22 では AMQ Streams の Kafka が
  `describeMetadataQuorum` のタイムアウトで NotReady のままになります (4.21.44 では同じ版で Ready を確認済み)。

- **ノード再起動後は PGO を再起動する**: Crunchy PGO は OpenShift かどうかを **起動時に 1 回だけ**判定します
  (`connected to Kubernetes ... openshift=true`)。ノード再起動の直後に PGO が起動すると誤判定することがあり、
  Postgres の StatefulSet 雛形に `fsGroup: 26` が入って SCC に拒否され、Pod を作り直せなくなります
  (2026-12-12 に A/B/C の 3 サイトで同時に発生。直接の証拠は残っておらず、原因は推定)。
  サンドボックスのノードを再起動した後は `oc -n quarkusdroneshop-demo rollout restart deploy/pgo` を実行し、
  上記ログで `openshift=true` を確認してください。Flink の TaskManager も同じ再起動で落ちるため、
  `oc -n quarkusdroneshop-demo get pod | grep flink` で復帰を確認します (Kubernetes HA でジョブは自動復旧)。

- **Keycloak**: `dataproducts` は各クラスタの `keycloak` namespace を前提とします。既存コードからの推測で
  A/B/C/DH 全てに `keycloak` ステージを実行します。A/B/C に不要なら `KEYCLOAK_SITES="DH"` にしてください。
- **サイト自動判定**: `ocpdeploy.sh dataproducts deploy` を `--site` なしで単体実行すると、`clusters.env` の `SITE_A/B/C_API` (または `droneshop.sh` が渡す `SITE_DOMAIN_A/B/C`) と、接続中のクラスターのドメインを照らして判定します。一致しなければ止まるので、`--site` を指定してください。
  `droneshop.sh` 経由では `--site` を必ず明示して渡します。
- **`platform` は直列実行**: `source.env` と podman イメージ名を共有するため、サイトの並列実行はできません。
- **トークンの扱い**: `oc login --token` のトークンは実行中のプロセス引数に現れます (既存スクリプトと同じ)。
  `source.env` には生のトークンが書き込まれます (`.gitignore` 済み)。
- **Ansible**: `platform` ステージは、手元の `tasks/` `templates/` などを Role として使います (push していない修正も効きます)。
  GitHub の版を使うときは `ROLE_SOURCE=git` を指定します。ルート直下の構成は、Role のままにしています。Skupper・データプロダクト・RHDH は Mac のローカルツール前提のためシェルのままです。

## 8. 個別スクリプトの直接実行

`droneshop.sh` を使わず、従来どおり個別に実行することもできます (対話式)。詳細は [README](../README.md) の
「シェルスクリプト一覧」を参照してください。確認プロンプトを自動化したい場合は次の環境変数を使います。

| 変数 | 効果 |
|---|---|
| `ASSUME_YES=1` | yes/no 確認を自動で yes にする |
| `SKUPPER_SITE=A\|B\|C\|DH` | Skupper のサイト選択を省略 |
| `SKUPPER_PHASE=issue\|link` | Skupper deploy を前半 (発行) / 後半 (結合) に分ける |
| `SKUPPER_NAMESPACE=<ns>` | Skupper の対象 namespace を指定 |
| `PIPELINE_APPS="web counter"` / `all` | `pipeline deploy` のメニューを省略 |

## 別リージョンの GPU で Qwen4 を動かす (`script/gpu-ec2-vllm.sh`)

OpenShift のクラスターは、1 つのリージョンにしか置けません (別リージョンのノードは、足せません)。LLM は HTTP の API で呼ぶだけなので、GPU は、クラスターの外の、単体の EC2 に置きます。米国で GPU が取れないときに、APAC のリージョンを順に見て、空いているところで、Qwen4 (`Qwen/Qwen4-35B-A3B-FP8`) を、vLLM で動かします。

```bash
export AWS_PROFILE=droneshop-dhsite          # 明示した認証情報だけを使います (既定のプロファイルには頼りません)
APPLY=1 ./script/gpu-ec2-vllm.sh prepare     # 既定の VPC が無いリージョンに作る (新しい AWS アカウントでは、最初に 1 回)
./script/gpu-ec2-vllm.sh scan                # 読み取りだけ: リージョン × タイプの、提供される AZ と vCPU の上限
APPLY=1 ./script/gpu-ec2-vllm.sh up          # 起動 (GPU の課金が始まります)
./script/gpu-ec2-vllm.sh status              # 状態と、LLM_API_BASE_URL (起動と、モデルのダウンロードに、数十分)
APPLY=1 ./script/gpu-ec2-vllm.sh down        # インスタンスとセキュリティグループを消す (課金を止める)
```

- **探す順番**: リージョン (既定: 東京 → 大阪 → ソウル → ムンバイ → シドニー → シンガポール → その他の APAC (ハイデラバード・香港・台北・ジャカルタ・メルボルン・マレーシア・ニュージーランド・タイ。アカウントで有効化していないリージョンは飛ばす)) → タイプ (既定: `g6e.12xlarge` → `g6e.24xlarge` → `p4d.24xlarge`。米国の `GPU_TARGETS` と同じ順) → AZ。容量不足 (`InsufficientInstanceCapacity` など) なら、次へ進みます。取れたら、止まります。`GPU_REGIONS` / `GPU_TYPES` で変えられます。
- **新しい環境**: AWS アカウントが変わると、既定の VPC は引き継がれません。無いリージョンは `up` が飛ばします。`droneshop.sh up` の `gpu` ステージ (`ENABLE_GPU=1`) は、確保の前に `gpu-setup.sh operators` と `prepare` を実行します。`gpu-acquire.sh` を直接実行する場合は、先にこの 2 つを実行してください。
- **実際の空きは、`up` で起動するまで、分かりません。** `scan` が示すのは、そのタイプを提供する AZ と、vCPU の上限だけです。上限が足りないと (`g6e.12xlarge` は 48、`p5.48xlarge` は 192)、`VcpuLimitExceeded` になります。Service Quotas で、引き上げを申請してください。
- **モデル**: `g6e.12xlarge` は L40S 48GB × 4 で、`openshift/vllm-qwen4-35b-a3b.yaml` と同じ設定です (KV キャッシュの余裕は、H100 より少ない)。H100 が要るときは、`p5.48xlarge` です。
- **公開**: Caddy が、`https://<公開 IP>.sslip.io/v1` で、TLS を終端します。vLLM は、API キー (`--api-key`) で守ります。キーは、スクリプトが作り、`.droneshop/gpu-llm.env` (0600) にだけ書きます (画面には出しません)。`ALLOW_CIDR` で、443/80 の接続元を絞れます。
- **作るもの**: インスタンス 1 台と、セキュリティグループ 1 つ (タグ `Project=droneshop-gpu-llm`)。`down` は、記録したものだけを消します。
- **DH の AI Agent に渡す**: `status` に出る `LLM_API_BASE_URL`、`LLM_MODEL=qwen4-35b-a3b`、`LLM_API_KEY` (`.droneshop/gpu-llm.env` から) を、`clusters.env` か環境に設定して、`aiagent` を実行します。
- **自動終了**: `ENSURE_HOURS` (既定 4 時間) で、インスタンスが自分で終了します (`shutdown` と、終了時の動作 terminate)。`status` に、予定の時刻が出ます。

### 米国 → APAC の順で確保する (`script/gpu-acquire.sh`)

```bash
export AWS_PROFILE=droneshop-dhsite  KUBECONFIG=.droneshop/kubeconfig-DH
./script/gpu-acquire.sh              # 計画の表示
APPLY=1 ./script/gpu-acquire.sh      # 確保 (GPU の課金が始まる)
```

1. 米国のクラスター (DH) で、`gpu-setup.sh node` を実行します (GPU 4 枚以上のノード。タイプ × AZ の MachineSet を順に試し、だめなら 0 台に戻します)。取れたら、そこで終わります。モデルの Deployment (`vllm-qwen4-35b-a3b`) の起動は、これまでどおりです。
2. だめなら、`gpu-ec2-vllm.sh up` で、APAC のリージョンを順に試します。
- `GPU_ONLY=us` か `apac` で、片方だけにできます。`GPU_TYPES` で、候補を変えられます (米国も APAC も、同じ順です)。

### AI Agent 用の IAM ユーザー (`script/gpu-iam.sh`)

AI Agent が、APAC の EC2 を自分で確保するための、専用の IAM ユーザーです。クラスターに保存されている AWS の認証情報は、使いません。

```bash
AWS_PROFILE=<IAM を作れるプロファイル> KUBECONFIG=.droneshop/kubeconfig-DH ./script/gpu-iam.sh plan    # 作るものの表示
AWS_PROFILE=… KUBECONFIG=… APPLY=1 ./script/gpu-iam.sh apply   # ユーザー・ポリシー・キーを作り、Secret ai-agent-platform/aws-gpu-agent に入れる
AWS_PROFILE=… KUBECONFIG=… APPLY=1 ./script/gpu-iam.sh delete  # すべて消す
```

- 権限は、APAC のリージョンだけです。起動と SG の作成のほかは、タグ `Project=droneshop-gpu-llm` のものだけを終了・削除できます。
- アクセスキーは、画面にもログにも出ません (一時ファイル 0600 を経由して、Secret に入れ、すぐ消します)。Secret があれば、キーは、作り直しません。

- **遅延と料金**: 米国のクラスターから呼ぶと、片道 100〜150 ms 増えます。GPU は、1 時間に数ドルから数十ドルです。使い終わったら、`down` してください。

## Secret の確認と自動作成 (`droneshop.sh secrets`)

クラスターを作り直しても、必要な Secret を自動で用意する。値は、画面にもログにも出さない (名前とキー名と、有無だけ)。

```bash
./droneshop.sh secrets check                       # 読み取りのみ。あるか・キーが揃っているか
./droneshop.sh secrets apply --dry-run             # 何を作るかだけ表示
./droneshop.sh secrets apply                       # 足りないものだけ作る (既にあるものは上書きしない)
./droneshop.sh secrets apply --rotate asite-mm2-pause-token   # 指定したものを、作り直す
```

`up` の最後のステージ `secrets` でも、同じ `apply` が走る。

| 区分 | Secret | 作り方 |
|---|---|---|
| 導出 | `{a,b,c}site-{mm2-pause,k8s-view,db-reader}-token` (DH `ai-agent-platform`) | 各サイトの kubeconfig で、サービスアカウントと namespace 内だけの権限を作り、長期トークンを取る。サイトのパスワードは不要 |
| 導出 | `approval-flow-endpoint` (A/B/C `quarkusdroneshop-cicd`) | URL は DH の Console の Route、トークンは `datamesh-console-apps` |
| 導出 | `datamesh-console-trino-auth` (DH `datamesh-console`) | A/B/C の Keycloak (レルム `sso`、クライアント `datamesh-console-trino`) から取り、サイトの順に、カンマでつなぐ |
| 外部 | `coding-github-token`、`coding-anthropic-key` (DH `ai-agent-platform`) | `.droneshop/secrets.env` (雛形: `secrets.env.example`)。未設定なら飛ばす |

- ai-agent-platform の Secret を作ると、orchestrator を再起動する (環境変数は、起動時に読まれるため)。`NO_RESTART=1` で止められる。
- 対象外: `datamesh-console-kafka` (Console の Deployment が参照していない)、`anthropic-api-key` (参照元が見つかっていない)、cert-manager の ClusterIssuer と AWS/ZeroSSL の認証 (クラスターの作成側が入れたもの)。

## Keycloak の DB

A/B/C/DH の `keycloak` namespace では、素の PostgreSQL (`openshift/keycloak-pgsql.yaml`: Deployment `keycloak-pgsql` + PVC + Service) を使う。Secret `keycloak-pgsql-user` は、`developer-hub.sh keycloak` が、無いときだけ乱数で作る (既にあるものは、上書きしない)。Crunchy の PostgresCluster (`openshift/keycloak-db.yaml`) は、SCC (fsGroup) の問題が出やすいため、使わない旧案。


## 第 2 版の機能 (認証情報・実行の記録・一覧・事前確認・テンプレート)

| コマンド | 内容 |
|---|---|
| `./droneshop.sh keychain set <名前>` | 認証情報を macOS のキーチェーンに入れる (入力は画面に出ない)。`clusters.env` には `SITE_A_TOKEN=keychain:<名前>` と書く。`check` / `delete` / `list` もある |
| `./droneshop.sh history` | 実行の記録 (`.droneshop/runs/`)。`list [N]` / `show <id>` / `compare [<id> <id>]` / `delete <id>...` / `prune <残す件数>` / `clear [--yes]`。削除は、同じ実行のログも消す |
| `./droneshop.sh overview` | 4 サイトの一覧 (接続・OpenShift の版・稼働アプリ数・最後の実行の Git の版と結果・verify)。未ログインでも動く |
| `./droneshop.sh preflight` | 実行前の確認 (API・ログイン・版・権限・既定の StorageClass・Operator・ノード。1 クラスタ構成では、ボリュームの接続枠)。読み取りだけ。NG があれば exit 1 |

- ログ・画面・履歴には、キーチェーンから取り出した値と `sha256~…` を出さない (`********` に置き換える)。実行の記録には、変数の値 (秘密でないもの) と、秘密の **名前だけ** を残す。
- 実行の記録には、`quarkusdroneshop-ansible` ほかのリポジトリの Git の版 (未コミットの変更があれば `*`) が入る。「前回と違うのは何か」を `history compare` で見られる。
- Runner では、テンプレート (`webui/templates.json`)・入力項目・「同じ条件で実行」・「前回と比較」が使える。
