# graphql-transport 設計書

graphql-ruby のスキーマを、graphql-ws の公式クライアントや Apollo Client からそのまま購読できるようにする Gem を作る。WebSocket の graphql-transport-ws プロトコルは、純 Ruby で実装する。購読の管理には、graphql-ruby の GraphQL::Subscriptions を拡張して使う。複数プロセスへのイベントの配信は Redis か PostgreSQL を経由する。v0.1 は Falcon 上の WebSocket に絞り、GraphQL over SSE は v0.3 で加える。

| 項目 | 内容 |
|---|---|
| 版 | 0.1（ドラフト） |
| 作成日 | 2026-12-20 |
| 状態 | v0.1 を実装済み（2026-12-20）。§18 のうち v0.1 の前に決める項目は決定済み。v0.2 の調査（作業手順書の手順 5〜7）の結果を §11〜§13、§17、§18 と docs/load-test.md に記録した。v0.2 の機能（Puma を除く）と、SSE の distinct connections mode を実装済み（2026-12-23、未リリース） |
| 想定読者 | この Gem を実装・レビューする開発者 |
| 関連文書 | 2_graphql-transport_作業手順書.md、spikes/spike2_subscriptions.rb、spikes/ws/ |

## 1. 本書の提案

| 論点 | 本書の提案 | 根拠 |
|---|---|---|
| 対応するプロトコル | graphql-transport-ws（v0.1）、GraphQL over SSE（v0.3） | どちらも参照実装と仕様が公開されている（§4） |
| 購読の管理 | GraphQL::Subscriptions のサブクラスで、購読をプロセスのメモリに持つ | graphql-ruby 標準の ActionCableSubscriptions と同じ持ち方で、スパイクで動いた（§3） |
| プロセス間の配信 | ブローカー（Memory、Redis、PostgreSQL）にイベントを発行し、各プロセスが自分の接続の分だけ再実行する | `execute_all` がイベントを 1 回発行し、受け取ったプロセスが `execute_update` を呼ぶ構造になっている（§7） |
| サーバー | v0.1 は Falcon と async-websocket | Falcon は rack.hijack に対応し、async-websocket の Rack アダプタで WebSocket を受けられる[10]。スパイクで公式クライアントとの接続を確かめた |
| 認証 | `connection_init` の payload と、アップグレード要求のヘッダーや Cookie を `on_connect` フックに渡す | 拒否するときは、プロトコルが勧める 4403 で切断する（§9） |

## 2. 背景：OSS の graphql-ruby だけでは、graphql-ws のクライアントがつながらない

graphql-ruby の OSS 版が標準で持つ購読の実装は ActionCableSubscriptions で、Action Cable のプロトコルを使う。一方、Apollo Client の GraphQLWsLink や、urql と組み合わせて使う graphql-ws のクライアントは、graphql-transport-ws プロトコルを話す。このため、そのままではつながらない。

AnyCable は、Apollo の GraphQL プロトコルと、GraphQL Ruby が使う Action Cable のプロトコルを変換できる[8]。AnyCable Pro では、サーバーが graphql-ws プロトコルを直接話すので、クライアントに AnyCable 専用のコードは要らない[9]。ただし AnyCable Pro は有償で、Go で書かれた別のサーバーを動かす構成になる。Ruby のプロセスだけで graphql-transport-ws を話す OSS の実装は、調べた範囲では見つからなかった。

## 3. スパイクで確かめたこと

2026-12-20 に、次の構成で動かした。コードは spikes/spike2_subscriptions.rb と spikes/ws/ にある。

| 項目 | 版 |
|---|---|
| Ruby | 3.3.6 |
| graphql | 2.6.16 |
| falcon | 0.57.0 |
| async-websocket | 0.30.2 |
| クライアント | graphql-ws 6.5.0（Node 22、ws 8.23.4） |

GraphQL::Subscriptions のサブクラスだけを使う検証（spike2_subscriptions.rb）では、次のことが分かった。

- 購読の初回の実行結果は `{"data"=>{}}` だった。サーバーはこのとき `next` を送らない
- イベントのトピックは `:postUpdated:id:1` の形で、引数ごとに分かれた。`id: "2"` のイベントは、`id: "1"` の購読者に届かなかった
- `broadcast: true` を指定しない購読では、同じトピックでも購読者ごとに結果が作られた。購読者ごとの `context` が結果に反映された（`viewerNote` が `seen by alice` と `seen by bob` に分かれた）
- 購読クラスで `unsubscribe` を呼ぶと、最後の結果が届いたあとに `complete` を送れた
- クライアントの `complete` に当たる `delete_subscription` で、トピックの購読も外れた
- Execution::Next を既定にしても同じ流れで動いた。ただし、購読の結果を Hash で返すフィールドには `hash_key:` が必要だった。Execution::Next は暗黙の解決で `public_send` だけを使い、Hash のキーを見ないためである[3]

Falcon 上の最小サーバー（ws/config.ru）に、graphql-ws の公式クライアント（ws/client.mjs）からつないだ結果は次のとおり。

| 操作 | 結果 |
|---|---|
| `{ ping }` を WebSocket で実行 | `next` に `{"data":{"ping":"pong"}}`、続いて `complete` |
| `postUpdated(id: "1")` を購読し、id 1、2、1 の順にイベントを発行 | id 1 の 2 件だけが `next` で届いた。`connectionParams` の `user` が `context` に入った |
| 存在しないフィールドを指定 | `error` メッセージで、検証エラーが届いた |
| `connection_ack` の前に `subscribe` | 4401 Unauthorized で切断 |
| `connection_init` を送らない | 1 秒後（スパイクの設定値）に 4408 で切断 |
| 同じ id で 2 回 `subscribe` | 4409 Subscriber for dup already exists で切断 |
| `connection_init` を 2 回送る | 4429 Too many initialisation requests で切断 |

サーバー側から切断した直後、読み取りのループで IOError（closed stream）が出た。捕捉する例外にこれを加え、切断として扱うようにして解消した（§8.4）。

### 3.1 実装の前の再現（2026-12-20）

作業手順書の手順 1 を、Ruby 4.0.10、async 2.46.0、falcon 0.57.0、async-websocket 0.30.2、Node 24.14.1、graphql-ws 6.5.0、ws 8.23.3 で再現した。spike2_subscriptions.rb は Execution::Next の有無で同じ出力になり、client.mjs は手順書の 9 行をそのまま出した。ws が 8.23.4 でないのは、npm の取得に使った safe-chain が公開から日の浅い版を除外したためである。

