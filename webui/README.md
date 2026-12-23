# droneshop 実行画面

`droneshop.sh` を、ブラウザーから実行します。自分の PC だけで使う前提です。

```sh
python3 webui/server.py      # http://127.0.0.1:8765 (PORT で変更)
```

- できること: `up` (ステージ・サイトの指定、既定は `--dry-run`)、`status`、`doctor`、`secrets check`、`login --web`
- できないこと: `down` などの削除系、途中で入力が必要な操作 (`init` など)
- 実行は同時に 1 件。ログと履歴は `.droneshop/webui/` に保存します (トークンなどは伏せます)
- 画面を閉じても実行は続きます。サーバーを Ctrl+C で止めると、実行中の処理も止めます
- ほかの人に公開しないでください (認証はありません)
