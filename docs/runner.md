# Runner の使い方

Runner は、`droneshop.sh` をブラウザーから実行する画面です。自分の PC だけで使います (認証はありません。公開しないでください)。構築の内容は [構築ガイド](build-guide.md) を参照してください。

> この文書の画面は、撮影用の設定 (接続先は `example.com`) と模擬の実行で撮ったものです。所要時間やエラーの内容は、実際の構築とは異なります。

## 1. 起動

### コンテナで動かす (推奨)

道具をそろえずに使えます。`build` は初回だけです。

```bash
./runner.sh build
```

```bash
./runner.sh start
```

`http://127.0.0.1:8765` を開きます。

| コマンド | 内容 |
|---|---|
| `./runner.sh status` | 動いているか |
| `./runner.sh logs -f` | ログ |
| `./runner.sh restart` | `server.py` を変えたとき |
| `./runner.sh stop` | 停止 |
| `./runner.sh login <A\|B\|C\|DH\|F>` | ホストで、ブラウザーでログインする |
| `./runner.sh host <引数>` | ホストで `droneshop.sh` を実行する |

`rhdh-deploy` を使う場合は、起動の前に `podman login registry.redhat.io` が必要です。

### ホストで直接動かす

```bash
python3 webui/server.py
```

ポートは `PORT` (コンテナは `RUNNER_PORT`) で変えます。

### コンテナで使えないもの

| 使えないもの | 代わり |
|---|---|
| 「ブラウザでログイン」 | `./runner.sh login <サイト>`、または画面の「ログイン情報」 |
| キーチェーン (`keychain:<名前>`) | 画面の「ログイン情報」でログインする |

## 2. 画面の構成

![最初の画面](images/runner/01-main.png)

| 場所 | 内容 |
|---|---|
| 右上「解析」 | `droneshop.sh` のコマンドやステージを一覧にする |
| 右上「⚙ 設定」 | 接続先、構成、認証情報の設定 |
| 左の上 | テンプレート、操作、サイト、ステージ、実行方法 |
| 左の下 | 「実行」「停止」「同じ条件で実行」「前回と比較」、履歴 |
| 右 | 進み具合、構築結果、ログ |

## 3. 初めて使うときの流れ

0. 他のリポジトリを取得する (下の 3.1)。1 つのクラスタにまとめて作る場合は、3.2 を参照。
1. 「⚙ 設定」で接続先を入れ、各サイトにログインする (4章)。
2. 操作で「実行前の確認 (preflight)」を実行する (8章)。
3. 操作「構築 (up)」を、「確認だけ (--dry-run)」のまま実行する (5章)。
4. チェックを外して実行する (6章)。
5. 失敗したら「ここから再開」を押す。
6. 終わったら、[構築ガイドの 3.4](build-guide.md) の手作業を行う。

### 3.1 他のリポジトリを取得する

構築では、`quarkusdroneshop-ansible` の他のプロジェクトを同じディレクトリ (同じ親フォルダ) にある次のリポジトリも使います。

| フォルダ | 使う処理 |
|---|---|
| `tekton-pipelines` | CI/CD |
| `datamesh-dataproducts` | データプロダクト |
| `developerhub-skeleton` | Developer Hub |
| `datamesh-ai-agent-platform` | AI Agent |
| `datamesh-console` | Console |
| `datamesh-gangiperformancesuite` | Gangi |
| `datamesh-yatasecurityinsight` | Yata |

Runner の画面で設定と「構築 (up)」を実行するだけでは、取得されません。最初に、端末で次を実行してください。

```bash
./runner.sh host repos
```

- 無いものだけを、確認してから clone します。確認を省くときは `./runner.sh host repos --yes` です。
- すでにあるフォルダは変えません (`pull` もブランチの切り替えもしません)。更新は、各フォルダで行ってください。
- fork を使う場合は、`clusters.env` の `REPO_URL_<フォルダ名を大文字にし、- を _ にした名前>` で URL を変えます (例: `REPO_URL_DATAMESH_CONSOLE`)。
- `./droneshop.sh init` を使う場合は、最後に同じ取得を行います。

### 3.2 1 クラスタにすべて構築する (single)

A・B・C と DH を、1 つの OpenShift クラスタに作る手順です。指定しない場合 (multi) は、サイトごとに別のクラスタが必要です。

> この構成は、一部の動作を実際のクラスタで確認していますが、作りたてのクラスタでの通しの完走は、まだ確認していません (2026-12-30 時点)。

**用意するもの**