Falcon のログには `Task may have ended with unhandled exception` が 1 件出た。スパイクの送信用タスクが、ソケットを閉じたときに IOError（stream closed in another thread）で終わったものである。本実装では送信用タスク（Outbox）でも §8.4 の例外を切断として扱い、適合テストの実行中にこの警告は出ていない。

## 4. 目標と対象外

v0.1 の目標は次のとおり。

- graphql-transport-ws プロトコル[1]のメッセージと close コードをすべて実装し、graphql-ws の公式クライアントで、接続・購読・エラーの各場面が動くことを確かめる
- 購読に加えて、クエリとミューテーションも WebSocket で実行できる（プロトコルが認めている[1]）
- 複数プロセスにまたがって、イベントを配信できる（Redis のブローカー）
- 接続の認証、Origin の検査、各種の上限を設定できる
- graphql-ruby の購読の書き方（`GraphQL::Schema::Subscription`、`trigger`、`broadcast: true`）をそのまま使える

v0.1 では次を扱わない。

- GraphQL over SSE（v0.3）、GraphQL over HTTP のエンドポイント（v0.4、任意）。どちらも 2026-12-23 に実装した（§14）
- 古い subscriptions-transport-ws プロトコル（サブプロトコル名 `graphql-ws`）
- @defer と @stream。graphql-ruby では GraphQL-Pro の機能である[12]
- 切断中に発生したイベントの再送。ブローカーの配信は「最大 1 回」とする
- Puma での動作保証。v0.1 の後で対応した（§17）

## 5. 前提とする版

| 対象 | 版 | 理由 |
|---|---|---|
| Ruby | 3.3 以上（CI は 3.3、3.4、4.0） | 案1と同じ方針 |
| graphql | 2.5 以上 3 未満 | 使う API（`write_subscription`、`execute_update`、`Subscriptions::Serialize`、`Event#fingerprint`）は 2.x で安定している |
| falcon | 0.5x | v0.1 の動作環境。WebSocket は async-websocket で受ける[11] |
| async / async-websocket | 2.x / 0.30 以上 | WebSocket の受け付けと、接続ごとのタスク |
| redis-client | 0.2x 以上（Redis のブローカーを使うときだけ） | Pub/Sub の受信に専用の接続を使う |
| pg | 1.x（PostgreSQL のブローカーを使うときだけ） | LISTEN / NOTIFY |

Rails は必須にしない。Rails の中で使うときは `mount` で Rack アプリとしてつなぐ（§13）。

## 6. 構成

```mermaid
flowchart LR
  Client["graphql-ws クライアント"] <-->|graphql-transport-ws| App["WebSocket::App<br/>Origin 検査・アップグレード"]
  App --> Session["Session<br/>プロトコルの状態・送信キュー"]
  Session -->|schema.execute| Schema["AppSchema"]
  Schema --> Subs["Transport::Subscriptions<br/>トピックごとの購読の表"]
  Trigger["trigger(...)<br/>ジョブ・コントローラー"] --> Subs
  Subs <-->|publish / subscribe| Broker["Broker<br/>Memory / Redis / PostgreSQL"]
  Subs -->|deliver| Session
```

| コンポーネント | 役割 |
|---|---|
| `WebSocket::App` | Rack アプリ。Origin を検査し、サブプロトコル `graphql-transport-ws` で WebSocket にアップグレードして Session を作る |
| `WebSocket::Connection` | async-websocket の接続に、受信中のメッセージの大きさの上限と、送信の詰まりの検知を加えたもの（§8.4、§9.3） |
| `Session` | 1 本の接続。プロトコルの状態、操作の表、送信キューと送信用タスク、期限を持つ |
| `SSE::App` / `SSE::Stream` | SSE のエンドポイントと、1 つの操作の結果を流す応答の本文（§14） |
| `Execution` | 1 つの操作を実行し、応答の Hash を返す。WebSocket と SSE が共有する |
| `Shutdown` | サーバーの停止を、開いている接続に知らせる（§12） |
| `Transport::Subscriptions` | `GraphQL::Subscriptions` のサブクラス。購読をトピックとフィンガープリントごとに持ち、ブローカーとつなぐ |
| `Broker::Memory` / `Redis` / `PostgreSQL` | プロセス間でイベントを配る |
| `Hooks` | `on_connect`、`on_operation`、`on_complete`、`on_disconnect`。v0.1 は `on_connect` だけを実装した。残りの 3 つは、戻り値で操作を拒めるかなどの意味が決まっていないため見送り、観測の用途は §12 のイベントで代える |
| `Sink` | 結果の送り先。`deliver(operation_id, payload_json)`、`bind_subscription`、`unbind_subscription` に応えるオブジェクトで、WebSocket の Session と `SSE::Stream` が実装する。型（モジュール）は作らず、`Transport::Subscriptions` のコメントに約束を書いた |

### 6.1 アプリ側の書き方

```ruby
class AppSchema < GraphQL::Schema
  query Types::QueryType
  subscription Types::SubscriptionType
  use GraphQL::Transport::Subscriptions,
    broker: GraphQL::Transport::Broker::Redis.new(url: ENV.fetch("REDIS_URL"))
end

GRAPHQL_WS = GraphQL::Transport::WebSocket::App.new(
  schema: AppSchema,
  allowed_origins: ["https://app.example.com"],
  connection_init_timeout: 3,
  on_connect: ->(payload, request) {
    user = User.find_by_api_token(payload&.dig("token"))
    user ? { current_user: user } : false # false なら 4403 で切断する
  },
)
```

`config.ru` では `map("/graphql/ws") { run GRAPHQL_WS }`、Rails では `mount GRAPHQL_WS, at: "/graphql/ws"` でつなぐ。イベントの発行は graphql-ruby の書き方のままでよい。

```ruby
AppSchema.subscriptions.trigger(:post_updated, { id: post.id }, post)
```

## 7. 購読とイベントの流れ

### 7.1 購読を始める

```mermaid
sequenceDiagram
  participant C as クライアント
  participant S as Session
  participant G as AppSchema / Transport::Subscriptions
  participant B as Broker
  C->>S: connection_init {payload}
  S->>S: on_connect(payload, request)
  S-->>C: connection_ack
  C->>S: subscribe {id: "1", payload: {query, variables}}
  S->>G: schema.execute(query, context: {transport: {session, operation_id: "1"}})
  G->>G: write_subscription(query, events)
  G->>B: subscribe("graphql-transport:event:" + schema + ":" + topic)（このプロセスで初めてのトピックのとき）
  G-->>S: 初回の結果 {"data"=>{}}
  Note over S: data が空なので next は送らない
```

