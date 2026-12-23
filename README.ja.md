# CCUsageMenu

[English](README.md)

`ccusage` の利用状況を、Mac のメニューバーからすぐ確認できる軽量アプリです。
利用履歴はローカルで処理し、外部サーバーへ送信しません。料金を最新に保つため、`ccusage` が LiteLLM の料金表をオンラインで取得します。Devin のコスト概算のため、アプリ自身も同じ LiteLLM の料金表を取得します。

<p align="center">
  <img src="docs/ccusage-menu.png" width="320" alt="当日のコスト、7日間のグラフ、トークン内訳、モデル別利用状況を表示する CCUsageMenu">
</p>

## 主な機能

- 今日のコストとトークン使用量
- 過去7日間のコスト／トークングラフ
- 日付を選択してサービス、トークン内訳、モデル別利用状況を確認
- 月間カレンダーから過去の利用状況を確認
- メニューバーに今日のコスト、トークン数、またはアイコンのみを表示
- 日本語／英語表示、集計タイムゾーン（JST／UTC）、更新間隔の設定
- Claude・Codex の利用サービス表示（クリックでそのサービスのみ表示）
- Devin CLI のローカルセッションを `~/.local/share/devin/cli/sessions.db` から直接集計（[Devin の利用状況](#devin-の利用状況)を参照）

## 必要環境

- macOS 14 Sonoma 以降
- [`ccusage`](https://github.com/ryoppippi/ccusage) コマンド

開発する場合は、追加で Xcode 16 以降と Swift 6 が必要です。

## Devin の利用状況

`ccusage` は Devin に対応していないため、アプリが Devin CLI のローカル DB（`$XDG_DATA_HOME/devin/cli/sessions.db`、既定は `~/.local/share/devin/cli/sessions.db`）を読み取り専用で開き、日別の集計に合算します。Devin Cloud のセッションは含みません。

- コストは LiteLLM のトークン単価による従量課金の概算で、実際の Devin のプランや ACU の請求額ではありません。
- LiteLLM の料金表にないモデル（`swe-2-1-max` など）は $0 として集計し、モデル別の金額欄は `-` と表示します。
- 会話の圧縮やフォークで Devin がコピーしたメッセージは、生成された日に 1 回だけ数えます。

## インストール

1. [Releases](../../releases/latest) から最新の `CCUsageMenu-*.zip` をダウンロードします。
2. 展開した `CCUsageMenu.app` を `Applications` フォルダへ移動します。
3. 初回は Finder でアプリを右クリックし、**開く**を選択します。

GitHub Actions で作成する配布物は ad-hoc 署名です。Apple Developer ID による公証は行っていないため、初回起動時に macOS の確認が表示されます。

`ccusage` が未導入の場合は、先にグローバルインストールしてください。

```sh
npm install -g ccusage
```

## ソースから実行

```sh
git clone <repository-url>
cd ccusage_manu
swift run CCUsageMenu
```

Finder から起動できる `.app` を作る場合:

```sh
./Scripts/build-app.sh
open .build/CCUsageMenu.app
```

## テスト

```sh
swift test
```

サンプルデータを使って README のスクリーンショットを再生成できます。実際の利用データは読み込みません。

```sh
./Scripts/generate-screenshot.sh japanese
```

## リリース

`v` から始まるタグを push すると、GitHub Actions がテスト、アプリのビルド、zip 化、SHA-256 チェックサムの作成を行い、GitHub Release を公開します。

```sh
git tag v0.1.0
git push origin v0.1.0
```

通常の push と pull request では、[CI workflow](.github/workflows/ci.yml) がテストとアプリバンドルの検証を行います。