- OpenShift **4.21** のクラスタ 1 つ (4.22 では、Kafka が Ready になりません)。
- **複数ノード**の構成。AWS の EBS は 1 ノードに 25〜26 個までしか接続できず、1 ノード (SNO) では `platform` の途中で足りなくなります。`up` は `platform` を動かす前に、ノードの接続上限の合計が 40 個以上あるかを確かめ、足りなければ止まります (`MIN_VOLUME_SLOTS` で変更、`0` で省略)。
- そのクラスタの API URL (`https://api....:6443`) と、管理者でログインするためのトークンか、ユーザー名とパスワード。
- ディスクを広げる場合は、そのクラスタの AWS アカウントのキー。

**手順**

1. `rhdh-deploy` を使うので、端末で `podman login registry.redhat.io` をしておきます。
2. Runner を起動し、他のリポジトリを取得します (1章、3.1)。
3. テンプレートで「**1 クラスタにすべて構築**」を選びます。確認の画面で OK を押すと、`clusters.env` に `TOPOLOGY=single` を保存します。見出しに「1 クラスタ構成 (single)」と出ます。
4. 「⚙ 設定」の「接続先」で、API URL を 1 つ入れて「保存」し、ログインします。B・C・DH には、同じ接続情報を使います。
5. 必要な場合は、「⚙ 設定」で次を入れます。
   - 「AWS」: ディスクを広げるときのキー (「構成」の `DISK_SIZE_GB` も設定します)。
   - 「GitHub」: `GITHUB_TOKEN`。
   - 「LLM」: 外部の LLM を使うときの URL とモデル名。
6. サイトは `A` `B` `C` `DH` をチェックします (テンプレートを選ぶと、チェックされます)。`F` は使えません。
7. 「確認だけ (--dry-run)」のまま実行して、計画を確認します。
8. チェックを外して実行します。失敗したら、原因を直して「ここから再開」を押します。
9. 終わったら、[構築ガイドの 3.4](build-guide.md) の手作業 (Pipeline の完了待ち、Argo CD の Sync) を行います。

**multi との違い**

| 項目 | single での動き |
|---|---|
| Namespace | アプリは `quarkusdroneshop-demo-a`、`-b`、`-c` (サイトごと) |
| サイト間の接続 | Skupper は使わず、クラスタ内の Service でつなぐ |
| 飛ばすステージ | `skupper-issue`、`skupper-dh`、`automation` (ステージの一覧に取り消し線が付く) |
| `skupper-link` | MirrorMaker2 の設定だけを行う |
| 並行実行 | 「サイトの並行実行」を 1 にすると、`platform` と `cicd` だけ、A のあとに B と C を並行して実行する |
| Operator | AMQ Streams と Crunchy Postgres は、クラスタ全体に 1 組 |
| 工場クラスタ F | 使えない (`SITE_F_API` は空にする。模擬工場は B の Namespace で動く) |
| Console の受け入れ検査 | 定義を配備しない |

**使う Namespace**

構築の途中で、次の Namespace を使います。該当するステージを実行すると作られます。

| Namespace | 内容 |
|---|---|
| `quarkusdroneshop-demo-a` | 受注 (web、counter)、Kafka などの基盤 |
| `quarkusdroneshop-demo-b` | 生産管理、製造、在庫、模擬工場 |
| `quarkusdroneshop-demo-c` | 本部 (homeoffice、homecustomer-ui) |
| `quarkusdroneshop-cicd` | アプリの Pipeline |
| `quarkusdroneshop-rhdh` | Developer Hub |
| `openmetadata` | OpenMetadata |
| `datamesh-console` | Datamesh Console |
| `ai-agent-platform`、`ai-agent-cicd` | AI Agent と、その Pipeline |
| `keycloak` | 認証 |
| `openshift-operators` | クラスタ全体の Operator (AMQ Streams、Crunchy Postgres など) |
| `openshift-gitops`、`openshift-pipelines` | Argo CD、Tekton |
| `openshift-serverless`、`knative-serving`、`knative-serving-ingress`、`knative-eventing` | Serverless |
| `openshift-user-workload-monitoring` | 監視 |
| `openshift-nfd`、`nvidia-gpu-operator` | GPU の Operator |
| `redhat-ods-operator`、`redhat-ods-applications`、`redhat-ods-monitoring` | OpenShift AI |
| `rhdh-operator` | Developer Hub の Operator |
| `cert-manager`、`cert-manager-operator` | 証明書 |
| `open-cluster-management` | ACM |

任意の機能を使うときは、次も使います。

| Namespace | 使うとき |
|---|---|
| `ai-model-serving` | GPU でモデルを動かす |
| `connectivitylink` | MCP の Gateway を作る |
| `gangi` | Gangi (負荷テスト) を配備する |
| `yata` | Yata Security Insight (セキュリティ診断) を配備する |

