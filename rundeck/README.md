# Rundeck (Community) — 実行画面

`droneshop.sh` のステージと、Ansible の Playbook を、画面から、ジョブとして実行する。履歴とログが残る。Docker で動く。

## 起動
```bash
RUNDECK=1 ./droneshop.sh up          # up の最初に起動する。rundeck/.env と realm.properties が無ければ、ランダムなパスワードで作る
# 手で起動するなら:
cd rundeck && docker compose up -d --build     # (docker compose が動かない Docker Desktop では、Compose を直接呼ぶ。droneshop.sh が、自動で探す)
```
http://localhost:4440 を開き、管理者 `admin` (パスワードは `rundeck/.env` の `RUNDECK_ADMIN_PASSWORD`) でログインする。初回は、イメージのビルドに、数分かかる。

## ジョブを登録する
```bash
./script/rundeck-setup.sh --dry-run     # 登録するものを表示
./script/rundeck-setup.sh               # プロジェクト quarkusdroneshop と、rundeck/jobs.json のジョブを登録する (何度実行しても、重複しない。同名は更新)
```
API での登録に失敗したときは、画面の Jobs → Upload Definition で、`rundeck/jobs.json` を取り込む。

| ジョブ | 内容 |
|---|---|
| `up: 全体を通しで実行` | `script/rundeck-run.sh` 経由で、`droneshop.sh up` を全ステージ。既定は dry-run。`from` で、失敗したステージから再開。`platform` と `skupper-*` は、既定で飛ばす (コンテナの中では動かない) |
| `up: ステージを選んで実行` | `droneshop.sh up --only <ステージ>`。`dry-run` なら、何も実行しない |
| `Operator の導入 (Ansible)` | `playbooks/operators.yml -e site=<サイト>` |
| `up: 全体の dry-run` | 全ステージの計画を表示 |
| `doctor` / `status` | 前提・ログインの確認 / 各サイトの状態 |

## 仕組みと注意
- このリポジトリを、コンテナの `/repo` に、**読み取り専用**で入れる。`.droneshop` (kubeconfig・ログ・接続先の記録) だけ、書き込み可。`~/.aws` は、読み取り専用 (disk ステージの AWS のプロファイル)。
- ジョブは、コンテナの中で、`oc` / `helm` / `ansible-playbook` / `aws` を使う。`platform` ステージ (`ocpdeploy.sh setup`) は、podman でロールを動かすため、コンテナの中では動かない。手元で実行する。
- ログインは、ブラウザが要る (`oc login --web`) ので、コンテナの中では、できない。先に、手元で `./droneshop.sh login` を実行して、kubeconfig を作る。
- データ (ジョブ・履歴) は、Docker のボリューム `rundeck-data` (組み込みの H2 DB)。止めるときは `docker compose down` (データは残る。消すなら `-v`)。複数人で使うなら、外部の DB にする。
- `rundeck/.env` と `realm.properties` は、パスワードを含む。`.gitignore` 済み。`realm.properties` は、コンテナが読めるよう、権限 0644 (ホストの利用者だけの Mac を想定)。
- メモリ: Docker Desktop に、8GB (最低 6GB) を割り当てる (Settings → Resources)。足りないと、Rundeck が OOM で強制終了され、画面に、つながらなくなる (`docker inspect quarkusdroneshop-rundeck` の `OOMKilled`)。Java のヒープは、`compose.yaml` の `RUNDECK_JVM_SETTINGS` で、3GB までに制限している。Apple Silicon では、Docker Desktop の「Use Rosetta for x86_64/amd64 emulation」を、オンにすると、速くなる。
- 公式イメージは、amd64 のみ。Apple Silicon では、エミュレーションで動く (遅い)。