`write_subscription` は、`query.context` から Session と操作の id を取り出し、購読の id（`query.context[:subscription_id]`）を Session の操作の表に結び付ける。トピックとフィンガープリントごとの購読の表は、プロセスのメモリに持つ。graphql-ruby 標準の ActionCableSubscriptions も、購読のクエリを Action Cable のフロントエンドのメモリに持つ。そのうえで、トピックごとのストリームを購読する（subscriptions/action_cable_subscriptions.rb[7]）。本 Gem はこの構造を、Action Cable の代わりにブローカーで実現する。

### 7.2 イベントを配る

```mermaid
sequenceDiagram
  participant J as ジョブ・コントローラー
  participant G1 as 発行したプロセスの Transport::Subscriptions
  participant B as Broker
  participant G2 as 各プロセスの Transport::Subscriptions
  participant S as Session
  participant C as クライアント
  J->>G1: trigger(:post_updated, {id: 1}, post)
  G1->>B: publish(topic, Serialize.dump(post))
  B->>G2: 購読しているプロセスすべてに届く
  G2->>G2: Serialize.load、フィンガープリントごとに execute_update を 1 回
  G2->>S: deliver(operation_id, JSON)
  S-->>C: next {id, payload}
```

`trigger` は、どのプロセスから呼んでもよい。WebSocket の接続を持たない Sidekiq のプロセスでも、スキーマが読み込まれていれば `execute_all` がブローカーに発行するだけで終わる。

オブジェクトの直列化には `GraphQL::Subscriptions::Serialize` を使う。ActiveRecord のレコードは GlobalID の文字列になり、受け取った各プロセスで読み直される[13]。プロセスが 4 つなら、1 件のイベントで最大 4 回の読み直しが起きる。

フィンガープリントの扱いは graphql-ruby に従う。購読が `broadcast: true` なら、フィンガープリントは「トピックとクエリのフィンガープリント」で、同じクエリの購読者は 1 回の実行結果を共有する。そうでなければ購読ごとに一意な値になり、購読者ごとに実行する（subscriptions/event.rb の `fingerprint`）。購読者が多いトピックでは、`broadcast: true` にできるかを利用者に検討してもらう。README にその旨を書く。購読者ごとの実行は、5 ms（`TIME_SLICE`）を超えるたびにほかのタスクへ実行を譲る。譲らないと、全員分の実行が終わるまで結果が送信されず、同じプロセスのほかのクライアントも待つ（docs/load-test.md）。graphql-ruby は、`use` に `broadcast: true` を渡したときだけ BroadcastAnalyzer を組み込む（subscriptions.rb の `initialize`）。フィールドに `broadcastable: true` を付けただけでは実行は共有されない（実装時に spec で確認）。

`concurrency:` を指定すると、1 件のイベントの中で、その数まで購読者ごとの実行を並行させる。データベースなどを待つ時間が人数分だけ積み上がらない。全員分が終わるまで次のイベントに進まないので、順序は変わらない。1 人 5 ms 待つ購読者が 100 人のとき、AsyncDataloader では、最後の人に届くまでの時間が 0.8〜1.2 秒から 0.14〜0.16 秒になった（`concurrency: 10`、3 回ずつの測定）。AsyncDataloader には graphql 2.6.5 以降が必要になる。それより前の版では、Source が待つと、購読でもふつうのクエリでもリアクターの中で止まった（2.5.0、2.5.21、2.6.0、2.6.3 で確認）。既定は 1 にする。`GraphQL::Dataloader` のファイバーはスレッドごと止まるので効果がなく、接続プールの空きを待つと、接続を返すはずのファイバーも止めてしまうためである。

`shared_dataloader: true` を指定すると、1 件のイベントの中で、購読者ごとの実行が同じ dataloader を使う。同じレコードを人数分読み直さずに済む。2 ms の読み込みが 1 回ある購読者 100 人では、読み込みが 100 回から 1 回に、1 件の配信が約 280 ms から 16 ms になった（1 回の測定）。dataloader は同時に 2 つの実行には使えないので、`concurrency:` と併用すると、並行する数まで dataloader を作り、空いたものを使い回す。例外で終わった実行の dataloader には、その実行の仕事が残っている可能性があるため捨てる。イベントが変われば新しく作るので、古い値は残らない。既定は無効にする。閲覧者を引数で受け取らない Source（`Current.user` を参照するものなど）があると、ほかの購読者のデータを返してしまうためである。

実行結果を共有する購読者には、JSON への変換も 1 回で済ませ、同じ文字列を配る。1,000 人の購読者に約 13 KB の結果を配る試験（交互に 5 回ずつ、30 件の中央値）では、1 件の配信が 64〜236 ms から 22〜111 ms になった。約 2 KB の結果では差が出なかった。トピックごとの購読の表は、イベントをキーにした Hash（`compare_by_identity`）で持つ。配列では 1 件の削除に購読者の数に比例した時間がかかり、5,000 人が抜けるのに合計 654 ms かかっていた（Hash では 0.3 ms）。

ブローカーの `subscribe` は途中でファイバーを切り替えることがあり、その間に購読が終わることがある。そのため、イベントを表に入れてからブローカーを購読する。

### 7.3 購読を終える

| きっかけ | 本 Gem の動き |
|---|---|
| クライアントが `complete` を送った | `delete_subscription` を呼び、操作の表から外す。トピックの購読者がこのプロセスにいなくなれば、ブローカーの購読も外す |
| 購読クラスで `unsubscribe` が呼ばれた | `deliver` で最後の結果を `next` で送り、続けて `complete` を送る。値なしの `unsubscribe` では、`execute_update` が `delete_subscription` を呼んで nil を返すため、`next` は送らない。どちらの場合も `delete_subscription` が Session に知らせ、Session がその操作をまだ持っていれば `complete` を送る。クライアントの `complete` では先に操作を表から外すので、`complete` は送り返さない |
| 接続が切れた | Session の後処理で、その接続の購読をすべて `delete_subscription` する |

## 8. プロトコルの実装

### 8.1 メッセージごとの動き

| 受信したメッセージ | 条件 | 動き |
|---|---|---|
| `connection_init` | 1 回目 | `on_connect` を呼ぶ。context を返せば `connection_ack`、false か nil なら 4403 で切断 |
| `connection_init` | 2 回目以降 | 4429 で切断[1] |
| `ping` | — | `pong` を返す[1] |
| `pong` | — | 何もしない（最後に受信した時刻だけ更新する） |
| `subscribe` | `connection_ack` の前 | 4401 で切断[1] |
| `subscribe` | 同じ id の操作が実行中 | 4409 で切断[1] |
| `subscribe` | payload に `query` の文字列がない | 4400 で切断 |
| `subscribe` | それ以外 | 操作ごとの子タスクで実行する（§8.3） |
| `complete` | 実行中の id | クエリなら子タスクを止め、購読なら `delete_subscription` |
| `complete` | 知らない id | 無視する。完了済みの操作へのメッセージは、行き違いで届くことがあるため[1] |
| 型が不明、JSON として読めない、バイナリのフレーム | — | 4400 で切断 |

