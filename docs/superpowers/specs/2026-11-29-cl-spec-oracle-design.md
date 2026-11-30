# cl-spec の契約を cl-harness のオラクルにする — design

日付: 2026-11-29
状態: 設計(ロードマップの Phase 1.5)。前提: cl-mcp `e22cf9e`(3.3.0+)、cl-spec `358141c`(1.0.0)。
関連: `2026-11-29-practical-readiness-roadmap-design.md`(Phase 4 の入口・出口はこの設計の語彙を使う)。

## 1. なぜ契約はオラクルになるか

cl-harness の DONE は「clean image でテストが緑」だけを根拠にしてきた。テストは有限個の例であり、
失敗しても**どの入力で何が壊れたか**は assertion の文面からしか読めない。cl-spec の契約
(`defspec-function` = 1 関数の入出力の約束、`defproperty` = 複数呼び出し・複数関数にまたがる法則)は:

- 生成した入力で検査し、失敗すると**縮小済みの反例**(引数そのもの)と再現用の **seed** を返す。
- 結果が**正の証拠だけを verified とする**(cl-mcp の `spec-check`: 少なくとも 1 件選択、全件 passed、
  全件が 1 試行以上を実行。`skipped`・`timeout` は合格ではない)。
- 検証できなかったことを **`verification_gaps`** として列挙する(入力被覆は常に「未測定」と言う)。
- 定義の同一性を **`definition_digest`** で示す(契約が書き換えられたら分かる)。

これは cl-harness の不変条件(I1 測定に対照、I2 event log、I3 偽の完了なし)と同じ思想で、
ユーザー文書の「受入条件(テストか契約の名前)」「証拠つきの報告(実行した検証、seed、検証の穴)」
にそのまま対応する。

## 2. 組み込む場所(4 か所)

### 2.1 オラクル層: `spec-oracle`(L2)

`src/agent/spec-oracle.lisp`。`verification-oracle` と同じく **environment を通して** cl-mcp の
spec ツールを呼ぶので、event log に action/observation が残る。

- 入力: spec system 名(既定 `<system>/specs`)、対象(`functions` / `properties` の名前の列)、
  seed(10 進文字列。既定は mission ごとに固定した値を manifest に記録)、trials、timeout、mode
  (`:incremental` / `:clean`)、baseline digest の表。
- 手順: [`:clean` なら `pool-kill-worker`] → `load-system cl-spec/check-it` → `load-system <spec-system>`
  → `spec-check-batch`(functions / properties / seed / trials)。
- 合格条件(すべて): 呼び出しの `status` が `completed`、各項目が `passed`、`verified` が真、
  各項目の digest が baseline と一致。どれか一つでも欠ければ不合格(fail-closed)。
- 判定の理由に seed・試行数・gaps を書き、**evidence**(項目ごとの status / seed / digest / gaps /
  反例 / replay 引数)を `oracle_result` イベントの payload に入れる(`consult` に evidence 引数を足す)。

### 2.2 world model: `spec-ledger`(L2 projection)

`src/agent/spec-ledger.lisp`。`spec-check` / `spec-check-batch` / `spec-check-input` の結果を畳み込む。

- 対象ごとの最新状態: status、seed、digest、verified、gaps、反例(`failure_reason`、縮小済み引数、
  `explanation`)、replay 引数。
- **active counterexamples** = 最新が failed / error の対象。後のチェックで passed になれば resolved。
- `contracts-clean-verified-p`: verification-ledger の clean 判定と同じ導出(kill < load < check、
  kill 以降に repl-eval なし、load 以降に成功パッチなし)で、全対象が passed + verified。
- load-system の `status:"error"` は失敗ロード(Phase 1 の共通判定 `result-status-error-message`)。

### 2.3 view(context compiler)

- active counterexample を「契約名・壊れた半分(return-spec / postcondition / precondition / condition)・
  縮小済み引数・戻り値・replay 呼び出し」の 1〜3 行で描く。テストの失敗理由より具体的な手がかり。
- 正準の検査呼び出し(`spec-check-batch` の JSON)を、run-tests と同じようにピン止めする
  (7/13 の bottleneck 4 対策と同じ型: 呼び出しをモデルに組み立てさせない)。
- 反例の再検査は `spec-check-input`(縮小済み引数を 1 回だけ流す)で決定的・高速に行える。
  パッチ直後の「その反例は直ったか」はこれで見る。

### 2.4 ポリシーと最終ゲート

- **最終ゲート = テスト AND 契約を同じ fresh image で**。kill → load system → run-tests →
  load `cl-spec/check-it` + spec system → spec-check-batch。両方が合格したときだけ DONE。
  実装は複合オラクル(`all-of-oracle`: 子オラクルを順に評価し、最初の不合格で止める)にして、
  各ポリシーの clean consult に差し込む(`:acceptance-oracles` initarg)。
- **局所化**: 失敗した契約は関数記号そのものに付いている(`defspec-function` は本番の記号に登録)。
  template の dispatcher / guided の view に「対象 = 契約の関数」を渡せば、
  テスト経由の局所化(Phase 3a の課題)を飛ばせる。
