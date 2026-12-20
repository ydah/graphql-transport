# graphql-transport 作業手順書

設計書（2_graphql-transport_設計書.md）の v0.1 を実装し、RubyGems に公開するまでの手順。v0.2 で行う調査（Rails との統合、Puma、負荷試験）の手順も含む。

| 項目 | 内容 |
|---|---|
| 対象 | v0.1 を実装する開発者 |
| 前提の文書 | 2_graphql-transport_設計書.md |
| 使うスパイク | spikes/spike2_subscriptions.rb、spikes/ws/config.ru、spikes/ws/client.mjs |
| 最終更新日 | 2026-12-20 |

## まず覚えること

1. 実装の前に、手順 1 でスパイクを再現し、graphql-ws の公式クライアントが Falcon 上のサーバーにつながることを確かめる
2. 設計書 §8.1 と §8.2 の表の各行に、テストを 1 つずつ書いてから実装する
3. WebSocket への書き込みは、すべて Session の送信キューに積む。ほかのタスクから直接書かない
4. 設計書 §18 の未決事項は、実装の途中で黙って決めない。決めたら設計書を更新する

初回は「準備」から「手順 2」までを通読する。手順 3 以降は、作業している段階の節だけを開けばよい。

## 準備

### 用意するもの

| もの | 版 | 用途 |
|---|---|---|
| Ruby | 3.3（開発）、3.4 と 4.0（CI） | 設計書 §5 の対応範囲 |
| Node | 22 | graphql-ws の公式クライアントで適合テストを動かす |
| Redis | 7 以上 | Redis のブローカー |
| PostgreSQL | 16 | PostgreSQL のブローカー（v0.2） |
| Docker | — | Redis と PostgreSQL をローカルで動かす |

### ローカルのサービスを起動する

リポジトリの直下に compose.yml を置き、`docker compose up -d` で起動する。

```yaml
services:
  redis:
    image: redis:7
    ports: ["6379:6379"]
  postgres:
    image: postgres:16
    environment:
      POSTGRES_PASSWORD: postgres
      POSTGRES_DB: graphql_transport_test
    ports: ["5432:5432"]
```

## 手順 0：Gem の雛形を作る

1. `bundle gem graphql-transport --test=rspec --ci=github --linter=rubocop --mit --changelog --no-coc` を実行する
2. 生成されたモジュール名 `Graphql` を `GraphQL` に直す。対象は lib/graphql/transport.rb、lib/graphql/transport/version.rb、spec/graphql/transport_spec.rb、sig/graphql/transport.rbs（Bundler 4.0.18 は `module Graphql` を生成する）
3. gemspec の次の行を直す

```ruby
spec.required_ruby_version = ">= 3.3"
spec.metadata["allowed_push_host"] = "https://rubygems.org"
spec.metadata["rubygems_mfa_required"] = "true"

spec.add_dependency "graphql", ">= 2.5", "< 3"
spec.add_dependency "async", "~> 2.0"
spec.add_dependency "async-websocket", ">= 0.30"
```

4. Gemfile に開発用の依存を追加する。redis-client と pg は gemspec に入れず、ブローカーを使うときにアプリ側で入れてもらう

```ruby
gem "falcon"
gem "redis-client"
gem "pg"
```

5. ファイルの置き場所を決める

```
lib/graphql/transport.rb
lib/graphql/transport/
  subscriptions.rb          # GraphQL::Subscriptions のサブクラス
  websocket/app.rb          # Rack アプリ（Origin の検査、アップグレード）
  websocket/session.rb      # プロトコルの状態、操作の表
  websocket/outbox.rb       # 送信キューと送信用タスク
  websocket/message.rb      # 受信メッセージの解釈と検証
  broker/{base,memory,redis,postgres}.rb
  hooks.rb
  instrumentation.rb
```

6. `bundle exec rake` を実行し、spec と RuboCop が成功することを確かめる

完了の条件：`bundle exec rake` が成功する。

## 手順 1：スパイクを再現する

設計の中心の流れが、自分の環境でも動くかを確かめる。