### 8.2 close コード

| コード | 使う場面 | 定義 | graphql-ws 6.5.0 のクライアントの再接続 |
|---|---|---|---|
| 4400 | 不正なメッセージ、上限を超えたメッセージ | プロトコル[1] | しない |
| 4401 | `connection_ack` の前の `subscribe` | プロトコル[1] | しない |
| 4403 | 認証の失敗、`on_revalidate` による権限の取り消し（§9.1） | プロトコル（推奨）[1] | する |
| 4406 | サブプロトコルが `graphql-transport-ws` でない | graphql-ws ライブラリの定義[2] | しない |
| 4408（理由 `Pong timeout`） | `pong_timeout` の間に `pong` が来ない、または送信が進まない（§8.5） | 本 Gem の決定。プロトコルに定義はない | する |
| 4408 | 期限内に `connection_init` が来ない | プロトコル[1] | する |
| 4409 | 同じ id の操作が実行中 | プロトコル[1] | しない |
| 4429 | `connection_init` が 2 回以上 | プロトコル[1] | しない |
| 4500 | サーバー内部のエラー | graphql-ws ライブラリの定義[2] | しない |
| 1001 | サーバーの停止（§12） | WebSocket の標準 | する |
| 1013 | 送信キューがあふれた | WebSocket の標準 | する |

再接続の列は、graphql-ws 6.5.0 のクライアント（dist/client.js の `shouldRetryConnectOrThrow` と `isFatalInternalCloseCode`）を読んで確かめた。再接続しないのは、次の close コードである。

- 4500、4005、4400、4004、4401、4406、4409、4429
- 1000〜1999 のうち、1000、1001、1005、1006、1012、1013、1014 を除くもの

4406 を受け取れるのは、サブプロトコルを 1 つも要求しなかったクライアントだけである。別のサブプロトコル（古い `graphql-ws` など）を要求したクライアントは、サーバーがどれも選ばないため、ハンドシェイクの時点で自分から接続を失敗にする（RFC 6455 §4.1。ws 8.23.3 では `Server sent no subprotocol`）。適合テストはこの両方を確かめている。

### 8.3 操作の実行

1. `context` を作る。`on_connect` が返した context に、`transport: { session:, operation_id: }` を加える
2. `schema.execute(query, variables:, operation_name:, context:)` を、操作ごとの子タスクで呼ぶ。読み取りのループと切り離すので、長いクエリの実行中でも `ping` や `complete` を受け取れる
3. 結果に `errors` があり `data` のキーがなければ、検証のエラーとして `error` メッセージを送り、操作を表から外す
4. 購読でなければ、`next` で結果を送り、続けて `complete` を送る
5. 購読で、`write_subscription` が購読の id を結び付けていれば、操作を表に残す。初回の結果の `data` が空でなければ（購読クラスの `subscribe` が初回の値を返したとき）、`next` で送る
6. 購読の登録の前にエラーになったとき（`subscribe` の中での認可の失敗など）は、`next` でエラーを含む結果を送り、`complete` を送る

### 8.4 送信と切断

送信は、Session ごとの送信キューと、それを読み出す 1 本の送信用タスクにまとめる。`deliver` はイベントを受け取ったタスクから呼ばれ、ほかの操作の子タスクも同時に送信しうる。送信を 1 本のタスクに集めて、フレームが混ざらないようにする。

送信キューの長さが `max_outbox`（既定 1,000 件）を超えたら、1013（Try Again Later）で切断する。受信の遅いクライアントのためにサーバーのメモリが増え続けるのを防ぐためで、graphql-ws のクライアントは 1013 なら再接続する。

v0.1 の `max_outbox` は、読み取りを止めたクライアントには効いていなかった。Falcon 0.57.0 は応答の本文を包むため（`Falcon::Body::RequestFinished`）、WebSocket の書き込みは上限のない `Protocol::HTTP::Body::Writable` のキューに入り、別のファイバーがソケットに流す。書き込みはすぐに終わるので、送信キューは空のまま、Falcon 側のキューが増え続ける。`max_outbox: 50` で 100 KB のイベントを 1,500 件送っても切断されず、RSS は 124 MB まで増えた。いまは、送信用タスクが書き込みのたびに、このキューが空になるのを待つ（`Connection#drain`）。キューには空になったことを知らせる手段がないため、10 ms ごとに調べる。待つのは送信が詰まったときだけである。

残る制約として、相手がまったく読まないまま接続を保つと、Session が終わったあとも Falcon の接続のファイバーがソケットへの書き込みで止まり、TCP の接続が残る。本 Gem からは閉じられない。購読と送信キューは解放される。

圧縮（permessage-deflate）は交渉しない。zlib の状態が接続あたり約 150 KB を占めるうえ、小さな圧縮メッセージが `max_message_bytes` を大きく超えて膨らむためである。

サーバーから切断した直後は、読み取りのループが IOError を受け取ることがある（スパイクで確認）。IOError、EOFError、`Protocol::WebSocket::ClosedError`、`Errno::ECONNRESET`、`Errno::EPIPE` は、いずれも切断として扱い、後処理に進む。送信用タスクでも同じ例外を切断として扱う。

サーバーから閉じるときは、送信キューに残ったメッセージを捨てて close フレームを送り、そのあともクライアントの close フレームが届くまで読み取りを続ける（受け取ったメッセージは処理しない）。3 秒（`Session::CLOSE_TIMEOUT`）待っても届かなければ、ソケットを閉じる。close フレームを送った直後に TCP を閉じると、未読の受信データがあるときにカーネルが RST を送り、クライアントは close フレームを読む前に接続を失って 1006 になる。Rails にマウントした構成の適合テストで、`subscribe` と `connection_init` を続けて送る 4401 の場合に 15 回中 8 回起きた。読み取りを続ける形にしてからは、20 回続けて成功した。

### 8.5 期限と死活監視

| 設定 | 既定 | 内容 |
|---|---|---|
| `connection_init_timeout` | 3 秒 | graphql-ws のサーバーの既定（`connectionInitWaitTimeout = 3e3`）に合わせる |
| `keepalive` | 25 秒 | 間隔ごとにサーバーから `ping` を送る。リバースプロキシが無通信の接続を切るのを防ぐ。0 で無効 |
| `pong_timeout` | 10 秒 | `ping` のあと、この時間 `pong` が来なければ切断する。0 で無効 |