- **template の done 判定**: 契約対象は「縮小済み反例に対する `spec-check-input` が passed」かつ
  「`spec-check` function= が passed + verified」で resolved。記号名の部分一致(B2/B3 の問題)に頼らない。

## 3. 完全性(「契約を弱めて通す」を構造的に防ぐ)

1. **凍結**: fix mission では spec system に属するファイルへのパッチを dispatch 前に拒否する
   (guided の `:protect-test-files` と同じ `%patch-veto` 経路。template の dispatcher は spec ファイルを
   対象にした提案を検証で落とす)。
2. **digest の照合**: mission 開始時(baseline)に受入対象の `definition_digest` を記録し、最終ゲートで
   一致を要求する。ファイル凍結をすり抜ける間接的な変更(契約が参照する `defspec` の変更など)も
   digest が変わるので検出できる。digest が `unknown` のときは合格にしない。
3. **空の検証を合格にしない**: `no-properties` / `skipped` / `zero-trials` / `effective-trials-unknown` /
   `generation-incomplete` / `timeout` は不合格。timeout の後は `worker_reuse` が unknown なので、
   その worker の後続結果を信用しない(clean ゲートは必ず kill から始まる)。
4. 契約の変更が mission の目的である場合(仕様変更)は authoring 側の扱いにし(§5)、fix では扱わない。

## 4. 入口・出口(Phase 4 との接続)

- mission spec の受入条件: `:tests ("pkg::name" ...)` と並べて
  `:contracts (:spec-system "x/specs" :functions (...) :properties (...) :seed "..." :trials N)`。
- 証拠つき報告: 契約ごとに status / seed / trials / effective_trials / digest / verification_gaps /
  replay 呼び出し。テストと契約の両方の「実行した検証」と「検証の穴」を同じ表に並べる。
- 失敗時の引き継ぎ資料: 残った反例(縮小済み引数・seed・replay)は、次の人・次のモデルにとって
  最も価値の高い手がかりなので必ず含める。反例は cl-spec の counterexample artifact として保存できる
  (`make-counterexample-artifact` / `recheck-counterexample`)。

## 5. authoring: 契約を先に書く(spec-first)

authoring-policy に `:mode :contract` を足す(後続)。goal から `defspec-function` を著作 →
RED-first(stub に対して spec-check が failed か undefined-function)→ review oracle で goal との整合 →
凍結(digest 記録)→ 内側の fix dial で緑に。テストより「仕様の文章化」に近く、レビューもしやすい。
cl-mcp の instructions「Write new contracts before the code」「Change a contract only when the request
asks for it」「Never weaken one to pass」をハーネスが構造で守る形になる。

## 6. 版の固定と互換テスト

- cl-harness は cl-spec を直接呼ばず、**cl-mcp の spec ツールの JSON**だけを読む(cl-spec の内部変更は
  cl-mcp のアダプターが吸収する)。したがって互換テストの対象は「cl-mcp spec ツールの応答」。
- Phase 1 の互換シナリオに spec 系を足す(契約つき fixture で: cl-spec 未ロード、list、symbol、
  check の failed / passed、batch、check-input、未登録名、修正後の verified、clean)。ゴールデンは
  (cl-mcp sha, cl-spec sha) の組で保存する。
- ベンチ・CI は cl-spec も sha で固定する(cl-mcp と同じく `CL_SOURCE_REGISTRY` で worker まで届かせる)。
  cl-mcp 側 CI の cl-spec 固定(現在 `2538477` = 2026-09-27)は最新と 320 コミット離れているので、
  互換確認の結果を添えて cl-mcp 側で更新するのが望ましい(cl-mcp リポジトリの判断)。

## 7. 測定(この設計の効果を確かめる)

- 新 fixture(018〜): 契約つきのバグ。同じバグを (a) 失敗テストのみ、(b) 失敗契約(反例つき)のみ、
  (c) 両方、の 3 条件で blind guided / template に流し、n≥4 の対応比較をする。
  仮説: 縮小済み反例は弱いモデルの局所化と修正を助ける((b)(c) > (a))。
- 偽の DONE の監査: 契約を弱めるパッチ(凍結を外した対照条件)が digest 照合で必ず不合格になることを
  ユニットテストと実走の両方で確認する。

## 8. 実装順

1. 互換: spec 系シナリオ + ゴールデン + 期待値(Phase 1 Task 3/4 に追加)。
2. `spec-ledger` と view 描画(TDD、ゴールデン応答を入力に)。
3. `spec-oracle` + `all-of-oracle` + 各ポリシーの `:acceptance-oracles`(TDD)。
4. 凍結(patch veto)と digest 照合。
5. fixture 018〜 と 3 条件の測定。
6. template の契約対象(§2.4 の局所化と done 判定)。v1 実装済み: 失敗した関数契約の defun を
   body 対象にし、その契約だけの spec-check-batch(同じ seed、verified 必須)で判定する。
   反例への `spec-check-input` は未実装(バックログ)。
7. authoring `:mode :contract`(測定結果を見て着手)。