1. spikes/ をリポジトリの外に置き、`gem install graphql:2.6.16 falcon async-websocket` を実行する
2. `ruby spikes/spike2_subscriptions.rb` を実行し、`trigger post 1` のあとに alice と bob の 2 件の `next` が出ることを確かめる
3. `NEXT=1 ruby spikes/spike2_subscriptions.rb` を実行し、Execution::Next でも同じ出力になることを確かめる
4. spikes/ws/ で `npm install graphql-ws@6 ws graphql` を実行する
5. `falcon serve --bind http://localhost:9292 --count 1 -c config.ru` を別の端末で起動する
6. `node client.mjs` を実行し、出力を次と比べる

```
query: {"data":{"ping":"pong"}}
subscription next: {"data":{"postUpdated":{"post":{"id":"1","title":"hello","viewer":"alice"}}}}
subscription next: {"data":{"postUpdated":{"post":{"id":"1","title":"again","viewer":"alice"}}}}
subscription complete
validation error: ["Field 'nope' doesn't exist on type 'Query'"]
subscribe before ack: closed with 4401 Unauthorized
no connection_init: closed with 4408 Connection initialisation timeout
duplicate operation id: closed with 4409 Subscriber for dup already exists
second connection_init: closed with 4429 Too many initialisation requests
```

完了の条件：上の 9 行がそのとおりに出る。Falcon のログに `Task may have ended with unhandled exception` が出ないことも見ておく（出るなら、読み取りのループで IOError を捕捉していない）。

## 手順 2：適合テストの土台を作る

スパイクの client.mjs を、CI で毎回動かせる形にする。

1. test/conformance/ を作り、package.json で graphql-ws の版を固定する（`"graphql-ws": "6.5.0"`、`"ws": "^8"`、`"graphql": "^16"`）
2. test/conformance/server/config.ru に、本 Gem を使うテスト用のスキーマとサーバーを書く。スパイクの ws/config.ru のうち、Session と Subscriptions を本 Gem の部品に置き換えたもの
3. test/conformance/cases/ に、設計書 §8.1 と §8.2 の表の行ごとに 1 ファイルずつ、Node のテストを書く。node:test を使う
4. Rake のタスク `conformance` を作る。空いているポートで Falcon を起動し、`node --test test/conformance/cases` を実行し、終わったら Falcon を止める
5. CI に、Node を入れて `bundle exec rake conformance` を動かすジョブを追加する

```yaml
  conformance:
    runs-on: ubuntu-latest
    services:
      redis:
        image: redis:7
        ports: ["6379:6379"]
    steps:
      - uses: actions/checkout@v6
        with:
          persist-credentials: false
      - uses: ruby/setup-ruby@v1
        with:
          ruby-version: "3.4"
          bundler-cache: true
      - uses: actions/setup-node@v4
        with:
          node-version: "22"
      - run: npm ci
        working-directory: test/conformance
      - run: bundle exec rake conformance
```

完了の条件：表の行の数だけテストが並び、まだ実装のないものは失敗する状態で CI が動く。

## 手順 3：実装する

下の順に作る。各行のテスト（手順 2 で書いたもの、または単体テスト）が成功してから次に進む。

| 順 | 作るもの | 完了の条件 |
|---|---|---|
| 1 | Message（受信メッセージの解釈） | JSON でない、型が不明、`subscribe` の payload に `query` がない、上限を超える、の各場合を区別できる |
| 2 | Session の状態 | `connection_init` の前後、二重の `connection_init`、`ack` の前の `subscribe` を、設計書 §8.1 のとおりに扱う |
| 3 | Outbox | 送信キューと送信用タスク。`max_outbox` を超えたら 1013 で切断する |
| 4 | 操作の実行 | クエリ、ミューテーション、購読、検証エラーで、設計書 §8.3 の流れになる |
| 5 | Transport::Subscriptions | スパイクの TransportSubscriptions を移し、`context[:transport]` から Session を取る |
| 6 | Broker::Memory | 1 プロセスで、購読と `trigger` が動く |
| 7 | WebSocket::App | Origin の検査（不一致は HTTP 403）、サブプロトコルの確認（違えば 4406） |
| 8 | フック | `on_connect` の戻り値が context になり、false なら 4403 で切断する |
| 9 | 上限 | 設計書 §9.3 の表の全行 |
| 10 | Broker::Redis | 手順 4 の複数プロセスのテストが成功する |
| 11 | 計測 | 設計書 §12 のイベントが発行される |

### 3.2 Session の状態