`keepalive` と `pong_timeout` は v0.1 で実装した（§16 では v0.2 としていた）。`ping` はプロトコルのメッセージで送り、`connection_ack` のあとから始める。graphql-ws のクライアントは `ping` に自動で `pong` を返す。`pong` が来ないときは 4408（理由 `Pong timeout`）で閉じる。graphql-ws のクライアントは 4408 なら再接続するので、応答しないまま残っている接続を作り直させられる。

期限はどれも送信用タスクが見る。次の期限まで送信キューを待ち、時刻が来たものを処理する。期限ごとのタスクをなくしたことで、接続あたりのメモリが約 85 KB 減った（docs/load-test.md）。1 回の書き込みが `keepalive` + `pong_timeout` の間に終わらないときも、4408 で閉じる。その間 `ping` に答えられなかった相手だからである。`on_connect` の実行中は、`connection_init` をすでに受け取っているので、初期化の期限を適用しない。

## 9. 認証と防御

### 9.1 接続の認証

`on_connect(payload, request)` に、`connection_init` の payload と、アップグレード要求（ヘッダー、Cookie、IP アドレス）を包んだ `request` を渡す。戻り値の Hash は、その接続で実行する操作すべての context の土台になる。false か nil を返したら、4403 Forbidden で切断する。プロトコルは、接続を拒むときに 4403 を使うことを勧めている[1]。

Rails のセッション Cookie で認証したい場合は、`request` から `ActionDispatch::Request` を作り、暗号化された Cookie を読む。この方法は v0.1 の README に例として載せる。

長く続く接続では、接続の後に権限が取り消されることがある。`revalidate_every:`（既定は無効）を設定すると、間隔ごとに `on_revalidate(context)` を呼び、false か nil なら 4403 で切断する。`on_revalidate` は別のタスクで呼ぶので、遅くてもほかのメッセージを止めない。前の呼び出しが終わっていなければ、その回は飛ばす。例外が出たら 4500 で切断する。

### 9.2 Origin の検査

WebSocket のアップグレード要求には、ブラウザが Cookie を付けて送る。別のサイトのページから接続を受け付けると、利用者の Cookie で購読されてしまう（Cross-Site WebSocket Hijacking）。`allowed_origins` に一致しない Origin のアップグレード要求は、WebSocket にせず HTTP 403 で返す。Cookie を使わず、トークンだけで認証する構成では、`allowed_origins: :any` も選べる。

### 9.3 上限

| 設定 | 既定 | 超えたとき |
|---|---|---|
| `max_operations_per_connection` | 100 | 新しい `subscribe` に `error` を返す |
| `allowed_operations` | `%i[query mutation subscription]` | ほかの種類の操作に `error` を返す（§18） |
| `max_message_bytes` | 64 KiB | 4400 で切断。フレームの長さを読んだ時点で調べるので、超えたメッセージはメモリに溜めずに読み捨てる。分割されたメッセージは合計で数える |
| `max_outbox` | 1,000 件 | 1013 で切断（§8.4） |
| 実行の重さ | スキーマの `max_complexity` と `max_depth` | graphql-ruby がエラーを返す |
| 検証の重さ | スキーマの `validate_max_errors` と `max_query_string_tokens`（graphql-ruby の既定は上限なし） | graphql-ruby がエラーを返す |

検証の重さは、2026-12-25 に 64 KB のクエリ 11 種類で測った。上限がないと最大で 319 ms かかり、応答は 6 MB になった（存在しないフィールドを繰り返すクエリ）。README の値を設定すると、どれも 4 ms 以下だった。応答を読まない WebSocket の接続 1 本にこのクエリを送らせ続けると、プロセスは 141 MB 増えて止まった。`validate_max_errors` だけを設定すると 36 MB、両方なら 20 MB だった。gem の側では上限を強制しない。スキーマはほかの経路でも使われるので、gem が黙って設定を変えると、利用者が原因に気づけないためである。

ログには、既定でクエリの本文と変数を出さない。変数に個人情報が入ることがあるためである。

## 10. ブローカー

### 10.1 インターフェース

```ruby
module GraphQL::Transport::Broker
  class Base
    def publish(channel, payload) = raise NotImplementedError # payload は String
    def subscribe(channel, &handler) = raise NotImplementedError
    def unsubscribe(channel) = raise NotImplementedError
    def close = nil
  end
end
```

チャンネル名は `graphql-transport:event:<スキーマ名>:<トピック>` とする。受信したメッセージの順序は、チャンネルごとにブローカーの順序に従う。

### 10.2 実装ごとの違い

| ブローカー | 向く構成 | 配信の保証 | 注意 |
|---|---|---|---|
| Memory | 1 プロセス（開発、テスト） | プロセス内で確実 | Falcon を `--count 1` で動かすときだけ使える |
| Redis | 複数プロセス、複数ホスト | 最大 1 回 | Pub/Sub の受信には専用の接続を使う。切断中のイベントは失われる |
| PostgreSQL | Redis を置きたくない構成 | 最大 1 回 | LISTEN / NOTIFY を使う。NOTIFY の payload は既定の設定で 8,000 バイト未満に制限される。PgBouncer の transaction pooling の向こうでは LISTEN が使えない |

Redis のブローカーは、受信用の接続をバックグラウンドのタスクで持ち、`SUBSCRIBE` と `UNSUBSCRIBE` をトピックの増減に合わせて送る。接続が切れたら、間隔を延ばしながら再接続し、再接続のあとに購読中のチャンネルをまとめて `SUBSCRIBE` し直す。受信のタスクと再接続は、PostgreSQL のブローカーと共有する（`Broker::Remote`）。

PostgreSQL のブローカーは、チャンネル名の長さの制限があるため、チャンネルを 1 つ（`graphql_transport`）にし、トピックは payload の中に入れて各プロセスで振り分ける。payload は `<トピックのバイト数>:<トピック><イベント>` とし、7,999 バイトを超えたら `PayloadTooLarge` を上げる。発行にはブローカー専用の接続を使うので、アプリのトランザクションの中で `trigger` しても、コミットを待たずに届く。フォークした子プロセスは、親の接続を使わずに作り直す。大きな payload はテーブルに保存してキーだけを NOTIFY で送る方式も考えられるが、需要を見て検討する。

## 11. 並行性

Falcon は、プロセスごとに 1 つのスレッドの中で、要求ごとにファイバーを使う。本 Gem のタスクの構成は次のとおり。