OpenShift が最初から持つ Namespace は、含めていません。Operator が自動で作る Namespace が、ほかに増えることがあります。

**クラスタを作り直したとき:** 「接続先」の API URL を新しいものに変えて、ログインし直します。B・C・DH の接続情報は、次に実行したときに、新しいもので上書きします。

**端末で実行する場合:** `clusters.env` に `TOPOLOGY=single` と `SITE_A_API` を書いて、次を実行します。

```bash
./droneshop.sh login --site A
```

```bash
./droneshop.sh up --site A,B,C,DH
```

multi に戻すときは、「⚙ 設定」の「構成」で、クラスタ構成を `multi` にします。

## 4. 設定 (⚙ 設定)

タブは6つです。変えた項目だけを保存します。保存の前の内容は `clusters.env.bak` に残ります。

### 4.1 接続先

![接続先](images/runner/02-settings-connect.png)

1. 使うサイトの「OpenShift API URL」に、`https://api....:6443` を入れます (Web コンソールの URL ではありません)。使わないサイトは空にします。
2. 下の「保存」を押します。
3. 次のどちらかでログインします。
   - 「ブラウザでログイン」(ホストで動かしているとき)
   - 「ログイン情報」を開き、トークン、またはユーザー名とパスワードを入れて「保存してログイン」
4. 行の下の表示で、ログインできたかを確認します。

パスワードとトークンは保存せず、kubeconfig (`.droneshop/kubeconfig-<サイト>`) だけを残します。トークンの期限が切れたら、入れ直します。接続先が前回と違うときは、作り直したクラスターかを確認する画面が出ます。

### 4.2 構成

![構成](images/runner/03-settings-config.png)

使うサイト、ディスクの大きさ、AI Agent や GPU の有無、アプリの一覧、AWS プロファイル名などです。空欄は既定の値を使います。「GPU を確保する」を `1` にすると、**課金が始まります**。

### 4.3 GitHub

![GitHub](images/runner/04-settings-github.png)

`rhdh-deploy` が使う `GITHUB_TOKEN` です。リポジトリを作れる権限が要ります。`clusters.env` に保存し、DH クラスターの Secret にも入ります。Secret に登録済みの場合は、ここで変えても置き換わりません。

### 4.4 AWS

![AWS](images/runner/05-settings-aws.png)

`disk` と `gpu` のステージが使います。サイトごとに Access Key ID と Secret Access Key を入れ、「保存して接続確認」を押します。キーは `~/.aws/credentials` に入り、`clusters.env` にはプロファイル名だけが入ります。「接続確認だけ」で、登録済みのキーを確認できます。

### 4.5 プラットフォーム

![プラットフォーム](images/runner/06-settings-platform.png)

`platform` ステージが使う `source.env` のフラグです。通常は変えません。「デプロイを削除する」は `false` のままにします。

### 4.6 LLM

![LLM](images/runner/07-settings-llm.png)

外部の LLM API の URL とモデル名です。API キーは、この画面では扱いません (`.droneshop/secrets.env` などで用意します)。

## 5. 操作、サイト、ステージを選んで実行する

### 5.1 操作

| 操作 | 内容 | クラスターの変更 |
|---|---|---|
| 構築 (up) | ステージを順に実行する | する (dry-run はしない) |
| status、verify、overview | 状態の確認 | しない |
| 実行前の確認 (preflight)、doctor | 実行できるかの点検 | しない |
| secrets check | 必要な Secret の有無 | しない |
| login | ブラウザーでログイン | ログインのみ |
| 前回との比較 | 直近2回の実行の差 | しない |

### 5.2 サイトとステージ

- **サイト:** チェックしなければ、全部が対象です。
- **ステージ:** 「全部」を開くと一覧が出ます。選べるのは 1 つだけで、そのステージだけを実行します (別のものを選ぶと、前のチェックは外れます)。
- **チェックしたステージから最後まで (--from):** 途中からやり直すときに使います。

### 所要時間の目安

「構築 (up)」では、実行ボタンの下に目安が出ます。実行中は、進み具合の欄に完了予定の時刻と残り時間が出ます。

- 過去に成功した実行の、ステージとサイトごとの所要時間 (直近 10 回の中央値) を足したものです。
- 実績がないステージは含めず、その件数を表示します。
- 初回の構築、イメージの取得、GPU の空き待ちでは、大きくずれます。最後の起動確認と、パイプラインの完了は含みません。

### サイトの並行実行と、時間の調べ方