1. 状態を `:awaiting_init`、`:acknowledged`、`:closed` の 3 つにする
2. Session の作成時に、`connection_init_timeout` 秒後に状態を見るタスクを起動する。`:awaiting_init` のままなら 4408 で切断する
3. `connection_init` を受け取ったら `on_connect` を呼び、context を受け取ってから `connection_ack` を送り、状態を `:acknowledged` にする
4. 操作の表は `{ 操作の id => 状態 }` の Hash にする。状態は、実行中のクエリなら子タスク、購読なら購読の id

テストでは、本物のソケットの代わりに、メモリ上で送受信する偽のソケットを使う。async の `Async::Queue` を 2 本使えば作れる。

### 3.3 Outbox

1. `push(message)` は、送信キューに積むだけにする。どのタスクから呼んでもよい
2. 送信用タスクは、キューから取り出して JSON にし、`write` と `flush` を呼ぶ
3. キューの長さが `max_outbox` を超えたら、積まずに 1013 で切断する

`write` を Session の外から直接呼ぶと、複数のタスクの書き込みが混ざり、クライアント側でフレームの解釈に失敗する。

### 3.4 操作の実行

1. `subscribe` を受け取ったら、操作の表に登録してから子タスクを起動する（登録を先にしないと、直後に届いた同じ id の `subscribe` を 4409 にできない）
2. 子タスクで `schema.execute` を呼ぶ。context には `transport: { session:, operation_id: }` を入れる
3. 結果の扱いは設計書 §8.3 の 3〜6 に従う
4. 実行中にクライアントから `complete` が届いたら、子タスクを止め、結果を送らない

### 3.5 Transport::Subscriptions

1. スパイクの TransportSubscriptions（spikes/ws/config.ru）をそのまま移す
2. Session の取り出しを `query.context[:transport][:session]` に変える
3. トピックとフィンガープリントの表を、`Hash` から、同じタスクの中でしか触らない前提の構造にする。Falcon ではプロセスごとに 1 スレッドなので、ロックは要らない。スレッドで動くサーバーに対応するときに見直す
4. `delete_subscription` で、このプロセスにトピックの購読者がいなくなったら、ブローカーの購読を外す

### 3.10 Broker::Redis

1. 発行用と受信用で、redis-client の接続を分ける
2. 受信用の接続はバックグラウンドのタスクで持ち、トピックが増えたら `SUBSCRIBE`、減ったら `UNSUBSCRIBE` を送る
3. 接続が切れたら、1 秒から最大 30 秒まで間隔を倍にしながら再接続する
4. 再接続できたら、購読中のチャンネルをまとめて `SUBSCRIBE` し直す
5. チャンネル名に `graphql-transport:event:` を前置する

## 手順 4：複数プロセスのテストを作る

イベントが、別のプロセスにある接続にも届くことを確かめる。

1. テスト用のスキーマに、応答したプロセスの番号を返すフィールド `serverPid` を追加する（`Process.pid` を返す）
2. Redis のブローカーを使う設定で、Falcon を `--count 2` で起動する
3. Node のテストで接続を開き、`{ serverPid }` を実行して番号を記録する。異なる番号が 2 つそろうまで接続を増やす（最大 20 本）
4. すべての接続で同じトピックを購読する
5. Falcon とは別の Ruby のプロセスから `AppSchema.subscriptions.trigger(...)` を呼ぶ（Sidekiq のジョブから発行する場面の代わり）
6. すべての接続に `next` が 1 件ずつ届くことを確かめる

完了の条件：2 つのプロセスにまたがる接続のすべてに、イベントが 1 件ずつ届く。

## 手順 5：Rails の中で動かす（v0.2 の前に）

設計書の【要確認】のうち、Rails との統合に関わるものを確かめる。

1. `rails new transport_demo --skip-action-cable --skip-hotwire` で、確認用のアプリを作る
2. `bundle add falcon graphql` を実行し、本 Gem を `path:` で追加する
3. config/application.rb に `config.active_support.isolation_level = :fiber` を書く
4. config/routes.rb に `mount GRAPHQL_WS, at: "/graphql/ws"` を書く
5. `bundle exec falcon serve --bind http://localhost:3000` で起動する
6. 手順 2 の適合テストを、このアプリに向けて実行する
7. 購読の更新で ActiveRecord を読み、`trigger` から結果が届くことを確かめる
8. Falcon に SIGTERM を送り、クライアントが受け取る close コードを記録する（設計書 §12 の 1001 の確認）