| タスク | 数 | 役割 |
|---|---|---|
| 読み取りのループ | 接続ごとに 1 | メッセージを受け取り、§8.1 の表に従って振り分ける |
| 送信用タスク | 接続ごとに 1 | 送信キューから取り出して送る。初期化の期限、`keepalive`、`revalidate_every` も見る（§8.5） |
| 操作の子タスク | 操作ごとに 1 | `schema.execute` を呼ぶ |
| 停止を待つタスク | エンドポイントごとに 1（接続があるとき） | サーバーの停止を接続に知らせる（§12） |
| ブローカーの受信タスク | プロセスごとに 1 | イベントを受け取り、`execute_update` を呼ぶ |

Rails の中で Falcon を使うときは、`config.active_support.isolation_level = :fiber` を設定する。2026-12-20 に、Rails 8.1.4.1 と Falcon 0.57.0 でこの設定を入れた構成を確かめた（§13）。設定しない場合に何が起きるかは試していない。ActiveRecord の接続プールは、ファイバーの数に応じて足りなくなることがあるので、README で `pool` の設定に触れる。

## 12. 計測と運用

ActiveSupport::Notifications があれば、次のイベントを発行する。なければ何もしない。

| イベント | ペイロード |
|---|---|
| `connect.graphql_transport` | 認証の結果、所要時間 |
| `operation.graphql_transport` | 操作の種類、操作名、所要時間 |
| `deliver.graphql_transport` | トピック、配信した件数、所要時間 |
| `disconnect.graphql_transport` | close コード、接続の継続時間 |
| `broker.graphql_transport` | 切断、再接続 |

`GraphQL::Transport.stats` で、そのプロセスの接続数（WebSocket と SSE）、操作の数、トピックの数、送信キューの最大長を返す（2026-12-23 に実装）。`broker.graphql_transport` は切断（`event: :disconnect`、`error`）と再接続（`event: :reconnect`、受信できなかった秒数の `duration`）を発行する（切断は 2026-12-26 に追加）。接続の試行が続けて失敗しても、切断は1回だけ発行する。受信の遅延は測らない。発行したプロセスと受信したプロセスのホストが違うと、時計のずれが遅延に混ざるためである。

サーバーの停止時には、各 Session に 1001（Going Away）を送ってから閉じる。graphql-ws のクライアントは 1001 なら再接続するので、ローリング再起動の間に購読が別のプロセスへ移る。ただし、既定の `shouldRetry` は CloseEvent だけを再試行の対象にするので、接続を受けるプロセスが 1 つもない間に再接続を試みたクライアントは、そこで購読を終える。2026-12-25 に、Node の組み込みの WebSocket を使う 200 本の接続で Falcon を再起動したところ、70 本が購読を失い、`shouldRetry: () => true` を付けると 200 本とも戻った。README には、この設定と、無音で切れた接続に気付くための設定を載せた。

2026-12-20 の確認（Falcon 0.57.0、Rails を使う構成と使わない構成の両方）では、SIGTERM のあとにクライアントが受け取った close コードは 1006 だった。Falcon は子プロセスに interrupt を送り、1.0 秒待ってから kill した（ログの `Stopping container... timeout: 1.0`、`Sending kill to 1 running processes...`）。`Session#run` で `Async::Stop` を捕捉して 1001 を送る試作を入れても、その間に WebSocket のタスクへ停止の例外は届かず、1001 は送られなかった。

2026-12-23 に原因を調べ、1001 を送れるようにした。interrupt を受けた async のスケジューラは、すべてのタスクに停止を伝える。ただし async-http は、処理中のリクエストを `defer_stop` で最後まで続けさせる。WebSocket の接続は切れるまで 1 つのリクエストなので、その中のタスクには停止が伝わらない。そこで、どのリクエストにも属さないタスク（`Shutdown`）をスケジューラの直下に置き、停止が伝わったら、開いている接続をすべて 1001 で閉じる。このタスクは接続があるときだけ動く。残っていると reactor が終わらないためである。

1,000 本の接続を購読させた状態で SIGTERM を送る試験を 3 回行い、どの回も 1,000 本すべてが 1001 を受け取った。最後の 1 本までの時間は、シグナルから 0.98〜1.47 秒だった（load average 35〜49）。Falcon が kill するまでの 1.0 秒は、`falcon serve --graceful-stop` で延ばせる。SSE の応答は、終端を送らずに切る。graphql-sse のクライアントは、これを接続の失敗とみなして再接続する。

## 13. Rails との統合

`config/routes.rb` で Rack アプリとしてつなぐ。

```ruby
Rails.application.routes.draw do
  mount GRAPHQL_WS, at: "/graphql/ws"
end
```

2026-12-20 に、Rails 8.1.4.1（`rails new --minimal --skip-action-cable --skip-hotwire`）に `mount` し、`isolation_level = :fiber` を設定して Falcon 0.57.0 で動かした。適合テストの 44 件がすべて成功し、ActiveRecord のレコードを `trigger` したイベントで、GlobalID から読み直した値が購読者に届いた。この確認で、Origin の不一致に返す 403 が 500 になる不具合が見つかった。凍結した応答の配列を返していたため、Rails のミドルウェアが応答を書き換えるときに FrozenError になっていた。要求ごとに新しい応答を作るように直した。Action Cable との併用は試していない。

## 14. GraphQL over SSE

graphql-sse のプロトコル[4]のうち、distinct connections mode を実装した（2026-12-23）。1 つのリクエストで 1 つの操作を実行し、その応答で結果を流す。graphql-sse のクライアントの既定のモードである。

| 要求 | 応答 |
|---|---|
| `POST`（JSON の本文）、`GET`（クエリパラメータ） | 200、`text/event-stream`。`next` で結果を送り、最後に `complete` を送る。検証のエラーも `next` で返す[4] |
| `GET` でのミューテーション | 200。実行せず、`next` でエラーを返す |
| `allowed_origins` にない Origin、`on_connect` が false か nil | 403 |
| `GET` と `POST` 以外 | 405 |
| `Accept` に `text/event-stream` がない | 406 |
| `POST` で `Content-Type` が `application/json` でない | 415 |
| 本文が `max_message_bytes` を超える | 413 |
| JSON として読めない、`query` の文字列がない | 400 |

別のサイトのページは、CORS の要求にしなければ、この `Accept` と `Content-Type` を送れない。CORS の要求には Origin が付くので、`allowed_origins` で拒める。

