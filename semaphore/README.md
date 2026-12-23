# Semaphore UI (Docker)

Ansible の実行画面と履歴が要るときに使う。Ansible の、軽い実行画面 (Tower / AWX は使わない)。

## 起動
```bash
cd semaphore
cp .env.example .env     # 値を入れる (作り方は .env.example に書いてある)。`droneshop.sh up` で起動するなら、この手順は不要 (自動で作る)
docker compose up -d --build
```
http://localhost:3000 を開き、`.env` の管理者でログインする。止めるときは `docker compose down` (データは、ボリュームに残る)。

## `droneshop.sh up` と一緒に起動する
`clusters.env` に `SEMAPHORE=1` を書くと (または `SEMAPHORE=1 ./droneshop.sh up` で)、`up` の最初に、この Semaphore を起動して、URL を表示します。
各ステージは、これまでどおり、シェルが直接実行します (Semaphore は、画面で見るためのもので、ステージの結果が履歴に残るわけではありません)。
`semaphore/.env` が無ければ、ランダムな値で自動的に作ります (権限 0600。管理者 `admin` のパスワードは、画面に出さず、`.env` の `SEMAPHORE_ADMIN_PASSWORD` にあります。すでにあれば、変えません)。`docker compose` が無い、または `openssl` が無いときは、警告して、`up` を続けます。

## 画面の設定 (1 回だけ)
1. **Key Store**: 各サイトの kubeconfig (ファイルの値)、AWS のアクセスキーなどを入れる。値は、画面にだけ入れ、Git には入れない。
2. **Repositories**: URL に `file:///repo` (このリポジトリを、読み取り専用でマウントしてある)。ブランチは `master`。
3. **Inventory**: `localhost` だけの、`ansible_connection=local` の一覧 (`tests/inventory` が使える)。
4. **Task Templates** (例):
   - Operator の導入: `playbooks/operators.yml` に、Extra vars `{"site": "DH"}` (サイトごと)。
   - 他のステージ: `bash` アプリで、`./droneshop.sh up --only <ステージ>` (環境に `KUBECONFIG` を渡す)。

## できないこと
- `platform` ステージ (`ocpdeploy.sh setup`) は、podman でロールを動かすため、このコンテナの中では動かない。手元で、`droneshop.sh up` を使う。
- イメージは、`oc` / `helm` / `jq` などを足した、`quarkusdroneshop-semaphore:local`。ビルドには、ネットワークが要る。