- 「設定」の「サイトの並行実行」を 1 にする (`clusters.env` の `PARALLEL=1`) と、`monitoring` と `operators` などは、サイトを並行して実行します (1 クラスタ構成は `platform` と `cicd` だけ)。画面の行の先頭に `[A]` のようにサイトが付きます。失敗があっても、ほかのサイトの終了を待ってから止まります。
- 各ステージのログと同じ場所に、行の先頭に時刻を付けた `<時刻>-<ステージ>-<サイト>.timed.log` が残ります。時間のかかる処理を調べるときに使います。

![ステージの一覧](images/runner/08-stages.png)

### 5.3 試す (dry-run)

「確認だけ (--dry-run)」は、最初からチェックされています。「実行」を押すと、何をどのサイトで実行するかだけを表示します。

![dry-run の結果](images/runner/09-dryrun.png)

オレンジの行は、実行の前に設定が必要なものや、後で決める項目です。

## 6. 実際に実行して、結果を見る

「確認だけ」のチェックを外して「実行」を押し、確認の画面で OK を押します。実行は同時に1件です。画面を閉じても続きます。「停止」で止めると、途中の状態が残ることがあります。

### 6.1 失敗したとき

![失敗した結果](images/runner/10-result-fail.png)

- 上の欄に、成否、所要時間、ステージ数、稼働アプリ数、応答した Route 数が出ます。
- 失敗したステージと、ログの末尾が出ます。
- 原因を直してから「ここから再開」を押すと、そのステージから実行します。
- 「サイト × ステージ」の表で、どこまで終わったかを確認します (横にスクロールできます)。

### 6.2 成功したとき

![成功した結果](images/runner/11-result-ok.png)

実際の構築では、起動確認の結果と、アクセス先のリンクも出ます (ステージを指定して実行したときは出ません)。

## 7. 履歴

![履歴の結果](images/runner/12-history.png)

| 操作 | 内容 |
|---|---|
| 履歴の行を押す | その実行の結果とログを表示する |
| 同じ条件で実行 | 選んだ履歴の条件で、もう一度実行する |
| 前回と比較 | 直近2回の Git の版、引数、結果、時間の差を表示する |
| 行の ✕ | その履歴とログを削除する |
| 古いものを消す | 新しい10件を残して削除する |

![前回との比較](images/runner/13-compare.png)

この画面の履歴は、Runner から実行した分だけです。端末で実行した分は `./droneshop.sh history` で見ます。

## 8. テンプレート

よく使う条件を選ぶと、左の欄に反映されます。テンプレートによっては、制限時間などの入力欄が出ます。

![テンプレートを選んだ状態](images/runner/14-template.png)

| 付属のテンプレート | 内容 |
|---|---|
| 全サイトを確認だけ (dry-run) | up の計画を見る |
| 指定したステージから最後まで | 途中からやり直す (制限時間を選べる) |
| 1 クラスタにすべて構築 | A・B・C・DH を 1 つのクラスタに作る ([3.2](#32-1-クラスタにすべて構築する-single)) |
| 実行前の確認 (preflight) | 点検 |

「現在の条件を保存」で、自分用のテンプレート (★) を作れます。★ を選ぶと削除のボタンが出ます。秘密の値は保存できません。

![テンプレートを保存した状態](images/runner/15-template-saved.png)

### 実行前の確認 (preflight)

API への接続、ログイン、権限、StorageClass、Operator、ノードを、読み取りだけで点検します。次の図は、接続できない場合の表示です。

![preflight の結果](images/runner/16-preflight.png)

## 9. 解析

![解析](images/runner/17-analyze.png)

`droneshop.sh` を読んで (実行はしません)、コマンド、オプション、ステージ、設定変数を一覧にします。画面に無いコマンドは、「許可」にチェックして「採用して保存」すると実行できます。

- 許可したコマンドは、既定で `--dry-run` で実行します。
- `down` などの**破壊的**なコマンドも、許可して確認の印を付けると実行できます。許可は慎重にしてください。
- `init` や `keychain` のように、途中で入力が必要なコマンドは許可できません。
- 別のシェルファイルを選ぶと、参照だけできます (実行はしません)。

## 10. ファイルの場所

| 内容 | 場所 |
|---|---|
| 接続先と設定 | `clusters.env` (変更前は `clusters.env.bak`) |
| kubeconfig、ログ、履歴 | `.droneshop/` |
| 自分用のテンプレート | `.droneshop/webui-templates.json` |
| 付属のテンプレート | `webui/templates.json` |
| AWS のキー | `~/.aws/credentials` |

保存した秘密の値は、画面に表示せず、ログでは伏せます。実装の詳しい仕様は [webui/README.md](../webui/README.md) を参照してください。