`SSE::Stream` は、応答の本文であり、`Transport::Subscriptions` の送り先（`Sink`）でもある。サーバーは、前のイベントをネットワークに渡し終えてから次を読みに来る。WebSocket と違って途中に上限のないキューがないので、`max_outbox` を超えたかどうかは、本文が持つキューの長さだけで分かる。超えたら終端を送らずに切り、graphql-sse のクライアントに再接続させる。

クライアントの切断は、HTTP/2 ではすぐに分かる（ストリームの取り消しから 13 ms で購読を解放した）。HTTP/1.1 では、何かを送るまで分からない。`keepalive` の間イベントがなければコメントを送り、その書き込みの失敗で気づく。`keepalive: 1` では、切断から約 2.1 秒で購読を解放した。

`revalidate_every` は、サーバーが次のイベントを読みに来たときに調べる。single connection mode では、予約と各操作のリクエストで `on_connect` が返したコンテキストをすべて調べ、1 つでも取り消されていればストリームごと切る。`on_revalidate` が false か nil を返せば、終端を送らずに切る。クライアントが再接続すると `on_connect` が 403 を返せる。`on_revalidate` が遅いと、そのストリームの配信だけが待たされる。例外が出たときも応答を中断する。接続と切断の計測イベントは、SSE にはまだない。

### 14.1 single connection mode

HTTP/1.1 の接続の数の制限を避けるためのモードで、`single_connection: true` のときだけ有効にする（2026-12-23 に実装）。1 つのクライアントのすべての操作の結果を、1 本のストリーム（`SSE::SharedStream`）で送る。

ストリームは、予約を受けたプロセスのメモリーにある。操作の要求が別のプロセスに届くと 404 になるので、クライアントのすべての要求を同じプロセスに届けてもらう必要がある。ブローカーを使ってプロセスをまたぐ振り分けもできるが、HTTP/2 にすればこのモード自体が要らなくなるので、実装していない。既定で無効にしているのも、複数プロセスの構成で気づかずに使うと壊れるからである。

応答は、参照実装（graphql-sse 2.6.4 の lib/handler.js）に合わせた。

| 要求 | 条件 | 応答 |
|---|---|---|
| `PUT`（予約） | — | 201、本文に新しいトークン。`on_connect` が false か nil なら 403 |
| `GET`（ストリームを開く） | トークンあり | 200、`text/event-stream` |
| `GET` | すでにストリームが開いている | 409 |
| `POST`（操作） | トークンあり、`extensions.operationId` あり | 202。結果は開いているストリームで送る |
| `POST` | `operationId` がない | 400 |
| `POST` | 同じ `operationId` が実行中 | 409 |
| `DELETE` | `?operationId=` を指定 | 200。トークンのストリームがなければ 404 |
| `POST` | 検証のエラーなどで実行されなかった | 400、本文にエラー。ストリームには何も送らない |
| `POST` | 実行中の操作が `max_operations_per_connection` 個ある | 429（参照実装にはない） |

予約から 30 秒以内にストリームが開かれなければ、予約を捨てる。予約がある間だけ動くタスクが期限まで待ち、ストリームを閉じる。

トークンは `X-GraphQL-Event-Stream-Token` ヘッダーか、`token` クエリパラメータで受け取る。イベントは `next` と `complete` で、`data` に `{ id, payload }` と `{ id }` を入れる。

### 14.2 GraphQL over HTTP

`HTTP::App` は、クエリとミューテーションを 1 つのリクエストで実行し、JSON を 1 つ返す（2026-12-23 に実装）。リクエストの読み取りと検査は `Endpoint` で SSE と共有する。

| 要求 | 応答 |
|---|---|
| `Accept` が `application/graphql-response+json` を、`application/json` 以上の優先度で含む | その形式で返す。`data` がない結果は 400、あれば 200 |
| `Accept` がそれ以外で `application/json` を受け付ける、または `Accept` がない | `application/json`。検証のエラーも 200。古いクライアントは 200 以外を通信の失敗として扱うためである |
| `Accept` がどちらも受け付けない | 406 |
| JSON として読めない、`query` の文字列がない | 400、`errors` を持つ JSON |
| `GET` でのミューテーション | 405。実行しない |
| 購読 | 実行せず、エラーを返す |

Async の reactor を使わないので、この部品だけなら Falcon は要らない。

### 14.3 multipart による購読

Apollo Client の `HttpLink` が購読に使う multipart subscription protocol にも、同じエンドポイントで応える（2026-12-29 に実装）。`Accept` に `subscriptionSpec` を付けた `multipart/mixed` があり、`text/event-stream` がないときに使う。`SSE::MultipartStream` は `SSE::Stream` の書式だけを差し替えるので、購読の管理、`keepalive`、`max_outbox`、停止の動作は SSE と同じである。

Apollo Client は、次の区切り（boundary）を受け取ってから、その前の部分を処理する。区切りを各部分の前に付けると、イベントが次のイベントまで届かない。そのため、各部分のすぐ後ろに次の区切りを送る。

## 15. テスト方針

- Session の単体テスト：ソケットの代わりにメモリ上の送受信の組を使い、§8.1 と §8.2 の表の全行を確かめる
- 適合テスト：スパイクの client.mjs を発展させ、graphql-ws の公式クライアント（6.x に固定）と graphql-sse の公式クライアントで接続、購読、検証エラー、各 close コードを確かめる。CI で Falcon を起動して動かす
- 複数プロセスのテスト：Falcon を `--count 2` で起動し、Redis と PostgreSQL のブローカーで、別のプロセスにある 2 本の接続の両方にイベントが届くことを確かめる
- ブローカーのテスト：Redis と PostgreSQL の接続を途中で切り、再接続のあとに購読が戻ることを確かめる
- 停止のテスト：接続がある Falcon に SIGTERM を送り、WebSocket が 1001 を受け取り、SSE の応答が切れることを確かめる
- 実行エンジン：同じ適合テストを、スキーマの `use GraphQL::Execution::Next, as_default: true` でも動かす
- 負荷試験：1 プロセスで 5,000 本の待機中の接続のメモリ使用量と、100 件の購読に毎秒 10 件のイベントを送ったときの配信の遅延を測る

## 16. リリース計画

| 版 | 内容 | 完了の条件 |
|---|---|---|
| v0.1 | graphql-transport-ws の全メッセージと close コード、Memory と Redis のブローカー、`on_connect`、Origin の検査、上限 | 適合テストと複数プロセスのテストが CI で成功する |
| v0.2 | PostgreSQL のブローカー、`keepalive` と `revalidate_every`、停止時の 1001、計測、Puma での動作の調査結果 | 負荷試験の結果を README に載せる。2026-12-23 に実装した（未リリース） |
| v0.3 | GraphQL over SSE（distinct connections mode） | graphql-sse の公式クライアントで適合テストが成功する。2026-12-23 に実装した。single connection mode も同じ日に実装した（§14.1） |
| v0.4（任意） | GraphQL over HTTP のエンドポイント | graphql-http の監査が CI で成功する[5][6]。2026-12-23 に実装した（§14.2） |

