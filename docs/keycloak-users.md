# Keycloak のユーザー

Datamesh Console と AI Agent のログインに使う Keycloak (レルム `ai-agent`) のユーザーです。

## 標準のユーザー

| ユーザー | パスワード (標準) | 権限 |
|---|---|---|
| `nmushino` | `password0` | 管理者 (レルムロール `admin`) |
| `user1` | `password1` | 利用者 |
| `user2` | `password2` | 利用者 |
| `user3` | `password3` | 利用者 |

`droneshop.sh up` の `aiagent` ステージが、この 4 人を作り、**実行のたびにパスワードをそろえます**。初回ログインでの変更は求めません。

> **注意**: 標準の値はデモ用で、このリポジトリで公開されています。Keycloak はインターネットから到達できるので、
> デモ以外で使うとき、または他の人が触れる環境で使うときは、必ず下の方法で変えてください。

## パスワードを変える

- `./droneshop.sh init` の質問、または Runner の設定画面の Keycloak で入力します (`.droneshop/secrets.env` に権限 600 で保存)。
  `user1`〜`user3` は、入力すると 3 人とも同じ値になります。
- 以前に保存した値があると、標準の値より優先されます。標準に戻すときは、`.droneshop/secrets.env` の
  `KEYCLOAK_INITIAL_USER_PASSWORD` と `KEYCLOAK_USER_PASSWORD` の行を消します。
- 画面で各自が変えたパスワードを残すときは、`KEYCLOAK_KEEP_PASSWORDS=1` を付けて実行します。

## ユーザーを追加する

### プロビジョニングで追加する

`KEYCLOAK_NORMAL_USERS` に、利用者の名前を空白区切りで並べます (標準の 3 人も書きます)。

```bash
KEYCLOAK_NORMAL_USERS="user1 user2 user3 user4" ./droneshop.sh up --only aiagent
```

`user<番号>` の名前は、パスワードが `password<番号>` になります。それ以外の名前は `KEYCLOAK_USER_PASSWORD` の値になり、
指定が無ければパスワード無し (ログイン不可) で作ります。

管理者にする人は、`KEYCLOAK_APPROVER_USERS` に並べます (指定すると、並べた人だけに `admin` を付けます)。

```bash
KEYCLOAK_APPROVER_USERS="nmushino user4" ./droneshop.sh up --only aiagent
```

### 管理画面で追加する

1. Keycloak の管理コンソール (`oc get route -n keycloak` のホスト) に入ります。管理者の認証情報は、
   `keycloak` Namespace の Secret `keycloak-initial-admin` にあります。
2. レルム `ai-agent` を選びます。
3. **Users** → **Create new user** で、ユーザー名を入力して作ります。
4. **Credentials** → **Set password** で、パスワードを設定します (**Temporary** はオフ)。
5. 管理者にするときは、**Role mapping** → **Assign role** で `admin` を付けます。

管理画面で追加したユーザーは、クラスタを作り直すと消えます (Keycloak のデータを復元しない場合)。
