# RHDH 1.10 → 2.1 本切り替え手順書（未実行・承認後に実施）

前提: DH クラスタ(api.ocp.7pfxz...)。`rhdh-hub-custom:2.1` 構築済み・スモーク合格。
現状: Subscription `rhdh-subscription`(ns rhdh-operator, channel `fast`)、
Backstage CR `developer-hub`、PostgreSQL は StatefulSet `backstage-psql-developer-hub`(postgresql-15)。

## 0. 事前
1. `oc whoami --show-server` が DH であること(cluster-guard)。
2. DB バックアップ(必須): `pg_dumpall` を `developerhub-export/backstage_psql_dump_<日時>.sql` へ。
   `oc -n quarkusdroneshop-rhdh exec backstage-psql-developer-hub-0 -- pg_dumpall -U postgres > ...`
   併せて現行 CR / ConfigMap / Deployment を `oc get -o yaml` で保存。
3. 現行イメージ digest を控える(`rhdh-hub-custom:latest` = sha256:26a892ee…)。
   ロールバック用に `oc tag rhdh-hub-custom:latest rhdh-hub-custom:1.10-backup`。
4. ディスク余裕確認(単一ノード。ビルド/pull は 1 つずつ)。

## 1. Operator: fast → fast-2.1
`oc -n rhdh-operator patch sub rhdh-subscription --type=merge -p '{"spec":{"channel":"fast-2.1"}}'`
前提は 1.10.z(v1.10.8、OK)。CSV が 2.1.0 になり Pod が再作成される。Backstage CR の
postgres は **自動で 15→18 にならない**(StatefulSet は既存のまま)。

## 2. PostgreSQL 15 → 18
operator 2.1 は DB イメージが postgresql-18。既存 PVC の 15 データは 18 では起動不可。
推奨: ① ダンプ取得(0) ② StatefulSet/PVC を新規 18 で作り直し ③ `restore_data`(developer-hub.sh restore)
で復元。ROLE ハッシュの扱いは restore_data の注意書きに従う。外部 DB を使う手もある。

## 3. 設定の切替
- `openshift/dynamic-plugins-rhdh-2.1.yaml`(enabled:) を dynamic-plugins ConfigMap へ。
  1.10 は enabled: を解釈しないので **2.1 起動後に**切り替える。
- `openshift/app-config-rhdh-2.1.yaml`(signInPage 無し) を app-config ConfigMap へ。
  サインインが oidc 単独になるか画面で確認。
- 独自プラグインは plugin-proxy-server の .tgz 参照。2.1 形式(module federation)で
  `yarn dlx @red-hat-developer-hub/cli plugin export` → `npm pack` した .tgz に差し替え。
  skupper-console は image に焼き込んでいない(proxy 経由のみ)ので同様に再パック。
- mountPoints/dynamicRoutes の scalprum 設定が 2.1 で通るか要確認(未検証)。

## 4. イメージ切替
Backstage CR の `spec.deployment.patch` 内の containers[0](name: backstage-backend)の `image` を(`spec.application.image` ではない)
`image-registry.openshift-image-registry.svc:5000/quarkusdroneshop-rhdh/rhdh-hub-custom:2.1` に。
`oc rollout status` と画面(ログイン、Catalog、Create、test-report、data-catalog、Skupper)確認。

## ロールバック
1. CR の image を `rhdh-hub-custom:latest`(または 1.10-backup)に戻す。
2. ConfigMap を保存済み YAML に戻す(disabled:/signInPage 版)。
3. Subscription を `fast` に戻す(Operator のダウングレードは CSV 状況次第で不可の場合あり。
   不可なら CR を unmanaged/旧 CSV 手当てが必要)。
4. DB: 15 の PVC を温存して別名で 18 を作る方式なら、旧 StatefulSet を戻すだけ。
   作り直した場合は 0 のダンプを 15 に復元。

## 追記: 実切り替えで判明した必須事項
- **OIDC プロバイダーの有効化が必須**: 2.1 では OIDC は同梱されず、dynamic-plugins の `plugins:` 先頭に
  `oci://registry.access.redhat.com/rhdh/backstage-plugin-auth-backend-module-oidc-provider@sha256:051dc722…`
  (`enabled: true`)が無いとログインが `Unknown auth provider 'oidc'` で失敗する。
- **NetworkPolicy `allow-backstage-to-plugin-proxy` が必要**: Operator 2.1 は Developer Hub Pod に
  NetworkPolicy を付けるため、plugin-proxy-server:8080 への外向きを許可しないと .tgz を取得できない。
- **独自プラグイン .tgz は 2.1 形式で再パック**: `openshift/plugin-server.yaml` の pack-plugins を
  `rhdh-hub-custom:2.1` から `dist package.json`(フロントは `dist/mf-manifest.json` 必須。`dist-scalprum` ではない)で作る。
- **integrity の更新が必須**: .tgz を作り直すと sha512 が変わる。ConfigMap の `integrity:` を
  プロキシが配る実ファイルから再計算(`openssl dgst -sha512 -binary | base64`)して更新しないと
  install-dynamic-plugins が `integrity check failed` で Init:Error になる。
- **`./dynamic-plugins/dist/...` 指定は 2.1 では使えない**: 2.1 のイメージにこのディレクトリは無く、
  init が `Skipping 7 local plugins (directories not found)` で読み飛ばす(GitHub の Catalog 取り込み、
  Kubernetes / Topology、GitHub・Kubernetes のスキャフォールダ、http-request が無効化され、Catalog に
  Component が出なくなる)。`oci://registry.access.redhat.com/rhdh/<名前>@sha256:…`(`enabled: true`)に置き換える。
  digest は init ログの `Disabling OCI plugin oci://…` から取得できる。
- **手動登録の Location は orphanStrategy: delete の対象外**: GitHub 上のファイルを消しても、登録済みの
  Location(例: 旧 reward の 4 件)は残り、Component が表示され続ける。不要なら `locations` と対応する
  `refresh_state` の Location エンティティを削除する(行は事前に保存)。
- **旧 PostgreSQL 15 の PV(Retain)**: 切り替えの確認後に削除済み。以降のロールバックは
  `.droneshop/rhdh-backup-*/backstage_psql_dump.sql` からの復元。
- **独自フロントエンドプラグインは NFS(新フロントエンドシステム)形式が必須**: 2.1 の既定は NFS で、旧 `mountPoints` / `entityTabs`
  (`pluginConfig.dynamicPlugins.frontend`)は効かない(タブが出ない)。`src/alpha.tsx` に `createFrontendPlugin` +
  `EntityContentBlueprint` を書き、package.json の `exports["./alpha"]` で公開する。ルートで `npx tsc -p tsconfig.json`
  (dist-types に alpha.d.ts を出す) → `yarn build` → `plugin export`。タブは group `development` 配下に出る。
  ConfigMap から旧 pluginConfig は削除済み。