結果を設計書 §11、§12、§13 に反映し、【要確認】を外すか、分かった制約を書く。

## 手順 6：Puma での動作を調べる（v0.2）

1. 手順 5 のアプリのサーバーを Puma（8.x）に替える
2. async-websocket の Rack アダプタで、アップグレードが成功するかを確かめる
3. 成功したら、接続を 50 本開いた状態で、Puma のスレッドがいくつ使われているかを数える
4. 結果を設計書 §17 と §18（Puma への対応）に書く

## 手順 7：負荷試験（v0.2）

1. 1 プロセスの Falcon に、待機中の接続を 5,000 本開き、プロセスの RSS を測る
2. 100 件の購読に毎秒 10 件のイベントを 5 分間送り、`trigger` からクライアントが受け取るまでの時間の中央値と 99 パーセンタイルを測る
3. 同じ試験を、`broadcast: true` の購読と、そうでない購読の両方で行う
4. 結果を docs/load-test.md に、マシンの性能と各 Gem の版とあわせて残す

## 手順 8：リリースする

1. README に、使い方（設計書 §6.1）、対応する版の表、v0.1 の制約（Falcon が前提、SSE は未対応、配信は最大 1 回）を書く
2. CHANGELOG.md に変更点を書く
3. lib/graphql/transport/version.rb の版を `0.1.0` にする
4. RubyGems.org で、GitHub Actions からの公開（Trusted Publishing）を設定する
5. .github/workflows/release.yml を作る

```yaml
name: Release
on: workflow_dispatch
jobs:
  push:
    runs-on: ubuntu-latest
    permissions:
      contents: write # rake release がタグを push するため
      id-token: write # Trusted Publishing に必要
    steps:
      - uses: actions/checkout@v6
      - uses: ruby/setup-ruby@v1
        with:
          ruby-version: ruby
          bundler-cache: true
      - uses: rubygems/release-gem@v1
```

6. Actions の画面から Release を実行し、`gem install graphql-transport -v 0.1.0` で入ることを確かめる

release.yml の推奨設定は変わることがあるので、作る時点の rubygems/release-gem の README と照らし合わせる【要確認】。

## 困ったとき

| 症状 | 直し方 |
|---|---|
| クライアントが 4406 で切断される | クライアントが `graphql-transport-ws` 以外のサブプロトコルで接続している。Apollo の古い WebSocketLink（subscriptions-transport-ws）は対象外。GraphQLWsLink と graphql-ws のクライアントを使う |
| Falcon のログに `IOError: closed stream` が出る | サーバーから切断したあとも、読み取りのループが続いている。読み取りのループで IOError を捕捉し、切断として扱う |
| 購読を始めた直後に、空の `next` が届く | 初回の結果の `data` が空なら送らない（設計書 §8.3 の 5） |
| Execution::Next で `undefined method ... for an instance of Hash` | Hash を返すフィールドに `hash_key:` を付ける。Execution::Next の暗黙の解決は、Hash のキーを見ない |
| 別のプロセスの接続にイベントが届かない | Memory のブローカーのまま、Falcon を複数プロセスで動かしている。Redis のブローカーに替える |
| クライアントが 4401 で切断される | クライアントが `connection_ack` を待たずに `subscribe` を送っている。独自のクライアントを使っていないかを確かめる |
| 開発中、デバッガで止めていると 4408 で切断される | `connection_init_timeout` を開発環境だけ長くする |
| クライアントがフレームの解釈に失敗する | Session の送信キューに積まずに、WebSocket に直接書いている箇所がある |
| Rails で `ActiveRecord::ConnectionTimeoutError` | ファイバーの数に対して接続プールが足りない。`isolation_level = :fiber` と `pool` の値を確かめる |
| Redis の再起動のあと、イベントが届かなくなった | 再接続のあとに、購読中のチャンネルを `SUBSCRIBE` し直していない（手順 3 の 3.10 の 4） |
| アップグレード要求が HTTP 403 になる | Origin が `allowed_origins` にない。開発環境では `http://localhost:3000` などを加える |

## 記録の残し方

| 記録 | 置き場所 |
|---|---|
| 未決事項の決定 | 設計書 §18 |
| Rails と Puma の調査結果 | 設計書 §11〜§13、§17 |
| 負荷試験の結果 | docs/load-test.md |
| 対応する版の表 | README |