v0.1 の時点で、CI（`.github/workflows/main.yml`）と公開（`.github/workflows/release.yml`）のワークフローは作ったが、まだ一度も実行していない。v0.1 の完了の条件は、手元での `bundle exec rake conformance` の成功で代えている。release.yml は 2026-12-20 に rubygems/release-gem の README と照らし合わせ、`rubygems/release-gem@v1`、`permissions` の `contents: write` と `id-token: write`、checkout の `persist-credentials: false` に合わせた。RubyGems の Trusted Publishing はまだ設定していない。

## 17. リスクと対策

| リスク | 影響 | 対策 |
|---|---|---|
| Falcon が前提になる | Puma を使うアプリが採用しにくい | v0.2 で、Puma と Rack 3 の hijack で async-websocket が動くかを調べる。動いても、接続ごとにスレッドを占有するなら、その制約を明記する。2026-12-20 に Puma 8.2.0（`-t 5:5 -w 0`）で試したところ、アップグレードは 101 を返したが、適合テストは試した 5 件がすべて失敗し、Puma のログに `Socket timeout writing data (Puma::ConnectionError)` が出た。原因は調べていない。動かなかったため、50 本の接続でのスレッド数は数えていない。2026-12-27 に対応した。応答の本体を Puma のスレッドで動かし続けたことが原因だったので、ヘッダーの後のソケットを部分 hijack で受け取り、プロセスに 1 本のスレッドのリアクター（`Reactor`）に渡す。接続に関わる処理はすべてそこで動くので、表にロックが要らないという前提は変わらない。リクエストのスレッドがリアクターを待つ間は、Rails の読み直しのロックを手放す（`Executor.await`）。手放さないと、読み直しを待つ別のリクエストと互いに待ち続ける |
| graphql-ruby の購読の内部 API が変わる | `execute_update`、`Event#fingerprint` の変更で動かなくなる | graphql の main ブランチを CI で定期的に動かす |
| Redis の Pub/Sub は最大 1 回の配信 | 再接続の間のイベントが失われる | 仕様として README に書く。取りこぼしが困る用途では、クライアントが再接続時にクエリで状態を取り直す設計を勧める |
| `broadcast: true` でない購読者が多い | イベントごとに購読者の数だけクエリを再実行する | 負荷試験で目安を示し、`broadcast: true` を勧める |
| 有償の製品と競合する | AnyCable Pro と GraphQL-Pro（Ably、Pusher）の利用者には不要 | 「Ruby のプロセスだけで、標準のクライアントとつなぐ」ことに絞って位置づける |

## 18. 未決事項

| 論点 | 選択肢 | 本書の推奨 | 決める時期 |
|---|---|---|---|
| Gem 名と名前空間 | `graphql-transport` / `GraphQL::Transport`、ほか | 推奨どおり。2026-12-20 時点で RubyGems に同名の Gem はない | 手順 0 の前。**決定**：`graphql-transport` / `GraphQL::Transport`。2026-12-20 に RubyGems の API で同名の Gem がない（404）ことを確かめた |
| Puma への対応 | v0.2 で調査 / 対象外のまま | v0.2 で調査し、結果で決める | v0.2。**調査結果**：Puma 8.2.0 ではアップグレードまで進むが、メッセージのやり取りが動かなかった（§17）。v0.2 でも対象外のままとし、原因の調査を残す。その後に対応した（§17） |
| 古い subscriptions-transport-ws | 対応する / しない | v0.1 ではしない。要望が出てから検討する | v0.2 以降。**v0.1 の決定**：対応しない。要求したクライアントはハンドシェイクで失敗する（§8.2） |
| `keepalive` の既定 | 25 秒 / 無効 | 25 秒 | v0.1 の前。**決定**：25 秒。`pong_timeout` 10 秒とあわせて v0.1 で実装した（§8.5） |
| Redis のクライアント | redis-client / redis | redis-client（依存が少ない） | v0.1 の前。**決定**：redis-client |
| WebSocket でのクエリとミューテーション | 既定で許可 / 購読だけ | 許可（プロトコルが認めている）。`allowed_operations:` で絞れるようにする | v0.1 の前。**決定**：既定で許可し、`allowed_operations:` を実装した（§9.3） |
| `pong_timeout` で閉じるときの close コード | 4408 / 1011 / ほか | ― | 実装時に決定：4408（理由 `Pong timeout`）。graphql-ws のクライアントが再接続するコードを選んだ（§8.2） |

## 19. 参考資料

1. graphql-ws, GraphQL over WebSocket Protocol（PROTOCOL.md）: https://app.unpkg.com/graphql-ws@6.2.2/files/PROTOCOL.md
2. graphql-ws 6.5.0 のパッケージ（dist/common-*.d.ts の CloseCode、dist/client.js の再接続の判定、dist/server-*.js の `connectionInitWaitTimeout`）
3. GraphQL-Ruby, Execution::Next の移行ガイド: https://graphql-ruby.org/guides/execution/migration_md.html
4. graphql-sse, GraphQL over Server-Sent Events Protocol: https://unpkg.com/graphql-sse@2.5.4/PROTOCOL.md （応答の状態コードは graphql-sse 2.6.4 の lib/handler.js で確認）
5. GraphQL over HTTP（Stage 2: Draft）: https://graphql.github.io/graphql-over-http/draft
6. graphql-http（監査スイート）: https://www.github.com/graphql/graphql-http
7. graphql 2.6.16 のソース：lib/graphql/subscriptions.rb、lib/graphql/subscriptions/action_cable_subscriptions.rb、lib/graphql/subscriptions/event.rb
8. AnyCable, Apollo GraphQL support: https://docs.anycable.io/anycable-go/apollo
9. AnyCable, GraphQL subscriptions with Apollo: https://docs.anycable.io/js/graphql
10. async-websocket, Rails Integration: https://socketry.github.io/async-websocket/guides/rails-integration/index
11. Falcon, WebSockets: https://socketry.github.io/falcon/guides/websockets/index
12. GraphQL-Ruby, @defer（GraphQL-Pro）: https://graphql-ruby.org/defer/overview
13. graphql 2.6.16 のソース：lib/graphql/subscriptions/serialize.rb（GlobalID での直列化）
