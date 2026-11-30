# Phase 6 provider — Anthropic Messages アダプター design

日付: 2026-11-30
状態: 実装済み。テストは偽 transport だけ(U3: 有料呼び出しはしない)。
上位文書: `2026-11-29-practical-readiness-roadmap-design.md` Phase 6。

## 0. 目的

- policy と judge のつなぎは `complete-chat` だけを使う(OpenAI 形のメッセージ → `chat-response`)。
- Claude を同じ口で使えるようにする。policy、judge、mission の側は変えない。

## 1. 形

`src/agent/anthropic.lisp` の `anthropic-provider`(`model-provider` の下位クラス)と、その `complete-chat` メソッド。

- **方式:** 生の HTTP。Common Lisp には公式 SDK がない。
- **transport:** 既存の (URL HEADERS BODY) → (values BODY STATUS HEADERS) をそのまま使う。

### 要求

- **送り先:** `POST {base}/v1/messages`。base の既定は `https://api.anthropic.com`。
- **ヘッダー:**
  - `content-type: application/json`
  - `x-api-key`
  - `anthropic-version: 2026-10-21`
  - 必要なときだけ `anthropic-beta`(カンマ区切り)
- **本文:**
  - `model`
  - `max_tokens`: 既定 16000(ストリーミングしない要求の目安)
  - `system`
  - `messages`
  - `output_config.effort`: effort があるときだけ
- **メッセージの変換:**
  - system のメッセージは全部まとめて `system` に入れる(空行で連結)。
  - 同じ role が続いたら 1 つの turn に連結する。API は user と assistant の交互を要求する。
  - 最初の turn が user でなければ、要求を送る前にエラーにする。
- **送らないもの:**
  - `temperature`、`top_p`、`top_k`: 2026-10-21 版では、どのモデルでも 400 になる。`complete-chat` の `:temperature` は受け取って捨てる。
  - `thinking`: 省くと、今のモデルは adaptive で考える。無効化は Opus 5.5 などで 400 になる。

### fallbacks

安全分類器が要求を断ったとき(`stop_reason: "refusal"`)に、API の側で同じ要求を別のモデルで続ける仕組み。

- **既定で付けるモデル:** claude-opus-5-5、claude-opus-5、claude-sonnet-5-5、claude-fable-5-2、claude-fable-5-1。
  - `fallbacks: "default"` を送る(断った分類ごとに API が続けるモデルを選ぶ)。
  - beta `server-side-fallback-2026-07-01` を付ける。
- **それ以外のモデル:** 付けない。Claude Haiku 5.5 などはこの欄を 400 で拒む。
- **指定:** `:fallbacks nil` で切る。モデル名のリストを渡すと配列形になる。

### 応答

- **返答:** `content` の `text` ブロックを連結したもの。`thinking` や `fallback` のブロックは読まない。
- **`stop_reason`:**
  - `end_turn` と `stop_sequence` → "stop"
  - `max_tokens` → "length"
  - それ以外はそのまま
- **断られたとき:** `refusal` → `model-error :refusal`。再試行しない(fallbacks があれば、API がもう別のモデルで試している)。message に `stop_details` の category と explanation を入れる。
- **text が空:** `:empty-content`。provider は再試行しない。課金された応答なので、`call-model` がその使用量を記録し、`obtain-action` が手番ごと再試行する(`2026-11-30-cost-budget-design.md` §1)。
- **usage:**
  - prompt-tokens = `input_tokens` + `cache_creation_input_tokens` + `cache_read_input_tokens`
  - completion-tokens = `output_tokens`

### エラーと再試行

- **分類(HTTP の status):**

  | status | kind | 再試行 |
  |---|---|---|
  | 401 | `:auth-failed` | しない |
  | 429 | `:rate-limited` | する |
  | 429(使用上限: `error.details.error_code = enforced_spend_limit_reached`) | `:spend-limit` | しない |
  | 408 | `:transport-timeout` | する |
  | 5xx(529 overloaded を含む) | `:http-server-error` | する |
  | その他の 4xx | `:http-client-error` | しない |

  再試行する kind はほかに接続の失敗(`:transport-unavailable`)がある。どれも課金されない失敗である。

- **message:** API の `error.type`、`error.message`、`request_id` を入れる。
- **再試行の回数:** 最大 2 回(SDK と同じ)。
- **待ち時間:**
  - `retry-after` ヘッダーがあれば、その秒数(60 秒まで)。
  - 無ければ 0.5 秒から倍々にする(8 秒まで)。
- **`x-should-retry` ヘッダー:** true または false なら、それに従う。
- **transport の変更:** `default-llm-transport` は 4xx/5xx でも応答ヘッダーを返すようにした。これまでは空の表を返していたので、`retry-after` が届かなかった。
- **読み取りの時間上限:** 既定 600 秒。ストリーミングしないので、adaptive thinking の手番は数分かかりうる。

## 2. モデル別プロファイル

- **`model-profile` に足す欄:**
  - `api`(`:openai` | `:anthropic`)
  - `effort`
- **`claude` に一致するモデル:** api `:anthropic`、effort "high"、max_tokens 16000。
  - effort について: Opus 5.5 の既定は medium。コーディングの手番は知的な作業なので high から始める。U3 で計測しないので、使うときに bench で合わせる。
- **`make-profiled-provider`:**
  - api で作るクラスを選ぶ。
  - base-url を省くと、Anthropic の既定の URL になる。
- **JSON だけの返答:**
  - Claude には json_object のモードがない。
  - structured outputs(`output_config.format`)は、すべてのオブジェクトに `additionalProperties: false` を要求する。そのため、自由形式の `arguments` を持つ action の形を書けない。
  - 形式行(`+reply-format-line+`)と、`parse-action` の囲み(```)の除去に任せる。
- **prompt caching:** 付けない。
  - guided の system prompt は 654 文字しかなく、キャッシュできる最小の長さに届かない。
  - 手番ごとの view は毎回変わる。

## 3. mission での使い方

- `CL_HARNESS_LLM_MODEL` が Claude のモデルなら、次の環境変数を読む。
  - `ANTHROPIC_API_KEY`(必須)
  - `ANTHROPIC_BASE_URL`(任意)
- `CL_HARNESS_LLM_BASE_URL` と `CL_HARNESS_LLM_API_KEY` は使わない。ローカル endpoint 用の値なので、Anthropic に送ってしまわないようにする。

## 4. Phase 6 の残り

- **ストリーミング:** 長い応答や大きな max_tokens で必要になる。
- **費用の上限:** 実装済み(`2026-11-30-cost-budget-design.md`)。料金表は `src/agent/usage.lisp` の `*model-prices*`。
- **昇格:** DONE に届かなかった mission を、引き継ぎ資料をつけて強いモデルに上げる。
