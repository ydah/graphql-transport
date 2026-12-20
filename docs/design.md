# graphql-transport 設計書

graphql-ruby のスキーマを、graphql-ws の公式クライアントや Apollo Client からそのまま購読できるようにする Gem を作る。WebSocket の graphql-transport-ws プロトコルは、純 Ruby で実装する。購読の管理には、graphql-ruby の GraphQL::Subscriptions を拡張して使う。複数プロセスへのイベントの配信は Redis か PostgreSQL を経由する。v0.1 は Falcon 上の WebSocket に絞り、GraphQL over SSE は v0.3 で加える。

| 項目 | 内容 |
|---|---|
| 版 | 0.1（ドラフト） |
| 作成日 | 2026-12-20 |
| 状態 | 中心の流れはスパイクで検証済み。§18 の未決事項は未決定 |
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

## 4. 目標と対象外

v0.1 の目標は次のとおり。

- graphql-transport-ws プロトコル[1]のメッセージと close コードをすべて実装し、graphql-ws の公式クライアントで、接続・購読・エラーの各場面が動くことを確かめる
- 購読に加えて、クエリとミューテーションも WebSocket で実行できる（プロトコルが認めている[1]）
- 複数プロセスにまたがって、イベントを配信できる（Redis のブローカー）
- 接続の認証、Origin の検査、各種の上限を設定できる
- graphql-ruby の購読の書き方（`GraphQL::Schema::Subscription`、`trigger`、`broadcast: true`）をそのまま使える

v0.1 では次を扱わない。

- GraphQL over SSE（v0.3）、GraphQL over HTTP のエンドポイント（v0.4、任意）
- 古い subscriptions-transport-ws プロトコル（サブプロトコル名 `graphql-ws`）
- @defer と @stream。graphql-ruby では GraphQL-Pro の機能である[12]
- 切断中に発生したイベントの再送。ブローカーの配信は「最大 1 回」とする
- Puma での動作保証。v0.2 で調べる（§18）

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
| `Session` | 1 本の接続。プロトコルの状態、操作の表、送信キューと送信用タスク、初期化の期限を持つ |
| `Transport::Subscriptions` | `GraphQL::Subscriptions` のサブクラス。購読をトピックとフィンガープリントごとに持ち、ブローカーとつなぐ |
| `Broker::Memory` / `Redis` / `Postgres` | プロセス間でイベントを配る |
| `Hooks` | `on_connect`、`on_operation`、`on_complete`、`on_disconnect` |
| `Sink` | 結果の送り先。`push(message)` だけを持つ。WebSocket の Session と、v0.3 の SSE のストリームが実装する |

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
  G->>B: subscribe("graphql-transport:event:" + topic)（このプロセスで初めてのトピックのとき）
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
  G2->>S: deliver(subscription_id, result)
  S-->>C: next {id, payload}
