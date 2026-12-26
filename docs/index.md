# quarkusdroneshop-ansible

QuarkusDroneShop (Data Mesh のデモ) を OpenShift に構築する自動化です。`droneshop.sh` で、複数のクラスタをまとめて構築します。

## 文書

| 文書 | 内容 |
|---|---|
| [構築ガイド](build-guide.md) | 前提、サイト構成、構築の手順とステージ |
| [Runner の使い方](runner.md) | ブラウザの画面から実行する方法 |
| [運用手順書](runbook.md) | 4 クラスタの構築、停止、再デプロイ |
| [Connectivity Link](connectivity-link.md) | API の入口と認証 |

個々のスクリプトの説明は、リポジトリの `README.md` を参照してください。

## バージョン

| 対象 | バージョン |
|---|---|
| OpenShift (A / B / C) | 4.21 (4.22 では Kafka が NotReady になる) |
| OpenShift (DH) | 4.22 |
| Apicurio Registry | 3.3.x (`defaults/main.yml` の `registry_channel`) |

AMQ Streams と Crunchy PostgreSQL の CSV は、実行時にカタログの最新を使います。
