# 並列実行 — mission の一括実行と、endpoint ごとの同時要求の上限 design(Phase 6)

日付: 2026-11-30
状態: 実装済み(2026-11-30)。テストは偽の provider と偽の環境で行った(§3)。CLI は dry run で、2 つの mission を同時にサンドボックスで走らせた。
上位文書: `2026-11-29-practical-readiness-roadmap-design.md` Phase 6(「並列実行: endpoint ごとの同時実行上限つきスケジューラ(ローカル endpoint は 1、クラウドは N)」)。

## 0. 何を解くか

- mission は 1 つずつしか走らない。CLI は spec か計画を 1 つ受け取るだけである。
- 放置して回すには、いくつもの mission(issue ごとに 1 つ、など)をまとめて渡し、並べて走らせたい。サンドボックス(Phase 5)で、並べても互いに触れなくなった。
- 一方で、ローカルの endpoint(1 枚の GPU の vLLM)は、同時に来た要求で落ちる([[llm-endpoint-local-qwen]])。今朝も落ちて、計測が止まった。

## 1. 形

### 1.1 上限は、mission ではなくモデルの呼び出しにかける

- **数え方:** 同時に飛んでいる要求の数を、endpoint ごとに数える(`src/agent/endpoint-limit.lisp`)。
- **どこで数えるか:** すべてのモデルの呼び出しは `call-model` を通る。`call-model` が、その provider の endpoint の枠を取ってから送り、返事が来たら返す。
- **mission ごとにしない理由:** mission の時間の大半は、サンドボックスでのツールとテストに使われる。endpoint を占めるのは、呼び出しのあいだだけである。呼び出しの単位でかければ、ある mission がテストを走らせているあいだに、別の mission が endpoint を使える。
- **endpoint の名前:** `provider-endpoint`(provider の作法に足す総称関数)が返す URL の host:port。
  - 既定のメソッドは NIL(上限なし。テストの偽の provider)。
  - OpenAI 互換と Anthropic の provider は base URL を返す。
- **上限:** `*endpoint-limits*`(host → 数)で決める。既定は `api.anthropic.com` が 8 で、それ以外は `*default-endpoint-limit*` = 1。ローカルの endpoint は 1 である。
- **効く範囲:** 1 つのプロセスの中のスレッドどうしだけ。別のプロセス(計測の sweep など)とは数を分けない。計測と一括実行を、同じ endpoint に同時に向けてはいけない。

### 1.2 一括実行(`run-missions`)

- **入力:** job の列。各 job は、mission spec か計画と、その走らせ方(provider、昇格、テスト用の step-fn や環境)である。
- **並べ方:** 同時に `concurrency` 個まで、スレッドで走らせる。各 job の出力は、`<state>/batch-<stamp>/<id>.log` に書く。
- **報告:** 終わったら `batch.md` と `batch.json` に、job ごとの状態、報告のパス、ブランチ、log を書く。
- **job の失敗:** ある job の準備の誤り(required のサンドボックスが無い、など)は、その job の `error` として記録し、他の job は続ける。
- **同じ id:** 一括の中で同じ mission の id が 2 回出たら、始める前に止める。ブランチ名がぶつかるからである。
- **git の排他:**
  - **worktree の作成:** 同じ project の `git worktree add` が重ならないように、プロセスの中で 1 つの錠で順に行う。
  - **コミット:** 各 worktree の index は別だが、同じ錠で順に行う。

### 1.3 CLI

- `CLH_MISSION_SPEC` に、空白で区切って複数のファイルを書くと、一括実行になる。
- 並べる数は `CLH_MISSION_CONCURRENCY` で決める(既定 1)。
- 終了コード: 0 はすべての job が done、1 はそうでない job がある、2 は準備の誤り。

## 2. 安全

- **サンドボックスなし:** 並べた mission どうしは、ホストのファイルシステムを共有する。それでも、作業ツリーは mission ごとに別である。
- **サンドボックスあり:** コンテナも別になる。
- **上限:** endpoint の上限は、プロセスの中では必ず効く。

## 3. テスト

- 偽の provider で、`call-model` を 4 本のスレッドから同時に呼ぶ。上限 1 なら同時は 1、上限 2 なら同時は 2、endpoint のない provider なら制限しないことを確かめる。
- 偽の環境で、mission 3 つを `concurrency` 2 で走らせる。すべて終わり、`batch.md` に 3 行あることを確かめる。
- 同じ id の job は、始める前に止まることを確かめる。
- 準備の誤りの job は記録され、他の job は終わることを確かめる。

## 4. 実地の確認(2026-11-30)

- **endpoint の上限:** 4 本のスレッドから同時に `call-model` を呼び、偽の provider が同時に受けた数を数えた。
  - 上限 2 では 2(0.4 秒)、既定の 1 では 1(0.8 秒)だった。
  - endpoint を持たない provider では 4(0.2 秒)だった。
- **一括実行:** 同じ project の 3 つの mission を同時 2 で走らせた。
  - 3 つとも done になり、それぞれのブランチができた。git の錠のおかげで、worktree の作成はぶつからなかった。
  - 同じ id の job は、何も作らずに断った。
  - 隔離が required で、サンドボックスが無い job は `error` と記録され、もう 1 つの job は done になった。
- **CLI:** `CLH_MISSION_SPEC` に 2 つのファイル、`CLH_MISSION_CONCURRENCY=2`、`CLH_MISSION_DRY_RUN=1` を与えた。
  - 2 つの mission が、同時にサンドボックス(cl-mcp 128b84c)で動いた。
  - batch.md に 2 行が並んだ。どちらも dry run なので failed で、終了コードは 1 だった。
  - 終わったあと、コンテナは残らなかった。
- **途中で踏んだこと:** bordeaux-threads の `:initial-bindings` は、(変数 . 式) の式を新しいスレッドで評価する。値そのものを渡すと誤りになる。
  - cl-mcp の worker の中では、その誤りでプロセスごと終わった(デバッガーが切られているため)。
  - スレッドの中で誤りを残さないことが、一括実行の `%run-job` が誤りをすべて行として記録する理由である。