```

`trigger` は、どのプロセスから呼んでもよい。WebSocket の接続を持たない Sidekiq のプロセスでも、スキーマが読み込まれていれば `execute_all` がブローカーに発行するだけで終わる。

オブジェクトの直列化には `GraphQL::Subscriptions::Serialize` を使う。ActiveRecord のレコードは GlobalID の文字列になり、受け取った各プロセスで読み直される[13]。プロセスが 4 つなら、1 件のイベントで最大 4 回の読み直しが起きる。

フィンガープリントの扱いは graphql-ruby に従う。購読が `broadcast: true` なら、フィンガープリントは「トピックとクエリのフィンガープリント」で、同じクエリの購読者は 1 回の実行結果を共有する。そうでなければ購読ごとに一意な値になり、購読者ごとに実行する（subscriptions/event.rb の `fingerprint`）。購読者が多いトピックでは、`broadcast: true` にできるかを利用者に検討してもらう。README にその旨を書く。

### 7.3 購読を終える

| きっかけ | 本 Gem の動き |
|---|---|
| クライアントが `complete` を送った | `delete_subscription` を呼び、操作の表から外す。トピックの購読者がこのプロセスにいなくなれば、ブローカーの購読も外す |
| 購読クラスで `unsubscribe` が呼ばれた | `deliver` で最後の結果を `next` で送り、続けて `complete` を送る |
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
| 4403 | 認証の失敗、Origin の不一致 | プロトコル（推奨）[1] | する |
| 4406 | サブプロトコルが `graphql-transport-ws` でない | graphql-ws ライブラリの定義[2] | しない |
| 4408 | 期限内に `connection_init` が来ない | プロトコル[1] | する |
| 4409 | 同じ id の操作が実行中 | プロトコル[1] | しない |
| 4429 | `connection_init` が 2 回以上 | プロトコル[1] | しない |
| 4500 | サーバー内部のエラー | graphql-ws ライブラリの定義[2] | しない |
| 1001 | サーバーの停止 | WebSocket の標準 | する |
| 1013 | 送信キューがあふれた | WebSocket の標準 | する |

再接続の列は、graphql-ws 6.5.0 のクライアント（dist/client.js の `shouldRetryConnectOrThrow` と `isFatalInternalCloseCode`）を読んで確かめた。再接続しないのは、次の close コードである。

- 4500、4005、4400、4004、4401、4406、4409、4429
- 1000〜1999 のうち、1000、1001、1005、1006、1012、1013、1014 を除くもの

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

サーバーから切断した直後は、読み取りのループが IOError を受け取ることがある（スパイクで確認）。IOError、EOFError、`Protocol::WebSocket::ClosedError`、`Errno::ECONNRESET` は、いずれも切断として扱い、後処理に進む。

### 8.5 期限と死活監視

| 設定 | 既定 | 内容 |
|---|---|---|
| `connection_init_timeout` | 3 秒 | graphql-ws のサーバーの既定（`connectionInitWaitTimeout = 3e3`）に合わせる |
| `keepalive` | 25 秒 | 間隔ごとにサーバーから `ping` を送る。リバースプロキシが無通信の接続を切るのを防ぐ。0 で無効 |
| `pong_timeout` | 10 秒 | `ping` のあと、この時間 `pong` が来なければ切断する。0 で無効 |

## 9. 認証と防御

### 9.1 接続の認証

`on_connect(payload, request)` に、`connection_init` の payload と、アップグレード要求（ヘッダー、Cookie、IP アドレス）を包んだ `request` を渡す。戻り値の Hash は、その接続で実行する操作すべての context の土台になる。false か nil を返したら、4403 Forbidden で切断する。プロトコルは、接続を拒むときに 4403 を使うことを勧めている[1]。

Rails のセッション Cookie で認証したい場合は、`request` から `ActionDispatch::Request` を作り、暗号化された Cookie を読む。この方法は v0.1 の README に例として載せる。

長く続く接続では、接続の後に権限が取り消されることがある。`revalidate_every:`（既定は無効）を設定すると、間隔ごとに `on_revalidate(context)` を呼び、false なら 4403 で切断する。

### 9.2 Origin の検査

WebSocket のアップグレード要求には、ブラウザが Cookie を付けて送る。別のサイトのページから接続を受け付けると、利用者の Cookie で購読されてしまう（Cross-Site WebSocket Hijacking）。`allowed_origins` に一致しない Origin のアップグレード要求は、WebSocket にせず HTTP 403 で返す。Cookie を使わず、トークンだけで認証する構成では、`allowed_origins: :any` も選べる。

### 9.3 上限

| 設定 | 既定 | 超えたとき |
|---|---|---|
| `max_operations_per_connection` | 100 | 新しい `subscribe` に `error` を返す |
| `max_message_bytes` | 64 KiB | 4400 で切断 |
| `max_outbox` | 1,000 件 | 1013 で切断（§8.4） |
| 実行の重さ | スキーマの `max_complexity` と `max_depth` | graphql-ruby がエラーを返す |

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

チャンネル名は `graphql-transport:event:<トピック>` とする。受信したメッセージの順序は、チャンネルごとにブローカーの順序に従う。

### 10.2 実装ごとの違い

| ブローカー | 向く構成 | 配信の保証 | 注意 |
|---|---|---|---|
| Memory | 1 プロセス（開発、テスト） | プロセス内で確実 | Falcon を `--count 1` で動かすときだけ使える |
| Redis | 複数プロセス、複数ホスト | 最大 1 回 | Pub/Sub の受信には専用の接続を使う。切断中のイベントは失われる |
| PostgreSQL | Redis を置きたくない構成 | 最大 1 回 | LISTEN / NOTIFY を使う。NOTIFY の payload は既定の設定で 8,000 バイト未満に制限される |

Redis のブローカーは、受信用の接続をバックグラウンドのタスクで持ち、`SUBSCRIBE` と `UNSUBSCRIBE` をトピックの増減に合わせて送る。接続が切れたら、間隔を延ばしながら再接続し、再接続のあとに購読中のチャンネルをまとめて `SUBSCRIBE` し直す。

PostgreSQL のブローカーは、チャンネル名の長さの制限があるため、チャンネルを 1 つ（`graphql_transport`）にし、トピックは payload の中に入れて各プロセスで振り分ける。payload が上限を超えたら、v0.2 では `PayloadTooLarge` を上げる。大きな payload はテーブルに保存してキーだけを NOTIFY で送る方式も考えられるが、需要を見て検討する。

## 11. 並行性

Falcon は、プロセスごとに 1 つのスレッドの中で、要求ごとにファイバーを使う。本 Gem のタスクの構成は次のとおり。

| タスク | 数 | 役割 |
|---|---|---|
| 読み取りのループ | 接続ごとに 1 | メッセージを受け取り、§8.1 の表に従って振り分ける |
| 送信用タスク | 接続ごとに 1 | 送信キューから取り出して送る |
| 操作の子タスク | 操作ごとに 1 | `schema.execute` を呼ぶ |
| 期限のタスク | 接続ごとに 1〜2 | 初期化の期限、`keepalive` |
| ブローカーの受信タスク | プロセスごとに 1 | イベントを受け取り、`execute_update` を呼ぶ |

Rails の中で Falcon を使うときは、`config.active_support.isolation_level = :fiber` を設定する必要がある【要確認：作業手順書で、mount した構成の動作とあわせて確かめる】。ActiveRecord の接続プールは、ファイバーの数に応じて足りなくなることがあるので、README で `pool` の設定に触れる。

## 12. 計測と運用

ActiveSupport::Notifications があれば、次のイベントを発行する。なければ何もしない。

| イベント | ペイロード |
|---|---|
| `connect.graphql_transport` | 認証の結果、所要時間 |
| `operation.graphql_transport` | 操作の種類、操作名、所要時間 |
| `deliver.graphql_transport` | トピック、配信した件数、所要時間 |
| `disconnect.graphql_transport` | close コード、接続の継続時間 |
| `broker.graphql_transport` | 再接続、受信の遅延 |

`GraphQL::Transport.stats` で、接続数、操作の数、トピックの数、送信キューの最大長を返す。

サーバーの停止時には、各 Session に 1001（Going Away）を送ってから閉じる。graphql-ws のクライアントは 1001 なら再接続するので、ローリング再起動の間に購読が別のプロセスへ移る。Falcon の停止時に、タスクが受け取る停止の例外を捕捉して 1001 を送れるかは、作業手順書で確かめる【要確認】。

## 13. Rails との統合

`config/routes.rb` で Rack アプリとしてつなぐ。

```ruby
Rails.application.routes.draw do
  mount GRAPHQL_WS, at: "/graphql/ws"
