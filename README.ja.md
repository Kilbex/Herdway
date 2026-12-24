# Herdway

**ファイルを変更したセッションを見つけ、残りクォータを確認し、別のエージェントで作業を引き継ぐ。**

Herdway は、**Claude Code、Codex、Antigravity、Cursor、OpenCode、Copilot CLI** のためのネイティブ macOS アプリです。各ツールが Mac 上にすでに保存しているローカル記録を読み取るため、Herdway のアカウントを作成せずにプロジェクト横断で検索し、未完了の変更を確認し、設定の問題を診断できます。

[![CI](https://github.com/Kilbex/Herdway/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/Herdway/actions/workflows/ci.yml)
[![最新リリース](https://img.shields.io/github/v/release/Kilbex/Herdway?label=Download&color=167963)](https://github.com/Kilbex/Herdway/releases/latest)
[![MIT ライセンス](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14.5 以降](https://img.shields.io/badge/macOS-14.5%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md) · 日本語 · [한국어](README.ko.md) · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md)

[ダウンロード](#ダウンロード) · [Mac でビルドする](#mac-でビルドする) · [引き継ぎを試す](#引き継ぎを試す) · [アプリを探索する](#アプリを探索する) · [プライバシーと権限](#プライバシーと権限) · [コマンドラインツール](#コマンドラインツール)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/overview-dark.png">
  <img src="docs/assets/overview-light.png" alt="最近のコーディングセッション、残りクォータ、設定上の問題を表示する Herdway の概要画面" width="100%">
</picture>

*合成データを使用した概要画面です。この例では、Claude Code のある枠の残りが 12% である一方、Codex の週次クォータは 59% 残っています。*

## 引き継ぎを試す

Claude Code が修正の途中で使用上限に達したとします。次に担当する人やエージェントは、どのファイルが変更され、どのテストがまだ実行されていないかを知る必要があります。

1. **Sessions（セッション）** を開き、**Ended on a limit（上限到達で終了）** を選択します。該当の会話を選び、最後の応答、記録された編集内容、現在の Git ステータスを確認します。
2. **Projects → Memory & notes（プロジェクト → メモリとノート）** で、そのフォルダの **What the next agent gets…（次のエージェントに渡される内容…）** を確認します。必要に応じて作業ノートを有効にし、引き継ぎ先のエージェントを接続します。
3. 終了したセッションから **Continue in Codex（Codex で続行）** を選択します。提案されたプロンプトを確認し、残っているチェック項目を追記して、**Copy（コピー）** または **Open in Terminal（ターミナルで開く）** を選びます。
4. ターミナルを選ぶと、同じフォルダで新しいセッションが始まります。編集を始める前に、作業ノートの内容を現在の作業ツリーと照合するようエージェントに依頼してください。

続行機能は、Claude Code、Codex、または Antigravity クライアントがインストールされている対応セッションで利用できます。元の会話自体を続けたい場合は、対応セッションで **Resume in Terminal（ターミナルで再開）** を使用してください。

## ダウンロード

ユニバーサル macOS ディスクイメージ（**Apple シリコン・Intel 両対応**、**macOS 14.5 以降**）を [GitHub Releases](https://github.com/Kilbex/Herdway/releases/latest) から直接ダウンロードできます。

1. [最新リリース](https://github.com/Kilbex/Herdway/releases/latest)から **`Herdway-2.3.1.dmg`** と **`SHA256SUMS.txt`** をダウンロードし、必要に応じてチェックサムを検証します。

   ```sh
   shasum -a 256 -c SHA256SUMS.txt
   ```

2. DMG を開き、**Herdway** を **Applications** フォルダへドラッグします。
3. ディスクイメージを取り出し、**Applications** から **Herdway** を開きます。

**初回起動時（アドホック署名・Apple 未公証）：** SHA-256 チェックサムはダウンロードしたバイト列の整合性を確認するものであり、Apple による公証ではありません。初回起動時に macOS にブロックされた場合は**完了（Done）**をクリックし、**システム設定 → プライバシーとセキュリティ（System Settings → Privacy & Security）**の**セキュリティ（Security）**欄で**このまま開く（Open Anyway）**をクリックしてください（macOS 15 Sequoia 以降では `Control-click → 開く` による回避は廃止されています）。または、インストール後にターミナルで隔離属性を解除できます。

```sh
xattr -dr com.apple.quarantine /Applications/Herdway.app
```

アドホック署名はビルドごとに変化するため、アップデート後にデスクトップ・書類・ダウンロードフォルダへのアクセス許可を再度求められる場合があります。リビルド間で権限を保持したい場合は、下記の手順でローカルビルド・署名を行ってください。GitHub Release ビルドには内蔵アップデートフィードが含まれないため、新バージョンの通知には **Watch → Custom → Releases** をご利用ください。

## Mac でビルドする

Herdway は **macOS 14.5 以降**で動作します。ソースからビルドするには、**Xcode 27.1**、Git、および `python3` として呼び出せる Python 3.11 以降が必要です。Xcode プロジェクトはリポジトリに含まれています。

Xcode 26.6 で arm64 Release ターゲットのビルド中に Swift コンパイラがクラッシュする場合は、Xcode 27.1 に切り替えてください。ターミナルがどのバージョンを使っているかは `xcodebuild -version` で確認できます。

ソースを置きたいディレクトリで、4 つのリポジトリを**並列にクローン**してください。Xcode は残りの 3 つのライブラリを相対パスで参照します。

```sh
git clone https://github.com/Kilbex/Herdway.git
git clone https://github.com/Kilbex/MemoPier.git
git clone https://github.com/Kilbex/MCPTare.git
git clone https://github.com/Kilbex/QuotaPier.git

cd Herdway
python3 -B ../MemoPier/tools/prepare-build.py
xcodebuild -project Herdway.xcodeproj -scheme Herdway \
  -configuration Release -derivedDataPath build/DerivedData \
  CODE_SIGN_IDENTITY=- build
open build/DerivedData/Build/Products/Release/Herdway.app
```

これにより、チェックアウト内にアドホック署名されたアプリが作成されます。`/Applications` に何もインストールせずに試すことができます。初回スキャン前には、ウェルカム画面でローカルアクセスについて案内されます。

<details>
<summary>独自ビルドのインストール、署名、パッケージ化</summary>

- `tools/install.sh --restart` を実行すると、ビルドして `/Applications` にインストールし、Herdway を再起動します。既存のコピーを置き換えることも可能です。
- 利用可能な署名 ID を確認するには `tools/signing.sh` を実行します。ローカルの開発証明書をお持ちの場合、`tools/signing.sh pin` で選択内容を Git 管理外の `Config/Signing.local.xcconfig` に記録できます。安定した署名 ID を使うことで、リビルドをまたいでも macOS がフォルダアクセス権限を記憶しやすくなります。
- `python3 -B tools/memory_release.py check` を実行すると、MemoPier と[ピン留めされた入力](Config/MemoPier.lock.json)を比較できます。差分がある場合は、パッケージ化の前に記録されている MemoPier のリビジョンをチェックアウトしてください。
- `tools/make_dmg.sh` は `dist/` 配下にディスクイメージを作成します。ローカルのアドホックビルドには Apple の公証（notarization）は含まれません。

</details>

## アプリを探索する

**⌘K** を押すとセッション、プロジェクト、スキル、コマンドへすばやく移動できます。**⌘?** を押すとアプリ内ガイドが開きます。

| ビュー | ショートカット | 最初に確認すると便利なこと |
| --- | --- | --- |
| Overview（概要） | `⌘1` | **Quotas（クォータ）** でリセット時刻と鮮度を、**Usage（使用量）** で日次合計と API レート換算の見積もりを確認できます。 |
| Doctor（診断） | `⌘2` | 見つからない実行ファイル、処理の遅いフック、エージェントから認識されていないスキルを検出します。変更案を確認してから適用できます。 |
| Projects（プロジェクト） | `⌘3` | 各エージェントが記録した起動時コンテキストと、指示ファイル・スキル・MCP ツールの推定サイズを比較します。 |
| Sessions（セッション） | `⌘4` | 入力してタイトルやプロジェクトで絞り込み、Return キーで会話本文を検索します。**Edits uncommitted（未コミットの編集）** で絞り込むと未完了の作業に戻れます。 |
| Live Runtime（ライブ実行） | `⌘5` | 入力待ち状態の実行中エージェントや、エージェント終了後に残った MCP プロセスを見つけます。 |
| Inventory（インベントリ） | `⌘6` | スキル、ルール、フック、プラグイン、MCP サーバーを設定している元のファイルまで辿れます。 |
| Agents（エージェント） | `⌘7` | インストール済みバージョンや設定値と、実際のセッションに記録された値を比較します。 |

<details>
<summary>サンプルプロジェクトでの Sessions と Doctor の画面を見る</summary>

**Sessions（セッション）** は複数のエージェントをまたいだ会話をまとめて表示します。下部のフィルターで上限到達、エラー、未反映のファイル変更を切り替えられます。

![エラー、上限到達、未コミット編集のフィルターを備えた 6 エージェント横断のセッション履歴画面](docs/assets/sessions-dark.png)

**Doctor（診断）** は具体的な設定上の問題を指し示します。この例では、存在しないサーバーコマンドと遅延しているフックの両方が同じプロジェクトに影響しています。

![スキル予算の警告、見つからない MCP コマンド、フックの実行時間を表示する Doctor 画面](docs/assets/doctor-light.png)

</details>

対応範囲はエージェントやバージョンによって異なります。たとえば、Cursor デスクトップ版の履歴は会話検索に対応していますが、クォータの読み取りやターミナルでの再開コマンドには非対応です。Git はファイルの現在の状態を報告するため、セッション終了後に行われた変更が含まれる場合があります。部分的な読み取りにはラベルが付き、推定値には `≈` が付きます。

## プライバシーと権限

- **Mac の中で完結。** Herdway はインデックス、作業ノート、オプションのプロジェクトメモリ、編集バックアップをすべてローカルに保存します。分析用テレメトリは一切ありません。コーディングエージェントはコンテキストをプロバイダーへ送信する可能性があるため、ノートを共有する前に内容を確認してください。
- **安全なファイル変更。** 対応している設定編集では、事前に差分（diff）を表示し、ローカルバックアップを保存し、その間に別の変更が入っていないか検証します。対応する編集は **⌘Z** で元に戻せるほか、**Settings → Backups（設定 → バックアップ）** から保存済みバージョンを確認できます。Git のチェックはリモートへの fetch を行わずに実行されます。
- **能動的なチェック。** MCP テストは設定されたプロセスを起動したりエンドポイントに接続したりする場合があります。信頼していないプロジェクトの定義は、承認する前に必ず確認してください。Antigravity の使用量更新は `agy` を通じてプロバイダーと通信することがあります。自動チェックは **Settings → General → Scans（設定 → 一般 → スキャン）** で見直せます。

詳細は[セキュリティとローカルアクセス](SECURITY.md)を参照してください。スクリーンショットや診断レポートを共有する前には、プライバシーモード（**⇧⌘P**）を活用し、内容をすべて確認してください。

## コマンドラインツール

各パッケージはアプリと独立して動作し、オフラインで試せるデモを備えています。

| プロジェクト | インストール後に試す | Swift ライブラリ |
| --- | --- | --- |
| [MemoPier](https://github.com/Kilbex/MemoPier) | `memopier demo` は、1 つの意思決定と引き継ぎが 3 つのエージェント間を移動する様子を示します。 | `MemoPierKit` |
| [MCPTare](https://github.com/Kilbex/MCPTare) | `mcptare demo` は、ツール数、起動時間、推定スキーマトークン数を比較します。 | `MCPTareKit` |
| [QuotaPier](https://github.com/Kilbex/QuotaPier) | `quotapier demo --compact` は、ターミナル向けの 1 行クォータ表示をプレビューします。 | `QuotaPierKit` |

## Vigla との統合予定

Herdway は今後のアップデートで、機能を強化した [Vigla](https://github.com/Kilbex/Vigla) を統合する予定です。Vigla は複数のコーディングエージェントをそれぞれ独立した Git ワークツリーで並行して実行し、マージ前に変更内容をレビューします。

## ローカライズ

Herdway は **English (`en`)、简体中文 (`zh-Hans`)、繁體中文 (`zh-Hant`)、日本語 (`ja`)、한국어 (`ko`)、Español (`es`)、Français (`fr`)、Deutsch (`de`)** に対応しています。デフォルトでは macOS の言語設定（または `HERDWAY_LANG`）に従います。**Settings → General → Workspace → Language（設定 → 一般 → ワークスペース → 言語）** からいつでも言語を切り替えられ、`MCPTareKit`、`QuotaPierKit`、`MemoPierKit` の表示ラベルも連動して同期されます。翻訳は標準の Apple String Catalog（[Herdway/Resources/Localizable.xcstrings](Herdway/Resources/Localizable.xcstrings) および [Herdway/Resources/InfoPlist.xcstrings](Herdway/Resources/InfoPlist.xcstrings)）で管理されており、`python3 tools/sync-l10n.py --check` で検証できます。

## コントリビュート

まずは[ビルドとテストのガイド](CONTRIBUTING.md)をご覧ください。的確なコントリビューションを行うには、不足しているエージェント記録や設定のエッジケースを合成ファイルで再現することをおすすめします。実際のエージェントやライブの MCP チェックを実行せずにフィクスチャスイートを検証するには、以下を実行します。

```sh
xcodebuild -project Herdway.xcodeproj -scheme Herdway \
  -destination 'platform=macOS' -parallel-testing-enabled NO \
  CODE_SIGN_IDENTITY=- test \
  -skip-testing:HerdwayTests/SmokeTests -skip-testing:HerdwayTests/BenchTests
```

[変更履歴](CHANGELOG.md) · [問題を報告](https://github.com/Kilbex/Herdway/issues) · [セキュリティ](SECURITY.md) · [MIT ライセンス](LICENSE) · [サードパーティ通知](NOTICE)
