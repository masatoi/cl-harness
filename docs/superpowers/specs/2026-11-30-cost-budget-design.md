# Phase 6 費用の上限 — 使用量の記録と USD の予算 design

日付: 2026-11-30
状態: 実装。テストは偽の provider と偽 transport だけ(U3: 有料呼び出しはしない)。
上位文書: `2026-11-29-practical-readiness-roadmap-design.md` Phase 6。

> 費用と時間の上限: 10/23 §7 の「呼び出し前に最大応答分を含む費用枠を確保」を governor に。

時間の上限は Phase 4 で入れた(governor の `:max-seconds`)。この文書は費用の上限を扱う。

## 0. 目的

- 有料のモデル(Anthropic アダプター)で mission を放置しても、費用が上限を越えない。
- 使った token と費用を報告に出す。報告は event log から作る(I2)。

## 1. 使用量の記録

- **経路:** LLM の呼び出しは `call-model`(新設、`src/agent/usage.lisp`)を通る。
  - `make-judge-fn` がこれを使う。guided、scripted、template、authoring、review oracle の呼び出しは、すべて judge-fn を通る。
- **記録の形:** 課金された応答ごとに `:metric` event を 1 件書く。

  ```json
  {"kind": "model_usage", "model": "claude-opus-5-5",
   "input_tokens": 21000, "output_tokens": 900, "max_tokens": 16000,
   "usd": 0.102, "reserve_usd": 0.425}
  ```

  - `usd`: 料金表での費用。料金の分からないモデル(ローカル endpoint)では null。
  - `reserve_usd`: 同じ大きさの次の呼び出しに確保する額。入力はこの呼び出しの入力 × 1.25、出力は max_tokens で計算する。
  - `model`: 応答が名乗るモデル。server 側の fallback で別のモデルが答えたときは、そのモデルの料金で数える。
- **失敗した応答:** 失敗した呼び出しも、応答が使用量を持っていれば記録する。
  - 該当するもの: 断られた応答、text が空の応答。
  - 記録は `model-error` の raw から取る。
  - Anthropic provider は text が空の応答を自分では再試行しない。再試行するとその課金が見えなくなるためで、再試行は `obtain-action` に任せる。
- **書き手:** kernel。
  - `kernel-step` は 1 手ごとに recorder を `*usage-recorder*` に束縛する。
  - 束縛の範囲は decide と act・consult の両方。oracle が judge を呼ぶ分も含めるため。

## 2. 料金表

- **`*model-prices*`:** 100 万 token あたりの USD。2026-11-03 時点の値(claude-api skill の表)。
- **入力の単価:** cache の読み書きの分も入力の単価で数える。上限の判定では、高めに見積もるほうが安全である。
- **Claude Haiku 5.5:** 入力が 100K token を越えると、単価が上がる(0.50 / 2.50)。

## 3. 上限

- **指定:**
  - mission spec の `budget.usd`(任意)。
  - **料金の分かるモデルの mission では必須**。費用は利用者が決める(U3)。
  - 既定の額は置かない。Opus 5.5 で 80 手を回すと入力だけで約 $10 かかるので、小さな既定額では大半が途中で止まり、大きな既定額では歯止めにならない。
- **governor:** `:max-usd`。使った額は `model_usage` の event を畳み込んで数える。
- **手番の前(governor):**
  - 判定: 使った額 + 最後の呼び出しの `reserve_usd` > 上限。
  - 越えるなら park する。理由は `usd: …`。
- **呼び出しの前(recorder):**
  - 判定: 使った額 + この手番で使った額 + この呼び出しの確保額 > 上限。確保額は、入力をメッセージの文字数 ÷ 3、出力を max_tokens として計算する。
  - 越えるなら、送らずに `model-budget-exhausted` を出す。
  - `obtain-action` はこれを再試行せずに投げ直す。kernel が受けて park する。理由は `budget: …`。
- **始める前の拒否:** 次の mission は始める前に拒む。
  - 料金の分からないモデルに `budget.usd` を付けた mission。
  - 料金の分かるモデルで `budget.usd` の無い mission。
  - 料金の分からない Claude のモデルの mission。予算の有無は問わない。上限をかけられないまま課金されるからである(PR #14 のレビュー)。
    - Claude のモデルとは、モデルのプロファイルの api が `:anthropic` のもの(id に claude を含む)と、Messages API のプロバイダで呼ぶモデルである。
    - Claude には公開された重みがない。そのため、OpenAI 互換のプロキシ経由でも課金される。プロバイダの種類によらず拒む(PR #14 の再レビュー)。

## 4. 報告

- **`cost`:** 呼び出しの数、入力と出力の token、USD。料金の分からない呼び出しは USD に足さず、その件数を出す。
- **止まった理由の分類:** `usd: ` と `budget: ` は「予算」に入れる(analyze.py の endings も同じ)。

## 5. 不変条件

- **I2:** 使った額は event log から数える。
  - 再開した mission も、それまでの額を引き継ぐ。時間の上限は再開ごとに数え直すが、費用は引き継ぐ。
  - 報告の `cost` も event log から作る。
- **見えない課金(既知の取りこぼし):** 時間切れになった要求は、応答が届かなくても課金されうる。この分は記録できない。