end
```

スパイクでは、Rails を使わない `config.ru` の `map` でしか確かめていない。Rails のルーティング経由でつないだときのアップグレードは、作業手順書で確かめる【要確認】。Action Cable と同じアプリで併用してよい。パスを分ければ互いに干渉しない。

## 14. GraphQL over SSE（v0.3）

graphql-sse のプロトコル[4]と、参照実装（graphql-sse 2.6.4 の lib/handler.js）の応答に合わせる。

| 要求 | 条件 | 応答 |
|---|---|---|
| `PUT`（予約） | `Accept` が `*/*` か `text/plain` | 201、本文にトークン |
| `PUT` | すでに予約済み | 409 |
| `GET`（ストリームを開く） | トークンあり | 200、`text/event-stream` |
| `GET` | すでにストリームが開いている | 409 |
| `POST`（操作） | トークンあり、`extensions.operationId` あり | 202。結果は開いているストリームで送る |
| `POST` | `operationId` がない | 400 |
| `POST` | 同じ `operationId` が実行中 | 409 |
| `DELETE` | `?operationId=` を指定 | 200。トークンのストリームがなければ 404 |
| `POST`（トークンなし） | `Accept: text/event-stream` | 200。この接続で 1 つの操作の結果だけを送る（distinct connections mode） |

トークンは `X-GraphQL-Event-Stream-Token` ヘッダーか、`token` クエリパラメータで受け取る。イベントは `next` と `complete` で、single connection mode では `data` に `{ id, payload }` と `{ id }` を入れる。distinct connections mode では、検証のエラーも HTTP 400 にせず `next` イベントで返す[4]。

SSE のストリームは `Sink` を実装し、`Transport::Subscriptions` とブローカーは WebSocket と共有する。

## 15. テスト方針

- Session の単体テスト：ソケットの代わりにメモリ上の送受信の組を使い、§8.1 と §8.2 の表の全行を確かめる
- 適合テスト：スパイクの client.mjs を発展させ、graphql-ws の公式クライアント（6.x に固定）で接続、購読、検証エラー、各 close コードを確かめる。CI で Falcon を起動して動かす
- 複数プロセスのテスト：Falcon を `--count 2` で起動し、Redis のブローカーで、別のプロセスにある 2 本の接続の両方にイベントが届くことを確かめる
- ブローカーのテスト：Redis と PostgreSQL の接続を途中で切り、再接続のあとに購読が戻ることを確かめる
- 実行エンジン：同じ適合テストを、スキーマの `use GraphQL::Execution::Next, as_default: true` でも動かす
- 負荷試験：1 プロセスで 5,000 本の待機中の接続のメモリ使用量と、100 件の購読に毎秒 10 件のイベントを送ったときの配信の遅延を測る

## 16. リリース計画

| 版 | 内容 | 完了の条件 |
|---|---|---|
| v0.1 | graphql-transport-ws の全メッセージと close コード、Memory と Redis のブローカー、`on_connect`、Origin の検査、上限 | 適合テストと複数プロセスのテストが CI で成功する |
| v0.2 | PostgreSQL のブローカー、`keepalive` と `revalidate_every`、停止時の 1001、計測、Puma での動作の調査結果 | 負荷試験の結果を README に載せる |
| v0.3 | GraphQL over SSE（2 つのモード） | graphql-sse の公式クライアントで適合テストが成功する |
| v0.4（任意） | GraphQL over HTTP のエンドポイント | graphql-http の監査が CI で成功する[5][6] |

## 17. リスクと対策

| リスク | 影響 | 対策 |
|---|---|---|
| Falcon が前提になる | Puma を使うアプリが採用しにくい | v0.2 で、Puma と Rack 3 の hijack で async-websocket が動くかを調べる。動いても、接続ごとにスレッドを占有するなら、その制約を明記する |
| graphql-ruby の購読の内部 API が変わる | `execute_update`、`Event#fingerprint` の変更で動かなくなる | graphql の main ブランチを CI で定期的に動かす |
| Redis の Pub/Sub は最大 1 回の配信 | 再接続の間のイベントが失われる | 仕様として README に書く。取りこぼしが困る用途では、クライアントが再接続時にクエリで状態を取り直す設計を勧める |
| `broadcast: true` でない購読者が多い | イベントごとに購読者の数だけクエリを再実行する | 負荷試験で目安を示し、`broadcast: true` を勧める |
| 有償の製品と競合する | AnyCable Pro と GraphQL-Pro（Ably、Pusher）の利用者には不要 | 「Ruby のプロセスだけで、標準のクライアントとつなぐ」ことに絞って位置づける |

## 18. 未決事項

| 論点 | 選択肢 | 本書の推奨 | 決める時期 |
|---|---|---|---|
| Gem 名と名前空間 | `graphql-transport` / `GraphQL::Transport`、ほか | 推奨どおり。2026-12-20 時点で RubyGems に同名の Gem はない | 手順 0 の前 |
| Puma への対応 | v0.2 で調査 / 対象外のまま | v0.2 で調査し、結果で決める | v0.2 |
| 古い subscriptions-transport-ws | 対応する / しない | v0.1 ではしない。要望が出てから検討する | v0.2 以降 |
| `keepalive` の既定 | 25 秒 / 無効 | 25 秒 | v0.1 の前 |
| Redis のクライアント | redis-client / redis | redis-client（依存が少ない） | v0.1 の前 |
| WebSocket でのクエリとミューテーション | 既定で許可 / 購読だけ | 許可（プロトコルが認めている）。`allowed_operations:` で絞れるようにする | v0.1 の前 |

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
