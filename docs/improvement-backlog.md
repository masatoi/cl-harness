# cl-harness 改善バックログ — 2026-05-23 時点

bench cycle(bench4–7)と各 final code review で抽出された未着手の改善候補。
priority は subjective、概ね「上位ほど次に取り組む価値が大きい」順。

---

## 高優先度: bench で再現性のある failure mode

### 1. planner prompt の qualified-symbol scope を拡張(#1-extended)

**根拠**: bench7 で 102-counter-class が `:LIMIT-EXHAUSTED`。planner が
`class-slots`(SB-MOP)/`find-class`(CL builtin)を unqualified で書き、
test package で内部 intern → undefined.

**現状の guidance** は `<system>:symbol` のみカバー(planner.lisp の
`+default-planner-system-prompt+`)。

**変更案**:
- prompt に「**`:cl` / `:rove` 以外のすべての symbol を qualify**」と明示
- 例として `sb-mop:class-slots` / `cl:find-class` を追加
- Soft 維持(validation 追加せず)

**期待効果**: 102 の MOP 使用テストが unblock される。さらに将来
fixture が `alexandria:` 等を使うケースもカバー。

**コスト**: prompt に 1-2 段落追加。1-day 規模。

---

### 2. NAME-CONFLICT auto-worker-reset hook(#3)

**根拠**: bench5(104)と bench7(102)の両方で観測。test ファイルの
defpackage を agent が `:use` / `:import-from` で更新すると、前段の
verify でテストファイルが READ されて内部 intern 済シンボルが
**`NAME-CONFLICT`** を起こし、agent の修正は正しいのに budget を喰う。

**変更案**:
- `verify-task` の system-load 失敗時に reason に `NAME-CONFLICT` または
  `broken package state` が含まれていたら自動で `pool-kill-worker reset=t`
  を 1 度発動 → 再 verify
- もしくは agent system prompt に「NAME-CONFLICT を見たら `pool-kill-worker`
  を叩け」と明示
- 1 回限りの "self-heal" でループ防止

**期待効果**: 104(bench5)/102(bench7)の特定 turn が unblock される。

**コスト**: 中(verify-task の reason 解析 + 自動 reset 実装 + ループ
防止)。2-3 days。

---

### 3. test-change-request 棄却フィードバックの executor へのルーティング

**根拠**: review-feedback-routing spec §10 で out-of-scope 化したまま。
実装レビュー側は inner-loop でルーティングしているが、test-change-request
側は棄却時に executor に何も伝わらない。

**変更案**:
- `%maybe-handle-test-change-request` で棄却時に **reviewer feedback を
  executor の次 turn の user message として挿入**(impl-review と同形)
- 既存 review-feedback-routing 設計の対称化

**期待効果**: executor が「なぜ test 追加が拒否されたか」を学習して
別アプローチに切り替えられる。

**コスト**: 小(設計対称、コード ~50 行)。1-day 規模。

---

## 中優先度: 構造的負債 / Operational

### 4. agent system prompt の tool 使用ガイダンス改善(#4-α)

**根拠**: 何度かの bench で観測 — agent が `fs-write-file` で .lisp 上書き
試行 → エラー("use lisp-edit-form")→ 1 turn 浪費。また `lisp-edit-form` の
`form_name` 指定でしばしばミス(例: `defclass simple-cache () not found`)。

**変更案**:
- system prompt の tool description に「`.lisp` / `.asd` 編集は最初から
  `lisp-edit-form` / `lisp-patch-form` を使う」と明示
- `form_name` の指定規約を明文化(defclass は class 名のみ、defmethod は
  specializer 含む等)

**期待効果**: 1-2 turn / step の節約。max-patches 制約下で地味に効く。

**コスト**: prompt 修正のみ。half-day。

---

### 5. agent への `--test-file` パス明示(#5)

**根拠**: bench5/6 で agent が `tests/main.lisp`(間違ったパス)を読みに行く
ケース観察。正しいパスは `--test-file` で渡されているが prompt に出ていない
可能性。

**変更案**:
- develop 経由の agent 起動時、初期 user prompt に「テストファイル: <絶対パス>」
  を明記
- 既存 `project-inventory` から推測させず、解決済みパスを宣言

**期待効果**: 1 turn / step の節約、ファイル名間違いによる tool-error 回避。

**コスト**: 小。agent initial prompt 1 行追加。

---

### 6. scaffold/planner が test defpackage に `:import-from` を pre-bake(#2)

**根拠**: planner-qualified-symbols は test 側を触らずに済ます方針だが、
代替策として「scaffold or planner が test の defpackage に必要な
`:import-from` を埋める」もある。

**変更案**:
- scaffold 時に `<system>` package を `:use` するか / `:import-from` の
  スタブを置く
- もしくは planner が出力する `symbols_to_export` を test defpackage に
  反映する hook

**期待効果**: #1 が機能している限り低優先だが、planner が忘れた場合の
backstop。

**コスト**: 中。scaffold 改修 + planner output 拡張。

---

## 低優先度: コード衛生 / Doc

### 7. cli.lisp / bench.lisp の formatter ノイズ cleanup

**根拠**: postmortem-logging Task 7 で `lisp-edit-form` が cli.lisp /
bench.lisp に `uiop/stream:` 等のサブパッケージ参照を撒いた。動作には
影響ないが style 一貫性を欠く。

**変更案**:
- `lisp-patch-form` で `uiop/stream:temporary-directory` →
  `uiop:temporary-directory`、`uiop/os:getenv` → `uiop:getenv`、
  `uiop/image:quit` → `uiop:quit` 等に戻す
- 一回りの cleanup commit

**コスト**: 小。1-2 hours。

---

### 8. CLI handler 自体の rove テスト追加

**根拠**: scaffold / postmortem-logging で観察された **clingon qualifier
regression**(getopt / make-option / make-command の `clingon:` プレフィックス
脱落)を構造的に防ぐため。

**変更案**:
- `tests/cli-main-test.lisp` を新設(または既存 test ファイルに合流)
- `(fix-command)` / `(bench-command)` / `(develop-command)` / `(scaffold-command)` が
  例外を投げず option list を返すことを assert
- option name 一覧の regression detect も組み込む

**期待効果**: 「pretty-print が package qualifier を落としても compile 時に
気付かないが runtime 起動で死ぬ」 class の bug を CI で catch。

**コスト**: 小。deftest 4-5 個。

---

### 9. `alt/` ディレクトリの整理

**根拠**: postmortem-logging final review で「repo 直下に `alt/` という
追跡されてない ディレクトリがある」と flag された。

**変更案**:
- 中身を確認、必要なら `.gitignore` に追加、不要なら削除

**コスト**: 5 分。

---

### 10. G3 (`:llm-request`) の redaction policy

**根拠**: postmortem-logging spec §10 で out-of-scope 化。opt-in なので
user 責任だが、API key 等が prompt に含まれる可能性は残る。

**変更案**:
- 別 spec: API key / 認証 token のパターン検出 → `***REDACTED***` 置換
- env / config で正規表現リスト指定可

**コスト**: 中。1-2 days。低優先度(opt-in なので即時リスクなし)。

---

### 11. `CL_HARNESS_LOG_LLM_REQUESTS` の falsy リスト拡張

**根拠**: 現状 `"" "0" "false" "FALSE"` のみ。`"no"` / `"off"` / 末尾空白
は truthy 扱い。

**変更案**:
- リストを `"" "0" "false" "no" "off"` に拡張、`equalp` で case-insensitive
  比較に
- 末尾空白 trim も検討

**コスト**: 5 分。低優先度(false-positive activation は stderr 警告 +
log 巨大化止まり)。

---

## 検証 / Methodology

### 12. fix / bench で develop と同等の review-policy をかける検討

**根拠**: 現状 `cl-harness:fix` には review-policy 概念がない。develop の
review-pipeline が pass-rate を向上させた可能性は bench3 で示唆された。

**変更案**:
- fix loop にも spec 生成 + plan review を導入する設計検討
- ただし fix の "失敗テスト → patch" シンプル契約を壊さないか慎重に判断

**コスト**: 大(設計 → 実装)。中優先度。

---

### 13. scaffold → develop → fix end-to-end benchmark suite

**根拠**: 以前 brainstorm で保留した案。現状 fix-bench と develop-bench は
独立。

**変更案**:
- `end-to-end-benchmarks/` を新設
- 1 task = goal + mutation(bug 混入)+ fix-issue を一体化
- pass-rate を「3 段全部通過」で測る

**コスト**: 大(fixture 設計 + bug 混入機構 + runner)。中優先度。

---

## bench cycle で観察された "成功条件"

bench4 → bench7 の累積で見えた、cl-harness が **特定 fixture を unblock**
するために必要だった要素:

1. **解像度の高いログ**(G1 + G2 + G3): どこで詰まったかが判別可能
2. **planner の qualified-symbol 遵守**: test の package shadow 問題回避
3. **十分な per-step patch budget**: 1 step で複数 form 追加が必要なケースの実態
4. **多段の retry 機構**: impl-review-retry / test-change loop / outer replan

これら 4 つが揃って初めて 104 が `:PASSED`(bench7)。逆に言えば、これらの
どれか 1 つが欠けると別 fixture では `:STUCK` が再発するし、新しい
failure mode が露呈する(bench7 の 102 が良い例)。

bench cycle の次の壁は **MOP/CL builtin の qualify**(#1-extended)と
**NAME-CONFLICT self-heal**(#3)を片付けると、102-counter-class が
unblock される見込み。

---

## 2026-05-23 bench-cycle 由来

bench-cycle skill による 102-counter-class N=1 run（:PASSED 完走）で
**内部に観察された 12 件の改善余地**。results doc:
`docs/benchmarks/results-2026-05-23-bench-cycle-102-counter-class.md`。

### 14. 102-counter-class の sibling no-exploration fixture 追加

**Source**: bench-cycle 2026-05-23, fixture(s) 102-counter-class
**Axis**: bench target

**観察**: step 0 で `needs_exploration=null` にもかかわらず explore phase が
8 turn × 14778 token を消費し `memo=""` `status=limit-exhausted` で終了。
explore phase の cost-benefit を A/B 測定する baseline がない。

**仮説**: 同一 fixture を「explore あり / なし」で実行できる pair があれば、
explore phase の実効価値を継続的に測定可能。現状は fixture ごとに 1 設定
しか持てない。

**変更案**:
- `develop-benchmarks/102b-counter-class-no-explore/` を追加
- `develop-task.json` に `"explore-required": false` を明示
- develop-bench runner が当該 field を読んで planner output を override
- 既存 102-counter-class はそのまま（baseline 維持）

**期待効果**: 同 fixture で「explore 有・無」の token / elapsed 差を直接
比較できる。explore phase 関連の改善（C1, C3 等）の effect size を
継続評価する material になる。

**コスト**: small + half-day（fixture 1 個追加 + runner の field 解釈）。

### 15. develop-task.json に expected-step-count / expected-replans 期待値 field

**Source**: bench-cycle 2026-05-23, fixture(s) 102-counter-class
**Axis**: bench target

**観察**: 観察された `step=4, replans=0` が「正しい設計か」を bench 自身が
宣言していない。将来 planner が同 fixture に対して step=8 を出した場合、
PASSED でも regression として検出する手段がない。

**仮説**: PASSED/STUCK の binary 判定では planner の "structural quality"
regression が見えない。期待値を fixture 側に書いておけば bench summary で
diff として可視化できる。

**変更案**:
- `develop-task.json` に optional な `"expected-step-count": 4`
  `"expected-replans-max": 0` を追加
- develop-bench summary で actual と diff を併記、PASSED かつ過剰乖離は
  warning として記録（exit code は変えない）

**期待効果**: planner regression が PASSED に紛れて見過ごされる確率を低減。

**コスト**: small + 1-day。

### 16. explore-end の memo を limit-exhausted 時に partial-findings で埋める

**Source**: bench-cycle 2026-05-23, fixture(s) 102-counter-class
**Axis**: log content

**観察**: step 0 の `explore-end status=limit-exhausted memo=""`。8 turn で
`fs-list-directory`, `fs-read-file` を計 7 回呼んでいるが、観察結果が
event log と memo のどちらにも要約として残らない。

**仮説**: explore agent が「memo にまとめる」step に到達できないまま budget
切れ。生 observation を構造化して捨てない仕組みがあれば次フェーズ
（planner / executor）が活用できる。

**変更案**:
- `explore-end` event に `partial-findings:
   {files_listed: [...], files_read: [...], symbols_seen: [...]}` を追加
- explore phase 中の `tool-result` から orchestrator が自動収集

**期待効果**: explore 失敗時の "0 → 1" 情報量確保。次フェーズが盲目スタート
しない。後続の analyzer（bench-cycle skill 等）も partial-findings を直接読める。

**コスト**: medium + 1-2 days（log writer + agent prompt の継承 hook）。

### 17. explore-action-error を構造化（parser / raw_excerpt fields）

**Source**: bench-cycle 2026-05-23, fixture(s) 102-counter-class
**Axis**: log content

**観察**: explore turn 1 で `explore-action-error message="top-level JSON
value must be an object"` のみ。何が parser を失敗させたかは G3 LLM 応答
（`explore-llm-response`）まで遡らないと不明。

**仮説**: LLM が code-fence + array を出力する failure mode は structured-output
系で頻発する。エラーから直接 raw excerpt と expected shape が読めれば prompt
調整 / parser 寛容化の判断が即可能。

**変更案**:
- `explore-action-error` に以下 fields を追加:
  - `parser`: parser identifier（例 `"json-tool-call-v1"`）
  - `raw_excerpt`: failed input の先頭 200 char
  - `expected_shape`: 期待形式の短い説明（例 `"single tool-call object"`）

**期待効果**: G3 を ON にせずとも parser 失敗の原因が log だけで判別可能。

**コスト**: small + half-day。

### 18. patch event に form_type / form_name / operation を追加

**Source**: bench-cycle 2026-05-23, fixture(s) 102-counter-class
**Axis**: log content

**観察**: 現状 `patch` event は `tool`, `file`, `diff` のみ。step 2/3 で
発生した「defgeneric 追加 → no applicable method → method 追加」パターン
は diff 文字列を grep しないと検出不能。

**仮説**: form-level metadata があれば「同一 step 内で defgeneric を追加
したのに defmethod が追加されていない」等の anti-pattern を rule で自動
検出可能になる。これらは既に `lisp-edit-form` の引数として渡されている。

**変更案**:
- `patch` event に以下 fields を追加:
  - `form_type`: `"defgeneric" | "defmethod" | "defclass" | ...`
  - `form_name`: 例 `"increment"` / `"reset-counter"`
  - `operation`: `"replace" | "insert_before" | "insert_after"`

**期待効果**: bench-cycle 解析の自動化基盤。"defgeneric without method" 等
の anti-pattern を rule ベースで炙り出せる。

**コスト**: small + half-day（cl-harness/src/orchestrator または patch
logger 側、引数を保持して emit するだけ）。

### 19. tool-error に category field を追加

**Source**: bench-cycle 2026-05-23, fixture(s) 102-counter-class
**Axis**: log content

**観察**: tool-error の `code=-32602` / `-32603` だけでは "policy violation"
と "filesystem not-found" の区別が困難。今回 step 0 で 2 種類の error
（`fs-write-file on .lisp` = policy / `tests/main.lisp does not exist`
= not-found）が同 step に出現した。

**仮説**: cross-fixture 分析では failure mode の度数集計が重要。category
が分かれば policy 違反系（agent prompt 改善で潰せる）と情報不足系
（fixture / runner 側の改善で潰せる）を別軌道で追跡可能。

**変更案**:
- `tool-error` event に `category` field を追加:
  - `"policy-violation"` / `"file-not-found"` / `"argument-error"` /
    `"internal-error"` / `"timeout"`
- cl-mcp 側の message から正規化 mapping、または cl-harness orchestrator
  が分類

**期待効果**: bench-cycle 横断で failure mode の発生率を分けて集計可能に
なる。改善 effort の振り分け先が見える化。

**コスト**: small + half-day。

### 20. clean-verify に failed_tests array を追加（verify と対称）

**Source**: bench-cycle 2026-05-23, fixture(s) 102-counter-class
**Axis**: log content

**観察**: `clean-verify` event keys は `failed, passed, status, ts, turn,
type` のみ。`verify` event とは違って `failed_tests` array を持たない。
今回は 0 issues で顕在化していないが、対称性を欠く。

**仮説**: 将来 integration check（全 test fresh-image 実行）が失敗した
場合、reason が即座に分からないと debug 不能。verify と同じ schema に
揃えるべき。

**変更案**:
- `clean-verify` を `verify` event と同じ JSONL schema に揃える
- `failed_tests: [{test_name, reason, source, ...}]` を含む

**期待効果**: 将来 clean-verify failure 時に同じツール / 同じ解析パスで
root cause を追える。

**コスト**: small + half-day。

### 21. ~~planner が needs_exploration=null/false を出した時 explore phase を skip~~ → 実装済 (2026-05-23, 別アプローチ)

**Status**: ✅ **実装済** — `docs/benchmarks/results-2026-05-23-21-followup-fresh-source-downgrade.md` 参照。

**当初観察の修正**: 元の前提（orchestrator が null/false を「run explore」
として処理）は誤り。`%execute-step` のゲートは既に `(and explore-fn needs
(not (eq :none needs)))` で null/`:none` を skip 設計。真因は planner が
fresh project の step 0 でも `:lightweight` を明示的に emit していたこと。

**採用解**: `prompt 改修`路線は LLM 遵守不安定で N=1 variance に埋もれる
ため revert。代わりに **`%fresh-source-surface-p` ヘルパー + 自動
downgrade** を `%execute-step` に実装。`<project-root>/src/` 配下に
substantive な `(def…` 形が一つもない時は planner の `:lightweight` /
`:deep` を `:none` に強制格下げし、`:explore-downgrade` event を log。

**確認された effect**（102-counter-class N=1, step 0 直接比較）:
- step 0 token: 21,963 → 9,206（**-58%**）
- step 0 elapsed: 77.0s → 38.6s（**-50%**）
- step 0 turns: 10 → 5

**残課題**: Bench 全体完走は別バグ #26 で保留。

---

**元の archive 内容（参考のため残置）**:

**観察**: step 0 で plan event の `steps[0].needs_exploration=null`
（step-start でも `needs_exploration=None`）にもかかわらず explore phase
が 8 turn × 14778 token 消費して `memo=""` で終了。develop 全体 token の
~30% が ここで蒸発している。

**仮説**: orchestrator（`src/develop/orchestrator.lisp` 相当）が
`needs_exploration is None` を「fall back to run explore」と解釈している。
explicit false でない限り走る default では、vague な fixture では常に
explore コストが発生する。

**変更案**:
- orchestrator で `(or step.needs-exploration nil)` を判定し、null / false
  なら explore phase を skip
- planner prompt 側でも「`needs_exploration` は true / false のいずれかを
  明示せよ」と要求
- 既存 fixture を re-bench して regression がないことを確認

**期待効果**: 今回の 102 fixture で step 0 から 14778 token 即削減（develop
全体の ~30%）。簡単 fixture では explore 0 化。

**コスト**: small-medium + 1-day（orchestrator 分岐 + planner prompt 修正
+ 全 fixture re-bench）。

### 22. explore parser をトップレベル array に寛容化 / agent prompt で single-object 明示

**Source**: bench-cycle 2026-05-23, fixture(s) 102-counter-class
**Axis**: implementation

**観察**: explore turn 1 で `top-level JSON value must be an object`。
G3 で確認した raw content は ```` ```json [ {tool_call}, {tool_call}, ...]
``` ```` 形式の配列。parser は object 期待で fail。1 turn 浪費。

**仮説**: LLM が複数 tool_call を array で返す failure mode は structured-output
系で頻発する。agent を責める以上に parser / prompt 側で吸収するのが堅い。

**変更案**: 二択（両方やってもよい）:
- (a) **parser 寛容化**: トップレベル array なら先頭要素を採用、または各
  要素を順次実行（batch mode）
- (b) **prompt 厳格化**: explore system prompt に「ALWAYS respond with a
  single top-level JSON object containing one tool_call」を明示

**期待効果**: explore 1 turn 浪費の回避。他 fixture でも同 failure mode
が再発する確率を削減。

**コスト**: small + half-day（parser または prompt のいずれか / 両方）。

### 23. explore phase の partial memo flush on limit-exhausted

**Source**: bench-cycle 2026-05-23, fixture(s) 102-counter-class
**Axis**: implementation

**観察**: explore budget 切れの瞬間に `memo=""` のまま phase 終了 → 次
フェーズ（planner / executor）に観察結果が伝わらない。今回は 8 turn の
explore がほぼ純粋なコストとして失われた。

**仮説**: explore agent は最後の turn で「memo を出力する」step に辿り着
けない設計。budget 切れ直前に強制的に observation を要約させる safety
net が必要。

**変更案**:
- explore 最終 turn（budget 残 1）に到達したら system message として
  「次の応答は memo を必ず出力せよ。tool_call 不可」を inject
- または explore 終了時に orchestrator 側で `tool-result` 履歴を簡易
  フォーマットして `partial_memo` フィールドに詰める（B-axis #16 と相補）

**期待効果**: explore が "0 情報" で終わるケースを撲滅。次フェーズが
context を活用可能に。

**コスト**: medium + 1-2 days（orchestrator 改修 + 既存 explore prompt
互換性）。

### 24. defgeneric+method 同時定義ヒントを agent prompt に追加

**Source**: bench-cycle 2026-05-23, fixture(s) 102-counter-class
**Axis**: implementation

**観察**: step 2 turn 3 で defgeneric increment 追加 → verify
`no applicable method for #<GENERIC-FUNCTION INCREMENT (0)>` → turn 4 で
method 追加 → pass。step 3 でも `reset-counter` で完全に同じ pattern
が再発（1 fixture 内 2 回）。各 1 turn 浪費。

**仮説**: agent system prompt に CL 固有のリマインダがなく、defgeneric
単独で test pass すると誤認している（または "1 turn 1 form" の慣性で
defmethod を別 turn に分けている）。

**変更案**:
- agent system prompt（`src/agent/system-prompt.lisp` 相当）に 1 段落:
  「CL では `defgeneric` を追加しただけでは method は存在しない。test が
  method dispatch を要求する場合は同一 turn 内で `defmethod` も追加せよ。
  `lisp-edit-form` を 2 回続けて呼ぶか、ファイルへの一連の patch を 1
  turn にまとめる」

**期待効果**: 102 step 2/3 でそれぞれ 1 turn 短縮（合計 ~2 turn × ~10s
= ~20s + ~3k token 削減）。同 pattern の future fixture でも効果。

**コスト**: small + half-day（prompt 1 段落 + 同 fixture re-bench）。

### 25. initarg/slot 対応のリマインダを agent prompt に追加

**Source**: bench-cycle 2026-05-23, fixture(s) 102-counter-class
**Axis**: implementation

**観察**: step 1 turn 3 で `make-counter` を `(make-instance ... :count v)`
利用に変更したが defclass slot に `:initarg :count` を付けず regression
（`TEST-MAKE-COUNTER-DEFAULT` を壊した: `Invalid initialization argument
:COUNT`）。turn 4 で fix。impl-review 4 件全て `:passed-first-try` で
このタイミングの regression は素通り。

**仮説**:
- agent prompt に initarg / slot 対応の注意がない
- impl-review prompt が「変更が既存 test を壊していないか」を明示的に
  check していない

**変更案**:
- agent system prompt に「`make-instance ... :initarg-name value` を書く
  ときは同 turn 内で対応する slot に `:initarg :initarg-name` を確認 /
  追加」を明示
- impl-review prompt の check 項目に「**全 existing test を破壊して
  いないか**」を追加（または impl-review が verify 結果を読んで判定）

**期待効果**: step 1 turn 3→4 の往復削減 + 他 fixture でも slot/initarg
ミスマッチを予防。

**コスト**: small + half-day（prompt 2 箇所修正）。

### 26. ~~subtask-summary が :REVIEW-REJECTED を未知 status として例外を投げる~~ → 実装済 (2026-05-23)

**Status**: ✅ **実装済** — `src/subtask-summary.lisp` の
`+supported-verification-statuses+` リストに `:review-rejected` を 1 行
追加し、`tests/subtask-summary-test.lisp` に positive test 1 件追加
(`make-subtask-summary-accepts-review-rejected`)。
コメントの「Mirrors DEVELOP-STEP-RESULT-STATUS」と整合。

End-to-end bench 完走による効果確認は LLM endpoint 不調（4 連続 I/O
timeout）で保留 — endpoint 復旧後に 102-counter-class re-bench で確認
すべき。

---

**元の archive 内容（参考のため残置）**:

**Source**: bench-cycle 2026-05-23 follow-up (#21 検証), fixture(s) 102-counter-class
**Axis**: implementation

**観察**: step 1 で impl-review が 2 回連続 reject → step-end status=
`review-rejected`, outcome=`exhausted` → develop loop が replan に進む際、
`subtask-summary` モジュールが以下の例外:
```
subtask-summary: unsupported :verification :REVIEW-REJECTED;
expected (:PASSED :GIVE-UP :LIMIT-EXHAUSTED :DIRTY-ONLY :ERROR)
```

**仮説**: `:REVIEW-REJECTED` は v0.4 で導入された step status だが
`subtask-summary` の許容 list には未追加。impl-review が exhausted で
reject に終わるケースは bench fixtures でまだ稀で、これまで顕在化して
いなかった。

**変更案**:
- `subtask-summary` モジュールの `:verification` 許容 list（恐らく ecase
  / member の式）に `:review-rejected` を追加
- もしくは `:review-rejected` を `:give-up` 同等として扱う mapping を
  入口で適用

**期待効果**: 102-counter-class の bench full-run が完走可能になり、
#21 の effect を end-to-end で測定可能に。他 fixture でも impl-review
exhaustion からの replan path が安定。

**コスト**: small。half-day（場所特定 + 1 行追加 + 既存テスト確認）。

---

## 2026-05-23 bench-cycle 由来 (103-fizz-buzz)

bench-cycle skill で 103-fizz-buzz N=1 を実行（:PASSED 完走、3 steps,
0 replans, 450.7s）。step 1, 2 が initial verify 即 pass で no-op に
なり、wall-clock の 85% が review pipeline LLM コール消費という観察。
results doc: `docs/benchmarks/results-2026-05-23-bench-cycle-103-fizz-buzz.md`。

### 27. 103b-fizz-buzz-large-n sibling fixture を追加

**Source**: bench-cycle 2026-05-23, fixture(s) 103-fizz-buzz
**Axis**: bench target

**観察**: 現状 103 fixture は実装が単純すぎ、planner の step 過剰分割
（step 1/2 は step 0 の patch で既に pass、no-op）の弊害が観測しにくい。

**仮説**: N>=100 のような stream output / 大きな list を扱う variant を
入れれば、planner の step 設計品質を観測しやすい fixture が増える。

**変更案**:
- `develop-benchmarks/103b-fizz-buzz-large-n/` を追加
- goal text: 「N=100 までを 1 行ずつ stdout に出力する `fizz-buzz`」
- test_source で大量出力 (e.g. captured stdout 文字列の長さ + 末尾行)
  を確認

**期待効果**: planner の step 設計 quality を測定可能な fixture が
追加され、bench-cycle 横断の signal になる。

**コスト**: small + half-day。

### 28. step-end event に initial_verify_passed boolean を追加

**Source**: bench-cycle 2026-05-23, fixture(s) 103-fizz-buzz
**Axis**: log content

**観察**: 103 step 1, 2 で initial verify が即 pass、agent loop は 0 turn
で抜けた。これを `turns=0` から推定したが、独立 field がなく解析側で
自動検出しにくい。

**仮説**: 「前 step の patch によって後続 step も既に成立した」状態を
専用フィールドで宣言できれば、planner の over-fragmentation を解析側で
度数集計可能。

**変更案**:
- `step-end` event に `initial_verify_passed: true|false` 追加
- 判定: turn=0 の verify event status=passed なら true
- `orchestrator.lisp` の step-end emit 箇所に 1 field 追加

**期待効果**: bench-cycle 解析で「実質 no-op だった step の比率」を
直接集計でき、planner 設計の品質 metric として使える。

**コスト**: small + half-day。

### 29. verify event を pre-verify / post-verify で区別

**Source**: bench-cycle 2026-05-23, fixture(s) 103-fizz-buzz
**Axis**: log content

**観察**: 現状はすべて `verify` type、turn 値で「初回 verify か patch 後 verify か」
を区別する。意味が違うものに同じ type を割り当てており、filter / 集計が
書きにくい。

**仮説**: 「step の最初に必ず走る verify」と「patch ごとの確認 verify」は
意味が違うので type で分離するべき。

**変更案**:
- event type を `pre-verify` (turn=0 の initial verify) / `verify`
  (patch 後) に分割
- 後方互換のため `verify` をそのまま残し、別 type を併用する案も可

**期待効果**: G1 解析で type-based filter が直接書ける。bench-cycle skill
の Python 側分析コードが簡潔になる。

**コスト**: small + half-day。

### 30. planner prompt に step 間 acceptance criteria 非重複 guidance

**Source**: bench-cycle 2026-05-23, fixture(s) 103-fizz-buzz
**Axis**: implementation

**観察**: 103 の plan で step 0 (test-fizz-buzz-n15, "all four output
categories") が step 1 (divisibility-only) と step 2 (non-divisible) の
test を test レベルで subsume → step 1/2 は initial verify で即 pass、
no-op。

**仮説**: planner system prompt に「各 step の deftest は前 step の test
が既に保証する事象を再確認しないこと」を明示すれば、独立した
acceptance criterion 単位の分割になる。

**変更案**:
- `+default-planner-system-prompt+` および `prompts/planner.md` の Rules
  セクションに 1 行追加:
  > Each step's test_source must check a behavior NOT already implied
  > by earlier steps' tests. If you can't think of one, the previous
  > step is the only step you need.

**期待効果**: 103 のような trivial fixture で no-op step が無くなり、
wall-clock 短縮（impl-review LLM call が無駄に発火しなくなる）。他
fixture でも planner の冗長分割を抑制。但し過去（#21 関連）の experience
通り、prompt-only fix は LLM 遵守不安定。effect は確認 bench 必須。

**コスト**: small + half-day（prompt 1 段落 + 1 fixture re-bench）。

### 31. ~~trivial-task path: review pipeline の short-circuit~~ → 一部実装済 (2026-05-24)

**Status**: ✅ **部分実装** — `:review-policy :light` を追加。当初設計
（spec + plan-review + tests-review 全部 skip）は 103-fizz-buzz の
実 bench で **impl-review が develop-spec=nil 時に strict-reject に
default する**ことが判明したため改訂。最終 semantics:

| review-policy | spec | plan-review | tests-review | impl-review | test-change |
|---|:-:|:-:|:-:|:-:|:-:|
| `:none` | ❌ | ❌ | ❌ | ❌ | ❌ |
| **`:light`** | ✅ | ❌ | ❌ | ✅ | ✅ |
| `:auto` | ✅ | ✅ | ✅ | ✅ | ✅ |

**Effect**: 2 LLM call (plan-review / tests-review) 削減見込み。実 bench
での wall-clock 計測は今日の LLM endpoint 不安定 + N=1 variance で
inconclusive。endpoint 安定時の再 bench でクロスチェック推奨。

**実装ファイル**: `src/orchestrator.lisp` (`%plan-tests-review-enabled-p`
helper), `src/state.lisp` (`+supported-review-policies+` 拡張)、
test 2 件追加 (`tests/orchestrator-test.lisp`)。

---

**元の archive 内容（参考のため残置）**:

### 31-archive. trivial-task path: review pipeline の short-circuit

**Source**: bench-cycle 2026-05-23, fixture(s) 103-fizz-buzz
**Axis**: implementation

**観察**: 103 で wall-clock 450.7s のうち per-step 実行は 49.2s、残り
~400s が review pipeline (spec 生成 + plan-review + tests-review +
impl-review × 3) の LLM 呼び出し。実 work の **9 倍以上のオーバーヘッド**。

**仮説**: goal text と plan が十分単純な場合、review pipeline の一部 /
全部を省略して agent loop に直行できれば trivial fixture で 30-50%
wall-clock 削減。

**変更案**:
- `cl-harness:develop` に `:review-policy :light` mode を追加
- `:light` は spec 生成・plan review・tests review をスキップ、impl-review
  のみ残す
- もしくは heuristic で goal-text 文字数 / plan step 数 < N の場合に
  自動 light モード降格

**期待効果**: 100-greet / 101-double / 103-fizz-buzz 等の trivial fixture
で wall-clock 30-50% 短縮見込み。複雑 fixture（102+, 104+）には影響なし。

**コスト**: medium + 1-2 days（mode 追加 + heuristic 設計 + 既存テスト
維持 + 全 fixture re-bench で regression 確認）。

---

## 2026-05-24 由来: LLM endpoint pathological hang 対策

#31 の検証 bench 中に観察された LLM chat completion hang を分析した
結果（G3 ログ解析）、以下の pattern が判明:

- endpoint (e.g. `/models`) は終始 200 OK で応答
- 但し `/v1/chat/completions` で特定 generation が **pathological に
  長くなり、応答 timeout までハング**
- 兆候: ハング直前の turn で response token 数が普段の 2 倍、latency
  が 10 倍に急上昇（103-fizz-buzz step 1 で turn 11: 3870 tokens /
  14.2s、turn 12: 11128 chars 送信後無応答）
- turn 1 で `JSON decode failed: #\L fell through ECASE` の action-error
  も観察（LLM が prose / 説明文を出力始めた兆候）

cl-harness 側で打てる 4 つの対策を以下に追加。

### 32. ~~per-request timeout を短く + 設定可能化~~ → 実装済 (2026-05-24)

**Status**: ✅ **実装済**:
- `+default-llm-read-timeout-seconds+` を 600 → 180 (3 min) に短縮
- `default-llm-transport` に `:read-timeout` kwarg 追加
- `make-openai-provider` に `:read-timeout` kwarg 追加（per-provider
  override、custom transport との priority も明確化）
- CLI (`develop` / `fix` / `bench`) に `:read-timeout` kwarg を expose
- `tests/model-test.lisp` に `openai-provider-accepts-read-timeout-kwarg`
  test 追加 (460 passed)

実 effect の確認は別 bench で。

---

**元の archive 内容（参考）**:

### 32-archive. per-request timeout を短く + 設定可能化

**Source**: bench-cycle 2026-05-24 #31 検証, fixture(s) 103-fizz-buzz
**Axis**: implementation

**観察**: dexador の default read-timeout（~5 分推定）まで chat
completion が無応答で待ち続け、bench 全体の wall-clock を著しく
浪費。早期に fail させて retry できれば全体所要時間を圧縮可能。

**仮説**: 特定 generation だけ hang するので「30s 程度で打ち切り
→ retry」のほうが全体期待値が小さくなる（LLM の通常応答が 1-15s 程度
なので 30s 設定で false positive はほぼゼロ）。

**変更案**:
- `make-openai-provider` に `:read-timeout` パラメータ追加（default
  30s、現状 default は dexador 任せ）
- `complete-chat` 経由で dexador 呼び出しに `:read-timeout` を渡す
- CLI / develop / fix kwargs にも expose
- 既存 retry-p フラグと協調: timeout error は automatic retry の対象に

**期待効果**: hang した generation が ~5 分 → ~30 秒で fail-fast。
bench wall-clock 大幅圧縮。

**コスト**: small + half-day。

### 33. ~~per-request max_tokens を明示~~ → 実装済 (2026-05-24)

**Status**: ✅ **実装済**:
- `make-openai-provider` の `:max-tokens` default を nil → 8192 に変更
  （pathological generation cap、~2x typical legitimate response 4k）
- 明示的に nil を渡せば従来通り server default を使う
- `tests/model-test.lisp` に `openai-provider-default-max-tokens-is-8192`
  test 追加 (460 passed)
- 既存テストは backwards-compat 確保（明示 `:max-tokens` 32 を渡している
  test も問題なし）

実 effect の確認は別 bench で。

---

**元の archive 内容（参考）**:

### 33-archive. per-request max_tokens を明示

**Source**: bench-cycle 2026-05-24 #31 検証, fixture(s) 103-fizz-buzz
**Axis**: implementation

**観察**: bench 中の hung 直前 turn で response が普段の 2 倍長
（3.87k tokens）。stop 条件に達せず冗長 mode に陥ったまま hang した
可能性。

**仮説**: model に明示的 `max_tokens` を渡せば冗長 mode に入っても
有限時間で打ち切られる。tool_call 1 回相当なら 2k tokens 程度で十分。

**変更案**:
- `make-openai-provider` の `:max-tokens` を default 2048 程度に
  設定（現状 nil / endpoint default 任せ）
- `complete-chat` request body の `max_tokens` field を必ず設定
- CLI / develop / fix の `:max-tokens` kwargs 経路を確認 / 整理

**期待効果**: pathological generation も `max_tokens` で抑制 →
hang する確率が下がる、または hang しても有限時間で完了。

**コスト**: small + half-day。

### 34. ~~conversation reset between steps~~ → 実装済 (2026-05-24, reinterpretation)

**Status**: ✅ **実装済** (reinterpretation):

調査で「**step 間 reset は既に実装済**」（`run-agent` が step ごとに
fresh `agent-state` + fresh `messages` を構築）と判明。観察された
hang は **step 内 turn 12 / ~2,800 token prompt** で発生していた
が、in-step compaction 閾値 `max-context-tokens` は default 50,000
（128k-context model 向け設定）で、user の local LLM 環境では桁外れ
に緩く一度も発火しなかった。

そこで **#34 を「in-step compaction 閾値を実態に合わせて下げる +
CLI exposed」と再解釈**して実装:
- `make-default-limits` の `max-context-tokens` を 50,000 → 4,000
  に変更
- `cl-harness:develop` に `:max-context-tokens` kwarg を expose
  （per-run override 可能）
- `run-limits-default-max-context-tokens` test を新 default に更新
- 460 passed

実 effect の確認は別 bench で。

---

**元の archive 内容（参考）**:

### 34-archive. conversation reset between steps

**Source**: bench-cycle 2026-05-24 #31 検証, fixture(s) 103-fizz-buzz
**Axis**: implementation

**観察**: hang した turn 12 の prompt は 25 メッセージ・11k 文字。
step 1 で context が積み上がった結果と推測される。

**仮説**: step 間で conversation を全 reset すれば prompt 長を抑制
できる。step は独立性が高い（test name / issue / patch context は
それぞれ違う）ため、prior turns を持ち越す必然性は低い。

**変更案**:
- `%execute-step` で run-fn 呼び出し時に conversation history を
  reset
- 但し step 間で必要な context（前 step の patch summary 等）は
  別 channel（issue prefix 等）で渡す
- 既存 run-agent の context 構築フローと比較して differential を見極め

**期待効果**: 各 step 開始時の prompt が小さく保たれ、turn が進んでも
context overflow 寸前まで膨らみにくい。

**コスト**: medium + 1-2 days（既存 agent loop の context 設計を
見極めて変更、regression テスト必須）。

### 35. response prefix sanity check + early retry

**Source**: bench-cycle 2026-05-24 #31 検証, fixture(s) 103-fizz-buzz
**Axis**: implementation

**観察**: 103-fizz-buzz の bench で `JSON decode failed: #\L fell
through ECASE expression. Wanted one of (#\" #\- #\0 ... #\{ #\[ ...)`
の action-error が turn 1 で発生。LLM が JSON でなく prose を返した
兆候。

**仮説**: 1 文字目が JSON 開始トークンでない応答は構造化失敗確定なので、
最後まで読まずに即座に retry すれば早期失敗できる。streaming response
では特に有効。

**変更案**:
- response の最初の non-whitespace 文字を読んだ時点で「`{` / `[` /
  `"` / 数字 / `t` / `f` / `n`」のいずれでもなければ即 abort
- `complete-chat` 側で structured-output 期待時のみ active な
  prefix-validator option
- abort 後は automatic retry に流す（retry-p フラグと協調）

**期待効果**: pathological response (prose 開始) を最後まで読む
無駄を排除。tail-latency 圧縮。

**コスト**: medium + 1-2 days（streaming-response の前処理層追加 +
非 streaming パス互換性確保）。

---

## 2026-05-24 bench-cycle 由来 (104-cache-simple)

bench-cycle skill で 104-cache-simple を N=1 実行（:PASSED 完走、3
steps, 0 replans, 475.5s）。今日の最新 default (`#34` max-context-tokens
4000 + `#33` max-tokens 8192 + `#32` read-timeout 180s + `#21` explore
downgrade + `#31` light review-policy 利用可能 / 今回は :auto) で初の
104 clean PASSED。results doc:
`docs/benchmarks/results-2026-05-24-bench-cycle-104-cache-simple.md`。

### 36. 104b-cache-concurrent sibling fixture 追加

**Source**: bench-cycle 2026-05-24, fixture(s) 104-cache-simple
**Axis**: bench target

**観察**: 104 は単純な single-thread cache で agent が安定動作。max
prompt 1.7k token 未満で compaction も不要。より複雑な fixture が
不足。

**仮説**: concurrent / threadsafe 要件を入れた variant があれば mutex
/ atomic 等の design choice を含むより重い fixture になり、context
hoarding や hang region の挙動を観測しやすくなる。

**変更案**:
- `develop-benchmarks/104b-cache-concurrent/` 追加
- goal text: 「`bordeaux-threads` で thread-safe な cache。複数 thread
  からの concurrent put/get を破綻なく扱う」
- test_source で並行 access (2-4 thread × 1000 ops) を確認

**期待効果**: thread-safety 系設計判断を観測可能な fixture が増える。
context-heavy 状態で compaction や hang の挙動も観測しやすい。

**コスト**: small + half-day。

### 37. evolved-failures event の追加

**Source**: bench-cycle 2026-05-24, fixture(s) 104-cache-simple
**Axis**: log content

**観察**: 104 step 1 で initial verify が `CACHE-PUT undefined`、turn 3
patch 後 verify が `CACHE-GET undefined` と reason が evolve。同 test
name (`TEST-CACHE-PUT-AND-RETRIEVAL`) で fail reason が変化することは
「前 patch が effective + 追加 work 必要」状態の暗黙 signal だが、log
では直接示されない。

**仮説**: step 内で fail reason が evolve したケースを independent
event として log すれば、bench-cycle 解析側で「step が複数の implicit
acceptance criteria を内包している → 分割すべき」を rule で自動検出可能。

**変更案**:
- orchestrator の `%execute-step` 内で post-verify failed_tests を
  前回 verify failed_tests と比較
- test name が同じだが reason が異なるとき `:evolved-failure` event
  を emit
- fields: `step_index`, `test_name`, `prior_reason`, `current_reason`,
  `turn`

**期待効果**: 「step が複数 acceptance criteria を内包している」状態を
自動検出。planner の step 設計 quality metric として利用可能。複数
fixture (102, 104) で recurring pattern なので effect 範囲広い。

**コスト**: small + half-day（diff 比較 + event emit）。

### 38. ~~agent prompt に「test の全 symbol 1 turn 内」ヒント追加~~ → 実装済 → **削除済 (2026-05-24)、N=10 paired で net-negative 確定**

**Status**: ❌ **削除済 (2026-05-24)** — N=10 fixed-plan paired bench で net-negative が
確定したため、`src/agent.lisp` の system-prompt から "Patching guidance" 段落を
削除。`tests/agent-test.lisp` の test も "不在を pin" する形に反転
(`system-prompt-omits-patching-guidance`)。

N=10 paired bench 結果
(`docs/benchmarks/results-2026-05-24-38-paired-n10-104b.md`):

| Metric | OFF | ON | Δ |
|---|---:|---:|---:|
| Pass rate | 9/10 (90%) | 7/10 (70%) | -20pt |
| Mean wall-clock | 272s | 305s | +12% |
| **Step 1 mean tool-errors** | **1.4** | **3.2** | **+128%** |
| #45 limit fired | 0 | 1 | — |

- **全 10 trial で ON ≥ OFF (tool-errors)**: variance ではなく系統的 effect
- **ON trial 10 で #45 max-consecutive-failed-patches 初発火**: #38 が patch
  die-spiral を引き起こす direct evidence
- どの ON trial でも #38 directive 不遵守 (依然 incremental put→get pattern)

仮説: Qwen3.6 は "implement ALL in SAME patch" を理解はするが workflow は変えず、
代わりに **prompt の "noise" effect** で各 turn の出力品質が劣化 (JSON parse /
token-match の reject 増加)。

**教訓**:
1. Prompt-level 改善は paired empirical test なしで evaluate できない
2. "もっともらしい hypothesis" でも N=10 で net-negative が出ることがある
3. #46 (fixed-plan paired infrastructure) なしには この検証が不可能だった



**Status**: ✅ **実装済** — `src/agent.lisp` の `system-prompt` 関数
に新セクション "Patching guidance" を追加（全 policy mode で共通）:

> Before issuing a patch, READ the failing test and enumerate every
> symbol it references (functions, classes, accessors, slots,
> constructors). If the test exercises multiple symbols (e.g. `make-x` +
> an accessor, defclass + its constructor, `cache-put` + `cache-get`),
> implement ALL of them in the SAME patch rather than adding them one
> at a time. This avoids `patch -> verify-fail with NEW missing symbol
> -> patch -> verify` cycles that burn turn budget without making
> progress.

`tests/agent-test.lisp` に `system-prompt-includes-patching-guidance`
test 追加 (全 3 policy mode で wording を pin)。461 passed.

実 effect 確認は別 bench で（102 / 104 が candidate）。

---

**元の archive 内容（参考）**:

### 38-archive. agent prompt に「test の全 symbol 1 turn 内」ヒント追加

**Source**: bench-cycle 2026-05-24, fixture(s) 104-cache-simple
**Axis**: implementation

**観察**: 104 step 0 で defclass → verify-fail (`MAKE-CACHE undefined`)
→ make-cache 追加 → pass。同 step 1 で cache-put → verify-fail
(`CACHE-GET undefined`) → cache-get 追加 → pass。**「test に出る symbol
群を 1 turn でまとめずに 1 つずつ追加 → 都度 verify 待ち」pattern が
2 step 連続で観察された。102 step 0 でも同 pattern (defclass +
make-counter)**。

**仮説**: agent system prompt に「test を読んで symbol を enumerate し
1 turn で全部 patch」せよと明示すれば、structure+constructor /
put+get 等の依存セットを 1 patch で済ませられる。

**変更案**:
- agent system prompt（`src/agent/system-prompt.lisp` 相当）に 1 段落:
  > When the test exercises multiple symbols (`make-x` + `x-accessor`,
  > `cache-put` + `cache-get`, defclass + its constructor), add **all of
  > them in the same lisp-edit-form / lisp-patch-form turn** instead of
  > waiting for verify to reveal each missing one. Read the test
  > carefully to enumerate every symbol it references before patching.
- backlog #24 (`defgeneric + method 同時定義`) と類似 pattern の
  generalization。並列扱いで OK。

**期待効果**: 104 step 0/1 + 102 step 0 等で 1-2 turn 短縮。複数 fixture
で recurring なので effect 範囲広い。

**コスト**: small + half-day（prompt 1 段落 + fixture re-bench）。

### 39. impl-review-stage で「test の全 symbol カバー」明示 check

**Source**: bench-cycle 2026-05-24, fixture(s) 104-cache-simple
**Axis**: implementation

**観察**: 104 step 0 で 1 patch 後 verify-fail の reason が `MAKE-CACHE
undefined`。test を読めば「make-cache を呼んでいる」と分かるはずだが
agent は defclass で完了したつもりに。impl-review (`:auto` / `:light`
で keep される) が catch すべきだが現状は test の symbol enumeration
を明示的 check 項目に持たない。

**仮説**: impl-review prompt に「test source の全 symbol が defined か」
を明示的 check 項目として追加すれば、incomplete impl を early reject
できる。

**変更案**:
- `src/review.lisp` の `review-development-artifact` に渡される
  impl-review prompt の check 項目に追加:
  > Does the implementation define every symbol the test references?
  > Walk through the deftest body and enumerate.
- reject 時の feedback で `missing: X, Y` を具体的に返す

**期待効果**: incomplete-impl pattern を impl-review が早期 catch。但し
impl-review LLM call 自体は cost なので effect / cost trade-off は
measure 必要（#38 prompt 変更が成功すればこの review check は不要に
なる可能性もある）。

**コスト**: medium + 1 day（prompt 修正 + bench で reject rate 観察）。

---

## 2026-05-24 bench-cycle 由来 (102-counter-class + 104-cache-simple, #38 verification cycle)

bench-cycle で #38 (patching-guidance) の empirical effect 測定を試みた結果、両 fixture とも
agent loop に到達せず measurement 不能。但しその過程で 2 件の latent bug を発見・修正、
さらに今回の failure pattern から 5 件の新規 backlog 候補を抽出。

**実装済 (本 cycle 副産物)**:
- spec-generator が array-of-objects JSON shape を accept できるよう拡張 (`src/review.lisp`)
- CLI の max-tokens 転送で nil が #33 の 8192 default を override してしまう bug を修正
  (`src/cli.lisp` fix/bench/develop 3 か所、`apply` 経由で nil 時 kwarg 省略)

results doc: `docs/benchmarks/results-2026-05-24-bench-cycle-102-counter-class-104-cache-simple.md`

### 40. ~~complete-chat: empty content / http-client-error 時の透過的 retry~~ → 部分実装済 (2026-05-26)

**Status**: ✅ **empty content portion 実装済** — `src/model.lisp` の
`chat-parse-response` で content 空 / NIL の時に `model-error :kind :empty-content`
を raise する。 `+retriable-reasons+` に `:empty-content` 追加で 1 回 retry 発動。

`src/agent.lisp` の `step-turn` も refactor: `%complete-chat-with-logging` 呼び出しを
`handler-case` で wrap、 `:empty-content` model-error は legacy give-up + reason path
にあわせて translate (既存 `step-turn-with-empty-content-yields-give-up-empty-content`
test の semantics 維持)。

tests: 3 件追加
(`chat-parse-response-extracts-content-and-usage` 拡張 with `:empty-content` cases,
`complete-chat-retries-on-empty-content` (transport stub: 1st 空 → 2nd 成功で recover),
`complete-chat-empty-content-retry-can-be-disabled` (retry-p NIL で即 fail))。
485 passed.

直近 #50b bench で観測された **2 件の Qwen sampling failure** (102-trial2 max-action-
parse-errors / 104-trial1 planner-error JSON decode) のうち、 後者 (planner-error は
complete-chat 経由) が 1 回 retry で recover 可能になる。

http-client-error portion は **未実装** (transient 性 borderline、 ある程度様子見)。
別途 bench で出現したら再評価。

**元 entry**:



**Source**: bench-cycle 2026-05-24, fixtures 102-counter-class / 104-cache-simple
**Axis**: cl-harness 実装

**観察**: gpt-oss-20b (Groq) を reasoning model として使う develop 連続 LLM 呼び出しで
sporadic に以下が発生:
- review LLM call が `content=""` を返却 → `review JSON decode failed: end of file`
- agent turn-1 LLM call が HTTP client error を返却 → develop-result `:STATUS :ERROR`

いずれも非決定的で、同 prompt の直接呼び出しは 5/5 成功するが workflow 中ではしばしば失敗。

**仮説**: model server 側の transient flakiness。1 回の自動 retry で recoverable な
ケースが多い。現状の retry layer は HTTP-status-non-200 や timeout は拾うが、
status=200 + content="" や transport-level error の分類は再試行に流れない。

**変更案**:
- `complete-chat` の retry classifier に `:empty-content` を追加 (status=200 + content="" の時)
- `:http-client-error` を transient と分類して 1 回 retry
- 既存 #35 (response prefix sanity check) と統合検討 — どちらも「無効応答 → 即 retry」

**期待効果**: bench-cycle で empirical 測定が完走する確率を上げる。reasoning model 利用時
の usability が大幅に改善。

**コスト**: medium + 1-2 days (classifier 拡張 + retry-budget 管理 + #35 と統合)。

### 41. planner test stub: 未定義 helper (exported-symbols 等) を含めない

**Source**: bench-cycle 2026-05-24, fixtures 102-counter-class (v4) / 104-cache-simple (v3)
**Axis**: cl-harness 実装 (planner prompt)

**観察**: 両 fixture の step-0 で planner が生成した test に
`(exported-symbols :package)` を呼ぶ assertion が含まれていたが、fixture には
`exported-symbols` helper が定義されていない。verify は `EXPORTED-SYMBOLS is undefined`
で失敗 → agent が turn-1 でこの helper を実装するか test を rewrite するかの判断を
迫られ、無駄な複雑性が増える。

**仮説**: planner prompt が「test 内で標準 CL 関数のみ使え」「未定義 helper を assume するな」
と明示していない。planner LLM が「test 風」の syntactic sugar を勝手に発明している。

**変更案**:
- `src/planner.lisp` の test-generation prompt に明示:
  > Tests must use only standard CL functions and symbols defined in the project's
  > main package. Do NOT invent helper functions like `exported-symbols`. To check
  > exports, use `(find-symbol "NAME" :pkg)` and verify external status manually.
- regression test: planner output に `exported-symbols` 等の未定義 symbol が含まれない確認

**期待効果**: step-0 で「helper を実装するか test を rewrite するか」の無駄判断を回避。
複数 fixture で stable に step-0 を passable に。

**コスト**: small + half-day (prompt 修正 + planner-test 更新)。

### 42. plan-review phase JSONL event を追加 (MAX-REVIEW-REPLANS の理由可視化)

**Source**: bench-cycle 2026-05-24, fixture 104-cache-simple (v4)
**Axis**: log content

**観察**: 104 v4 が `:LIMIT-EXHAUSTED :MAX-REVIEW-REPLANS` で死亡したが、develop-level
JSONL が空 (file 自体不存在)。理由: develop の logger は plan-review phase 通過後に
open される設計のため、plan review で限界到達した時の reject feedback が記録されない。

**仮説**: plan review 用の logger を pre-emptively 開けば、reject feedback が log 化され、
何が問題で review-replans を消費したかが diagnose 可能になる。

**変更案**:
- `src/orchestrator.lisp:%plan-with-review` で logger を即時 open するか、
  per-call の `plan-review` event を別 sink (例: stderr / 専用 file) に emit
- event fields: `revision_count`, `decision_status`, `feedback_excerpt`, `replan_remaining`
- LIMIT-EXHAUSTED on MAX-REVIEW-REPLANS 時は最後の reject feedback を summary に含める

**期待効果**: 「plan review で何が拒否されたか」を post-hoc に確認可能に。bench-cycle
diagnose 効率が大きく改善。

**コスト**: small-medium + 1 day (logger lifecycle 整理 + event schema 拡張 + test)。

### 43. CLI default の max-tokens を 8192 (model.lisp default と integration)

**Source**: bench-cycle 2026-05-24, 全 fixture (本 cycle で fix 済)
**Axis**: cl-harness 実装

**観察**: `src/cli.lisp` の develop/fix/bench は `max-tokens` を kwarg として受け取るが
default が nil、それを `:max-tokens nil` として `make-openai-provider` に forward すると
#33 で設定した `(max-tokens 8192)` default を override。結果として CLI 経由で
reasoning model を使うと content="" が頻発した。

**今回の応急処置**: 3 か所で `apply` + `(when max-tokens (list :max-tokens max-tokens))`
パターンに変更し、CLI 側 nil 時は kwarg を省略するよう修正済。

**未対応**: 同パターンの latent bug が他 kwarg にも存在する可能性
(`reasoning-effort`, `extra-body`, `read-timeout` 等の現在 default nil のもの)。
明示的 nil で opt-out したいケースと未指定で fallback したいケースの区別が
contract 上曖昧。

**仮説**: kwarg forward の意図を 1 箇所で正規化 — 例えば cli helper
`%provider-kwargs-from-cli` を導入して「nil = 未指定」を明示的に扱う。

**変更案**:
- CLI helper を 1 関数に集約
- `make-openai-provider` の docstring で「nil = explicit opt-out, missing = default」
  を明示
- regression test: CLI-via-bench が reasoning model で content を返すこと
  (provider mock で検証可)

**期待効果**: 同種 latent bug の再発防止。reasoning-effort 等の今後の追加 kwarg も
safe に扱える。

**コスト**: small + half-day (helper extraction + docstring + regression test)。

### 44. bench-cycle driver template: max-tokens 明示と reasoning-effort 制御

**Source**: bench-cycle 2026-05-24, 全 fixture
**Axis**: bench target

**観察**: bench-cycle skill の driver.lisp.template が `develop` を呼ぶ時、
`:max-tokens` も `:reasoning-effort` も指定していない。reasoning model 利用時に
content="" / http-client-error の遭遇率が高い。driver で明示的に control したい。

**仮説**: driver template が `:max-tokens 16384` と `:reasoning-effort "low"` を
明示すれば、reasoning model でも completion-token に十分な budget が確保され、
sporadic な empty-content failure を抑えられる。

**変更案**:
- `.claude/skills/bench-cycle/templates/driver.lisp.template` の `cl-harness:develop`
  呼び出しに `:max-tokens 16384 :reasoning-effort "low"` を追加
- skill argument に `--reasoning-effort low|medium|high` を追加 (default low)

**期待効果**: bench-cycle が reasoning model でも安定して完走するように。
empirical 測定の S/N 比改善。

**コスト**: small + 1 hour (template 編集 + skill 引数追加)。

### 45. ~~agent patch が `ok=False` で連続する場合の早期 give-up~~ → 実装済 (2026-05-24)、empirical effect は variance に埋もれ未確認

**Status**: ✅ **実装済 (fd02eaa)** — `run-limits` に `max-consecutive-failed-patches`
(default 3) を追加、`agent-state` に `consecutive-failed-patches` streak counter を
追加。`handle-tool-call` で source-mutating tool の `isError=true` 時に increment、
success 時に reset。`check-limits` で streak が limit に達したら
`:limit-exhausted` (`limit-hit :max-consecutive-failed-patches`) を返す。

tests: 2 件追加 (TDD)。cl-harness/tests 464 passed.

**Empirical effect (102/103/104 × N=3 verification on fd02eaa)**:
- Total wall-clock: 9766s → 6362s (-35%)
- Pass rate: 4/9 (44%) → 6/9 (67%)
- >2000s pathological runs: 3 → 0
- **但し `:MAX-CONSECUTIVE-FAILED-PATCHES` 発火は 0/9** — 改善は variance / 他要因 (
  spec-generator robustness + CLI max-tokens fix の波及) の可能性。
- max consecutive failed patches observed in any step: 3 (但し step 全体が PASSED に
  軟着陸し、新 limit fire せず)
- 真の causation は fixed-plan paired bench (#46) 実装後に再評価

詳細 doc: `docs/benchmarks/results-2026-05-24-45-verification-102-103-104.md`

**元 entry**:



**Source**: bench-cycle 2026-05-24, fixture 102-counter-class (Qwen3.6 v3 run)
**Axis**: cl-harness 実装

**観察**: 102 の plan 2 / plan 3 で agent が出力した patch が 3-5 連続で `ok=False` (parinfer
auto-repair / token-match で reject)。失敗 patch ごとに verify が COMPILE-FILE-ERROR を返し、
agent はそれを修正しようと更に malformed patch を出す悪循環。最終的に :MAX-PATCHES exhaustion。

**仮説**: `lisp-edit-form` / `lisp-patch-form` が連続して `ok=False` を返したら「agent の patch
戦略がそもそも崩壊している」signal なので、早期に :GIVE-UP に流したほうが他 step の budget を
温存できる。

**変更案**:
- orchestrator で連続 `ok=False` patch 数を track
- N (例: 3) 連続したら次 turn で `give_up` finish を agent に強制 OR step を :limit-exhausted で終了
- tool-error feedback に「your last 3 patches failed structural validation; consider giving up」
  hint を追加

**期待効果**: pathological patch 連発時の wall-clock 節約。multi-step plan の場合 step 0 の浪費を
抑え、後続 step の budget を確保。

**コスト**: small + half-day (counter + early-termination + regression test)。

### 46. ~~fixed-plan paired bench infrastructure (planner 確定化)~~ → core API 実装済 (2026-05-24)

**Status**: ✅ **core API 実装済** — `develop-task.json` に optional
`predefined_plan` array を追加、`cl-harness/src/develop-bench:develop-task` に
`predefined-plan` slot 追加、`load-develop-task` が parse、
`cl-harness/src/planner:parse-predefined-plan` 公開関数でJSON → plan-step list 変換、
`cl-harness/src/orchestrator:develop` および `cl-harness/src/cli:develop` に
`:predefined-plan` kwarg 追加、`%plan-with-review` を bypass (replan は従来通り
planner-fn 使用、replan も止めたければ `:max-replans 0`)。

tests: 6 件追加
(`parse-predefined-plan-converts-hashtable-list-to-plan-steps`,
`parse-predefined-plan-signals-on-non-list-input`,
`parse-predefined-plan-accepts-empty-list`,
`load-develop-task-defaults-predefined-plan-to-nil`,
`load-develop-task-parses-predefined-plan`,
`develop-with-predefined-plan-bypasses-planner-fn`)。470 passed.

**残 follow-up**:
- bench-cycle skill の predefined plan fixture variants (multi-symbol step / single-symbol step)
- ON / OFF × N=3 paired bench script を skill に追加
- `predefined_plan` を持つ実 fixture (例 `104b-cache-simple-paired`) を追加

これらは #46 の "infrastructure" を使う側 (skill / fixture / bench script) の話で、
本 commit は core API のみ。実 effect 測定の paired bench は次 cycle で実施可能。

**元 entry**:



**Source**: bench-cycle 2026-05-24 paired #38 on/off run
**Axis**: bench target

**観察**: paired #38 on/off bench で同 fixture (104-cache-simple) でも planner が 3 種類の異なる
plan を生成 (3 steps×1-sym / 3 steps×multi-sym step1 / 1 step×implicit multi-sym)。
agent 行動の controlled comparison が不可能になり、prompt 変更の empirical effect が高 variance に
埋もれた。

**仮説**: planner の出力を fixture 側で predefined plan として与えれば (planner を skip)、
agent 段階の prompt 変更 (#38 のような) を pure に paired evaluation できる。

**変更案**:
- `develop-task.json` に optional `predefined_plan` field を追加
- `cl-harness:develop` に `:predefined-plan` kwarg 追加 (provided なら planner を bypass)
- bench-cycle skill の test cases に「multi-symbol step」「single-symbol step」両方を含む
  predefined plan を用意
- ON / OFF で N=3 ずつ走らせて wall-clock / turn / patch を比較する script を skill に追加

**期待効果**: prompt 変更の empirical effect を高 S/N で測定可能になる。#38 / #41 / #45 等の
prompt-level 改善 backlog で再現性のある evaluation が可能。

**コスト**: medium + 1-2 days (develop-task schema 拡張 + develop kwarg 追加 + skill template 拡張)。

### 47. review JSON parse: invalid escape を tolerate / retry

**Source**: bench-sweep N=3 2026-05-24, fixture 104-cache-simple trial3
**Axis**: cl-harness 実装

**観察**: 104-cache-simple trial3 で review-development-artifact 内の `complete-chat` が
返した JSON 文字列に `"\a"` のような invalid JSON escape sequence が含まれ、yason が
`ECASE fell through. Wanted one of (#\" #\\ #\/ #\b #\f #\n #\r #\t #\u)` で reject。
bench が 168s で ERROR abort。

**仮説**: LLM (Qwen3.6) が時々 non-standard escape (`\a` 等) を出力する。yason は strict
JSON parser なので invalid escape を receive すると hard error。

**変更案**:
- `src/review.lisp` の review JSON parse path で 2 段階処理:
  1. 元 string を直接 yason に渡す (現状)
  2. yason error 時、invalid escape sequence をサニタイズ (例: `\a` → `a`, `\<bad>` →
     `<bad>`) してから retry
- もしくは LLM call を 1 回 retry してから fail させる (backlog #40 と統合可能)
- regression test: invalid escape を含む文字列が review-error なく parse される

**期待効果**: sporadic な model output anomaly で bench が abort しなくなる。
N=3 sweep で 1/21 観測 (5%) → 削減できれば pass rate に直接寄与。

**コスト**: small + half-day (sanitize util + review error path + test)。

---

## 2026-05-24 bench-sweep N=3 結果 — system-wide pass rate baseline

main @ 0368f1e で 7 fixtures × 3 trials = 21 cells を実施 (Qwen3.6, ~5 hours wall-clock)。

**Aggregate pass rate: 8/21 = 38%**

| Fixture | Pass | 主要 failure mode |
|---|---:|---|
| 100-greet | 1/3 | :GIVE-UP / :LIMIT-EXHAUSTED |
| 101-double | 1/3 | :LIMIT-EXHAUSTED / :STUCK |
| 102-counter-class | 1/3 | :LIMIT-EXHAUSTED / :GIVE-UP |
| 103-fizz-buzz | 2/3 | :STUCK (1 run only) |
| 104-cache-simple | 1/3 | :LIMIT-EXHAUSTED / ERROR (yason) |
| 105-validate-email | 1/3 | :LIMIT-EXHAUSTED / :STUCK ← **初の :PASSED 観測** |
| 106-format-currency | 1/3 | :LIMIT-EXHAUSTED / :STUCK |

主要 findings:
- trivial fixture (100, 101) でも 1/3 pass で **system 全体が不安定**
- 高 wall-clock 浪費 (>2000s) の failure が複数 → backlog #45 (連続 ok=False 早期 give-up) 適用候補
- 新規 #47: yason invalid escape sequence で review JSON decode fail (1/21)
- #38 effect は依然測定困難 — fixed-plan paired bench (#46) 実装後に再評価

詳細 doc: `docs/benchmarks/results-2026-05-24-bench-sweep-n3.md`

---

## 2026-05-24 paired #38 on/off bench 結果 — #38 entry refinement

backlog #38 (`docs/improvement-backlog.md:1018` 付近) について、2026-05-24 に Qwen3.6 で
paired N=1 bench を実施 (104-cache-simple, branch `bench-38-off` を一時作成して比較)。
結果:

- structural inclusion: ✅ agent system prompt に "Patching guidance" 含むことを JSONL で確認
- empirical effect: ❌ **observe されず**
  - OFF run の multi-symbol step 1 (cache-put + cache-get test) で **evolved-failure
    pattern 発生** (turn 3: CACHE-PUT undef → turn 4: CACHE-GET undef → turn 5: pass)
  - ON re-run の multi-symbol step 0 でも **同じ evolved-failure 発生**
    (turn 11: MAKE-CACHE undef → turn 12: CACHE-GET undef → turn 13: pass)
- wall-clock: OFF 556s / ON 571s で差 ±3% (noise 範囲)

agent が #38 directive ("test の全 symbol を 1 patch でまとめろ") を遵守する行動は
ON/OFF 共に取らず。当面 #38 prompt section は維持 (negative effect も無いため削除コストの方が大きい)
だが、prominence 強化 / N≥3 + fixed plan での再評価 (本 backlog #46) が follow-up 課題。

詳細 doc: `docs/benchmarks/results-2026-05-24-bench-cycle-38-paired-104.md`

---

## 2026-05-24 JSONL aggregate analysis 由来 (#48-#52)

`docs/benchmarks/results-2026-05-24-jsonl-aggregate-analysis.md` で既存 ~60 develop-level
+ 13k step transcripts を集計分析した結果から 5 件追加。集計 metrics:
- Patch fail rate: **34% (127/374)**
- Top tool error: fs-write-file refuse (29% / 66 occurrences)
- Verify undefined-function: 67% of failures
- :max-consecutive-failed-patches (#45) は既に **3 件 fire** (works as designed)

### 48. ~~agent system prompt に fs-write-file 制限を明示~~ → 実装済 (2026-05-24)

**Status**: ✅ **実装済** — `src/agent.lisp` の system-prompt 内、fs-write-file の
schema 説明に「`Cannot overwrite existing .lisp/.asd` 診断と、source files が既に
存在する場合は lisp-edit-form insert_after で in-package form に anchor せよ」を
追加。test `system-prompt-includes-fs-write-file-workflow-guidance` で wording を pin
(`Cannot overwrite` + `lisp-edit-form` の両方を含むことを保証)。

実 effect 確認は paired bench (#46 infra で 104b 等) で別 cycle に。期待: 各 step
冒頭の fs-write-file misuse turn (現在 step あたり ~1 turn) を 0 に。



**Source**: JSONL aggregate analysis 2026-05-24
**Axis**: cl-harness 実装 (agent prompt)

**観察**: tool error 全体の **29% (66/230)** が「fs-write-file is for Lisp」混同。agent は
src/main.lisp (in-package 行のみ存在) を新規 file と誤認して fs-write-file を呼び、
tool が `Cannot overwrite existing .lisp/.asd` で reject。ほぼ毎回 lisp-edit-form の
insert-* で 1 turn 後に成功するが、各 step で **1-turn 浪費**。

**変更案**: system-prompt の "Allowed tools" section に明示:
> fs-write-file:
>   - Use only for files that do NOT exist yet.
>   - For .lisp / .asd files that exist (even if they only contain in-package),
>     use lisp-edit-form with operation: "insert-after" or "insert-before".
>   - Symptom of misuse: "Cannot overwrite existing .lisp/.asd" tool-error.

**期待効果**: 各 step の初手 patch を確実に lisp-edit-form に向ける。N=10 paired bench data
では turn 5-7 で初 patch するパターンが平均的だが、これを turn 3-4 に短縮可。

**コスト**: small + 1 hour (prompt 修正 + agent-test で wording pin + bench で検証)。

### 49. lisp-patch-form `old_text` mismatch 時の近似 match suggestion

**Source**: JSONL aggregate analysis 2026-05-24
**Axis**: cl-mcp 実装 (tool feedback)

**観察**: tool error の **12% (27/230)** が `old_text not found in DEFUN FOO form`。agent は
file content の正確な再現を要求されるが whitespace / 改行 / 周辺 token で mismatch。
現在 error message は "matching is exact and whitespace-sensitive" の generic hint のみ。

**変更案**: cl-mcp 側 `lisp-patch-form` で mismatch 時に diff 提案を返す:
> old_text not found in DEFUN CACHE-PUT form.
> Closest substring in form: (cache-put cache key value) [Levenshtein distance: 3]
> Actual form text (first 200 chars): ...

**期待効果**: patch fail rate 34% → 25% 程度に下がれば pass rate 大幅改善。

**コスト**: medium + 1-2 days (cl-mcp 側 helper + tool error payload schema 拡張)。
cl-mcp repo の task。

### 50b. ~~planner prompt に「one new symbol per step」rule 追加 (#41/#50 強化)~~ → 実装済 (2026-05-26)

**Source**: 104-cache-simple chronic 困難 analysis 2026-05-26 (across 5 verification benches)
**Axis**: cl-harness 実装 (planner prompt)

**Status**: ✅ **実装済** — 104 の 15 trials を pass/fail で structure 比較:

| Initial plan structure | Pass / Fail | Pass rate |
|---|---|---:|
| step1 = separate `cache-put` (1 symbol) | 5/3 | **62.5%** |
| step1 = combined `cache-put-get` (2 symbols) | 2/5 | **28.6%** |

→ combined step は 1-symbol step の **半分以下の pass rate**。

planner prompt の Rules section に明示:
> Backlog #41/#50 強化 — when the goal requires defining multiple distinct
> exported symbols (e.g. a class plus several methods), prefer ONE NEW
> EXPORTED SYMBOL PER STEP. ... Avoid combined-symbol step names like
> `test-cache-put-and-get` that bundle two undefined symbols into one
> test — splitting into `test-cache-put` and `test-cache-get` keeps each
> verify failure interpretable as "this single symbol still missing"
> rather than "multiple symbols missing simultaneously" ...

test `default-planner-system-prompt-prefers-one-new-symbol-per-step` で wording を pin。

実 effect 確認は別 bench で。 期待: 104 chronic 困難の root cause 緩和、 pass rate
1/3 → 2-3/3 程度。 他 fixture (102 counter-class, 106 format-currency) でも
multi-symbol goal が対象なので transferable。

### 50. ~~planner test stub の MOP / 非標準 helper 排除 (#41 強化)~~ → 実装済 (2026-05-24)

**Status**: ✅ **実装済** — `src/planner.lisp` の `+default-planner-system-prompt+`
の "Rules" 末尾に backlog #50 として negative-list を追加:
`class-slots`, `arglist`, `function-lambda-list`, `exported-symbols`, `slot-value`,
`closer-mop` / `sb-mop` / `sb-introspect`. 代わりに `find-symbol` / accessor 経由の
assertion を提案。test `default-planner-system-prompt-bans-non-standard-test-helpers`
で 4 forbidden symbols + 標準 CL 言及を pin。

実 effect 確認は別 bench cycle で (102/100 等の trivial fixture が stuck から
PASSED に変わるか確認)。



**Source**: JSONL aggregate analysis 2026-05-24, fixture(s) 100/101/102 等
**Axis**: cl-harness 実装 (planner prompt)

**観察**: planner が test 内で MOP / 非標準 CL 関数を呼ぶ stub を生成:
- `COUNTER/TESTS/MAIN-TEST::CLASS-SLOTS` (3 occurrences)
- `GREET/TESTS/MAIN-TEST::ARGLIST` (2)
- `DOUBLE/TESTS/MAIN-TEST::FUNCTION-LAMBDA-LIST` (1)
- `EXPORTED-SYMBOLS` (過去 bench でも観察)

これは backlog #41 (planner test stub に未定義 helper を含めない) と同 issue。本 data で
**具体 symbol list が判明**したので prompt に negative example として埋め込み可能。

**変更案**: `src/planner.lisp` の planner system-prompt に追加:
> Tests must use only standard CL functions and rove primitives.
> Do NOT call: class-slots, arglist, function-lambda-list, exported-symbols,
> slot-value (use accessors instead), or any MOP function.

**期待効果**: planner generated test stub に MOP helper が含まれなくなり、解決不能 stuck
が消える。step-level :stuck の一部 (~5%) を救済。

**コスト**: small + half-day (planner prompt 修正 + planner-test regression)。

### 51. agent system prompt: file 状態 check の hint

**Source**: JSONL aggregate analysis 2026-05-24
**Axis**: cl-harness 実装 (agent prompt)

**観察**: lisp-read-file の "file not found" / "Is a directory" / fs-list-directory permission
denied が **34/230 (15%)** of tool errors。agent が exists を確認せず read を試みる。

**変更案**: system-prompt の workflow section に明示:
> Before attempting to write/edit a file, run lisp-read-file with collapsed=true
> to confirm it exists and to see existing top-level forms. If lisp-read-file
> returns "file not found", create the file via fs-write-file first (only for
> new files; see fs-write-file note above).

**期待効果**: 各 step 前半 turn の試行錯誤 (5-10% wall-clock) 削減。

**コスト**: small + 1 hour (prompt + test)。

### 52. lisp-edit-form: form not found 時に近似 form-name suggestion

**Source**: JSONL aggregate analysis 2026-05-24
**Axis**: cl-mcp 実装 (tool feedback, #49 と同種)

**観察**: ~6 occurrences of `Form defclass simple-cache not found in src/main.lisp`。
form-name typo / form 未生成 / 別 file の confusion。

**変更案**: cl-mcp 側で `lisp-edit-form` が form-not-found 返却時、同 file 内の top-level
form name 一覧を返す。

**期待効果**: agent の次 attempt 精度向上。

**コスト**: small + half-day (#49 と同 cl-mcp repo task; セット実装可)。

---

**推奨優先度** (JSONL aggregate より):

| # | Title | 影響 | コスト | ROI |
|---|---|---|---|---|
| 48 | fs-write-file workflow guidance | high (29% of errors) | small | ★★★ |
| 50 | planner stub MOP 排除 (#41 強化) | medium | small | ★★★ |
| 51 | file exists check hint | medium-low | small | ★★ |
| 49 | old_text 近似 suggest (cl-mcp 側) | medium | medium | ★★ |
| 52 | form-name 近似 suggest (cl-mcp 側) | low | small | ★★ |

**今 cycle 推奨**: #48 と #50 を small 実装、次 bench で empirical 検証 (#46 fixed-plan
で paired)。#49 / #52 は cl-mcp repo の別 task。

---

## 2026-05-24 #48+#50 verification bench 結果 + 新規候補

#48 / #50 を 5a32b89 で実装後、100/101/102/104 × N=3 = 12 cells で empirical 検証
(`docs/benchmarks/results-2026-05-24-48-50-verification.md`):

| Metric | Pre (0368f1e) | Post (5a32b89) | Δ |
|---|---:|---:|---|
| **fs-write-file refusals** | 13 | **0** | **-100%** (#48 ✅) |
| **MOP helper appearances** | 10 | **0** | **-100%** (#50 ✅) |
| Tool errors total | 42 | 11 | -74% |
| Patch fail rate | 42.9% | **9.1%** | -79% |
| Pass rate | 4/12 (33%) | 5/12 (42%) | +9pt |
| Total wall-clock | 10138s | 6481s | -36% |

**target 完全除去**。Patch quality 4.7x 改善。Pass rate 上昇は控えめだが、別の
bottleneck (:MAX-REVIEW-REPLANS が新 dominant に) が露出。

### 53. ~~verify-result-status の no-applicable-method guard~~ → 実装済 (2026-05-24)

**Status**: ✅ **実装済** — `src/verify.lisp` に NIL specializer の defmethod を追加:
`(defmethod verify-result-status ((result null)) nil)`。downstream の `eq :passed`
比較は NIL に対しても safe に false を返す。test
`verify-result-status-returns-nil-for-nil` で pin (verify-result-success-p も
NIL safe であることを同時 verify)。



**Source**: #48+#50 verification bench 2026-05-24, fixture 101-double trial2
**Axis**: cl-harness 実装

**観察**: agent / orchestrator 経由で verify result object が `verify-result` 型でない
状態 (NIL? hash-table? condition?) で渡され、`verify-result-status` generic function の
dispatch が失敗:
```
ERROR: There is no applicable method for the generic function
       #<STANDARD-GENERIC-FUNCTION CL-HARNESS/SRC/VERIFY:VERIFY-RESULT-STATUS (1)>
```

これは internal defensive coding 不足。bench run 全体が error abort する。

**変更案**:
- `src/verify.lisp` で `verify-result-status` に NIL / fallback method を追加、
  または呼び出し側 (orchestrator / report) で type guard 追加
- 上記が起こる正確な call site を特定 (本 trial の JSONL から trace)
- regression test: NIL を verify-result-status に渡しても 内部 error にならないこと

**期待効果**: bench 内 internal error 1 件削減。production robustness 向上。

**コスト**: small + half-day (root cause 特定 + guard + test)。

### 54. ~~review-policy threshold tuning (MAX-REVIEW-REPLANS 急増)~~ → 実装済 (2026-05-24)

**Status**: ✅ **実装済** — `src/review.lisp` の review system prompt を
`+default-review-system-prompt+` defparameter に extract、内容を全面刷新:
- "You are a strict development reviewer" → "You are a development reviewer"
  ("strict" の priming を除去)
- "APPROVE BY DEFAULT" rule を明示、4 rejection criteria は具体的 falsifiable
  conditions に書き直し (各々 feedback での citation を要求)
- "Do NOT reject for" non-grounds list を追加 (stylistic / docstrings /
  alternative-but-equivalent designs / single-vs-multi-symbol patches 等)
- "If unsure, approve" tie-breaker
- review budget cost の明示 ("wrongful reject costs an entire replan cycle,
  wrongful approve still gets caught by next verify pass")

test `default-review-system-prompt-is-approve-by-default` で wording を pin。

実 effect 確認は別 bench cycle で。期待: pass rate 5/12 (42%) → 8/12 (67%) 程度
(以前 review で落とした 3 trial が approve に変われば)。



**Source**: #48+#50 verification bench 2026-05-24
**Axis**: cl-harness 実装 (review prompt / threshold)

**観察**: Pre→Post で patch quality 改善後、:MAX-REVIEW-REPLANS が 1 → 4 と急増
(4/7 failures 占有)。review-fn が "complete enough" を判定できていない可能性。

仮説:
- review prompt が #38 削除 / patch quality 向上に追随していない
- review が以前 patch fail で短絡 reject していたが、今は実 artifact を見る機会が
  増え、より厳しく評価

**変更案**:
- review prompt を audit (`src/review.lisp` の review-development-artifact prompt)
- 4 trial の reject feedback を分析 → 共通 false-positive pattern を発見すれば prompt 修正
- もしくは `:auto` policy の "trivial-task short-circuit" 範囲を拡大

**期待効果**: pass rate を 5/12 (42%) → 8/12 (67%) 程度に改善見込み (review が落とした 3 を
救済すれば)。

**コスト**: medium + 1 day (review log audit + prompt 修正 + bench 検証)。

---

## 2026-05-25 #54 verification bench 結果 + 新規候補

#54 (review approve-by-default) を 5ee88fb で実装後の verification bench:

| Metric | Pre (5a32b89) | Post (5ee88fb) | Δ |
|---|---:|---:|---|
| Pass rate | 5/12 (42%) | **8/12 (67%)** | +25pt |
| trivial fixtures (100, 101) | 2/6 | **6/6** | +67pt |
| 102 alone | 2/3 | **0/3** | **-67pt regression** |
| 104 | 1/3 | 2/3 | +33pt |
| :MAX-REVIEW-REPLANS | 4 | **0** | -100% (#54 ✅) |
| Mean wall-clock 100/101 PASSED | ~350-1000s | **~125-160s** | -56-21% |

**主要 finding**: trivial fixture で完全勝利 (3/3 全 PASSED + wall-clock 半減)、
102 で完全敗北 (2/3 → 0/3、全 trial が max-replans)。

#54 が target だった :MAX-REVIEW-REPLANS は 0 件に。但し副作用として 102 で
"approve-by-default が weak plan を通してしまう" pattern が露呈、全 3 trial が
:MAX-REPLANS / :STUCK で失敗。

詳細 doc: `docs/benchmarks/results-2026-05-25-54-verification.md`

### 55. ~~stage-aware / fixture-complexity-aware review threshold~~ → 部分実装済 (2026-05-25)

**Status**: ✅ **stage-aware portion 実装済** (option 1)。`src/review.lisp` に:
- `+tests-review-system-prompt+` 新規 defparameter (stricter prompt for :TESTS kind)
- `review-system-prompt-for` dispatcher function (`:tests` → stricter / その他 → 既存 soft)
- `review-development-artifact` の system-message 構築を `(review-system-prompt-for kind)`
  経由に変更

`+tests-review-system-prompt+` の特徴:
- 5 falsifiable rejection criteria (structure-only test, trivial implementation 通過,
  inverse assertion, weakened test, multi-symbol goal でも test が 1 symbol しか
  exercise しない)
- "If the test would not catch a wrong-but-plausible implementation, reject and
  name what's missing. If the test is minimal-but-correct, approve."

test `review-system-prompts-are-stage-aware` で wording を pin (BEHAVIOR coverage /
trivially satisfy / CONCRETE / JSON shape を含むことを保証 + plan/implementation/
unknown kind は default prompt fallback)。

実 effect 確認は別 bench で:
- 102-counter-class (0/3 → 2-3/3 期待) — tests review が weak stub を弾けば agent
  が valid stub で実行できる
- 100/101 (3/3 維持期待) — :tests 以外は soft のまま

残 option (failure-aware retry / scope-based threshold) は本実装の effect 測定後
判断。option 3 (#41/#50 強化) は既に進行中。

**Source**: #54 verification bench 2026-05-25, fixture 102-counter-class
**Axis**: cl-harness 実装 (review policy)

**観察**: #54 で review prompt を approve-by-default に softer 化した結果、trivial
fixture (100, 101) は完璧 (3/3) になったが、複雑 fixture 102 (CLOS class + 3
generic functions) は **0/3** に regression。Pre は strict review が weak plan を
reject して improved version を出させていた safety net が消えた。

**仮説**: review threshold は **artifact 種別 / fixture 複雑度に依存** する必要がある:
- plan review: softer (planner 出力は after-the-fact で agent が修正可能)
- tests review: stricter (test stub の質が agent の解決可能性を決める)
- implementation review: softer (#54 通り)

**変更案** (複数案、いずれか or 組み合わせ):
1. **stage-aware prompt**: `review-development-artifact` で kind に応じて system prompt
   を切替。:tests / :test-change は引き続き strict、:plan / :implementation は approve-
   by-default
2. **failure-aware retry**: agent が同 step で 2+ replan しても progress なしの場合、
   review prompt を一時的に strict に切替
3. **planner stub 品質改善 (#41 / #50 強化)**: そもそも weak plan が出ない方向
4. **scope-based threshold**: plan-step が >= N generic-function を要求するなら
   tests review を強化

**期待効果**: 102 を 0/3 → 2/3 以上に戻しつつ 100/101 の 3/3 を保つ。

**コスト**: medium + 1 day (stage 分離 prompt + bench 検証)。

---

## 2026-05-25 context-management code review 由来

`docs/notes/2026-05-25-context-management-review.md` で context-management 全体を
コードレビュー。 verdict: **structurally reasonable, but largely unmeasured, with one
significant semantic gap (compaction digest content 0)**。 8 smells を identify、
優先度順に整理。

### H. ~~context-management instrumentation~~ → 実装済 (2026-05-25)

**Status**: ✅ **実装済** — `src/agent.lisp` の `%maybe-compact-messages` を
multi-values 返却に refactor、`%complete-chat-with-logging` で以下 events を emit:

1. **`:compact` event** (compaction が発火した時のみ):
   - `turn`, `threshold`, `messages_in`/`messages_out`, `tokens_estimate_in`/`tokens_estimate_out`
2. **`:llm-response` event に `messages_count` + `messages_tokens_estimate` 追加** (常時):
   - `log-llm-requests=nil` でも prompt-side token 推定が記録される
   - bench 後分析で「どの turn でどれだけ context size だったか」が即時 retrievable
3. **`:llm-request` event に `messages_tokens_estimate` 追加** (log-llm-requests=t 時)

tests: 3 件追加
(`llm-response-event-carries-message-size-instrumentation`,
`complete-chat-emits-compact-event-when-threshold-exceeded`,
`complete-chat-omits-compact-event-when-under-threshold`)。478 passed.

これで次の bench から compaction 発火頻度 / message size 分布が透視可能に。

### 後続 (依然 backlog 候補)

- **A**: compaction digest の content 強化 (tool-error / failure surface を 1 行に)
- **I**: max-context-tokens default 4000 → measurement-based 再評価
- **F**: stale flag 検証 (set 経路無いなら削除)
- **G**: gradient compaction (cliff edge 緩和)
- **D**: completed-subtask-summaries cap
- paired bench: max-context-tokens=4000/8000/16000 で sweep

詳細: `docs/notes/2026-05-25-context-management-review.md`

---

## 2026-05-25 104-trial2 STUCK analysis 由来

H instrumentation bench で唯一の failure (104 trial2 :STUCK 1483s) を root cause 調査
(`docs/notes/2026-05-25-104-trial2-stuck-analysis.md`)。 既存 limit が複数 phase で
順次 fire して abort することは確認 (#45 が round 2 で works as designed)。 但し
round 1 step 1 で **~700s 消費** した phase は既存 limit では catch できなかった。

### 56. ~~max-stalled-verify-cycles — successful patches between unchanged verify failures~~ → 実装済 (2026-05-25)

**Status**: ✅ **実装済** — `src/config.lisp` に `run-limits` slot
`max-stalled-verify-cycles` (default 3) 追加、 `src/agent.lisp` に:
- `agent-state` slots `stalled-verify-streak` (init 0) + `last-verify-failure-key` (init nil)
- `%verify-failure-key` helper: `:test-failed` は `test_name + reason[:200]`、
  `:load-failed` は `content[0].text[:200]`、 `:passed` は NIL
- `handle-tool-call` の post-patch verify block で:
  - :passed → streak 0 + key nil
  - :failed → key 比較 → 同じなら incf / 違えば 1 に reset + key 更新
- `check-limits` に `(>= stalled-verify-streak max-stalled-verify-cycles)` →
  `:limit-exhausted :max-stalled-verify-cycles`

tests: 4 件追加
(`agent-state-stalled-verify-streak-defaults-to-zero`,
`run-limits-max-stalled-verify-cycles-default-is-three`,
`check-limits-fires-on-max-stalled-verify-cycles`,
`verify-failure-key-coalesces-same-failure-reason`)。482 passed.

`check-limits` を export 追加 (test 経由でアクセスするため)。

実 effect 確認は別 bench で。 期待: 104-trial2 round 1 step 1 のような ~700s phase
(2 successful patches + 同 reason CFE 3 回) を ~300s 程度に短縮。 #45 と直交する
limit のため両方併用可。

**Source**: 104-trial2 STUCK analysis 2026-05-25
**Axis**: cl-harness 実装

**観察**: 104-trial2 round 1 step 1 で agent が patch_count=2 / patch_attempts=5
で max-patches 到達。 但し 2 successful patches の間に挟まれた verify は **全て同じ
COMPILE-FILE-ERROR で reason 不変**。 patches は structurally 成功するが cumulative
state が test を満たさず stuck (例: defclass + defgeneric cache-put だけ追加した
ため test file が依然 CFE)。

既存 #45 (`max-consecutive-failed-patches`) は patch-tool 失敗を見るので catch
できない (本 case では patches が OK で すり抜け)。 max-patches=5 default の budget
を使い果たすまで agent が試行錯誤を続ける。

**仮説**: N 連続 verify-fail で reason が同じなら agent の patch 戦略が **意味的に
前進していない** signal。 max-patches budget を消費する前に bail すれば wall-clock
節約。

**変更案**:
- `agent-state` に `stalled-verify-streak` slot (initial 0)
- 各 post-patch verify で `failed_tests[0].reason` (またはその root-cause symbol) を
  前 verify と比較
- 同じ → incf、 異なる → 0 に reset
- `run-limits` に `max-stalled-verify-cycles` (default 3) 追加
- `check-limits` に `(>= stalled-verify-streak max-stalled-verify-cycles)` →
  `:limit-exhausted :max-stalled-verify-cycles`

**期待効果**: 104-trial2 round 1 step 1 のような ~700s wall-clock phase を
~300s 以下に。 全体 trial が ~1483s → ~1000s。 multi-fixture sweep の wall-clock
20-30% 削減見込み (recurring の pattern)。

**コスト**: small + half-day (state slot + reason-equal helper + check-limits 追記
+ test)。

実 effect 検証は bench で。 #37 (evolved-failures event) と統合実装可能。

---

## 2026-05-27 design review findings (DR-2026-05-27)

`/tmp/cl-harness-development-design-review.md` で develop 設計の弱点 5 件を指摘。 5 件
すべて検討 → 4 件実装、 1 件 documentation。

| # | Finding | Severity | Status |
|---|---|---|---|
| 1 | additive-only deterministic gate | High | ✅ 実装済 (d6fa5a9) |
| 2 | :test-change strict prompt | High | ✅ 実装済 (d6fa5a9) |
| 3 | review-policy default mismatch CLI vs core | Medium | ✅ docstring 明示 (b3ef5b1) |
| 4 | max-test-revisions run-wide budget | Medium | ✅ docstring 明示 (b3ef5b1) |
| 5 | test_change_request reject feedback path | Medium | ✅ 実装済 (this commit) |

### Finding 5 details (this commit)

**Problem**: `%maybe-handle-test-change-request` が rejection 時に NIL を返すと、 step は
`:test-change-request` のまま terminal に流れる。 agent に reject 理由を返して再要求 /
implementation 切替を促す path がなかった。

**Implementation**:
- `%maybe-handle-test-change-request` 戻り値を `(VALUES OUTCOME FEEDBACK)` に変更:
  - `:APPROVED nil` (従来 t と同等、 材料化 + budget 増加 + caller rerun)
  - `:REJECTED <feedback string>` (新規、 budget 増加 + feedback で agent retry)
  - `NIL nil` (review 無効 / non-test-change-request / fall through)
- 空 feedback は generic message にフォールバック (agent に signal を切らさない)
- `%enriched-issue` に `:test-change-feedback` kwarg 追加。 rendered first
  (test-change > impl-review > exploration > task) — 最も recent / specific な signal
- `%execute-step` の loop で `:rejected` を catch、 `test-change-feedback` local を
  set して次 iteration の issue 構築に乗せる + `:test-change-rejected` event を log
- budget exhaustion で従来通り step terminate (max-test-revisions counter 共有)

**Tests added**:
- `enriched-issue-with-review-feedback` 内に test-change-feedback section の test 2 件
  (own labeled block / ordering: test-change → impl-review → memo → task)

### Implementation review followup (2026-05-27)

DR-2026-05-27 の実装に対する implementation review
(`/tmp/cl-harness-implementation-review.md`) で 4 件の弱点を指摘
→ すべて TDD で fix:

| # | Issue | Severity | Fix |
|---|---|---|---|
| H1 | 既存 test name 衝突検査が deterministic に未実装 | High | `%extract-deftest-names-from-file` + `validate-test-source` の 2nd value で test name 返却 + collision check 統合 |
| M1 | `(search "(deftest " source)` substring check が validator と不整合 | Medium | substring check 削除、 validator 結果のみに信頼、 docstring で qualified form の environment dependency 明示 |
| M2 | L1 structural reject が agent feedback loop に乗らない | Medium | `%maybe-handle-test-change-request` の approve 分岐を `handler-case` で wrap、 planner-error を `:rejected feedback` に変換 |
| L1 | `develop-state-test-revision-count` docstring が古い | Low | attempted/consumed budget の semantic を反映 |

新規 test 4 件 (`validate-test-source-returns-test-name-as-second-value`,
`extract-deftest-names-from-file-helper`,
`maybe-handle-test-change-rejects-on-name-collision`,
`maybe-handle-test-change-rejects-validator-failure-as-feedback`)。
全 495 件 + 新規 → all green。

### Design doc 反映 (2026-05-27)

5 件の close をもって以下 design doc に設計を反映済み:

- `docs/notes/2026-05-27-test-change-review-architecture.md` (新規) — 二層防御の
  完全な architecture 説明 (invariants I1-I7、 L1/L2 dispatch、 issue 階層、
  budget semantic、 未実装 deterministic check の候補)
- `docs/cl-harness-prd.md` — "Test-change request gate" / "Review pipeline
  (stage-aware prompts)" / "review-policy default mismatch" / "Run-wide vs
  per-step budgets" の 4 セクションを追加
- `docs/development-requirement.md` §4.8.1 — additive-only invariant を
  要件レベルで明文化
- `docs/notes/2026-05-06-v0.4-development-harness.md` §11 — design review
  followup として finding 一覧 + 各 commit を log

---

## cl-harness-next dogfooding findings (2026-06-13)

`cl-harness-next` を「既存 CLOS クラスの複数メソッド実装」タスク(clh-histogram)で
連続運転して抽出。一次データと根拠は
`docs/notes/2026-06-13-next-complex-task-experiment.md`。Qwen3.6-35B-A3B ×
scripted/adaptive/guided の 6 run はいずれも `:done` 未到達、各失敗が別欠陥を露出。

### N1.(高)許可ツールの引数スキーマを context に注入 — ✅ 実装済み (2026-06-13)

**根拠**: 全 run を貫く根本原因。environment は tools/list の inputSchema を含む
descriptor を保持しているのに view/prompt に出していない。モデルは引数名を推測し
外す(`lisp-read-file` を `path` でなく `file_path` で呼び 10 連敗 park / `form_type`
を defun と誤る)。cl-mcp はファイルパス引数名すらツール間で異なる(`file_path` vs
`path`)。**変更案**: 許可ツールの name + 必須/任意パラメータを compiled view か
system prompt に注入。

**実装**: `render-tool-schemas`(`context-compiler.lisp`)が許可ツールの name +
パラメータ(必須は `*`)を描画し、scripted `%diagnose` / llm-step `%step-prompt` の
view 先頭に注入。scripted は受理する patch ツールに限定描画(全ツール提示だと
repl-eval 等を誘発して即 give-up することを実機確認、`+patch-tool-names+` で filter)。
再走で誤引数ループが解消(guided が `fs-list-directory` を `path` で正しく呼べた)。

### N2.(高)action パーサの寛容化 + パース失敗の K 回許容 — ✅ 実装済み (2026-06-13)

**根拠**: parser は fail-closed で、不正応答 1 回(実測 ~33% の不正率)で
ミッション全体が `:failed`。scripted も guided も同様。**変更案**:
①`parse-action` に「`type` 未知 + 非空 `tool` → `tool_call`」正規化を追加
(既存の fence 除去 / flat-arguments と同系統。caller 側 wrapper で完走前進を実証済)。
②policy が parse 失敗で即 give-up せず、エラーを `last-action-error` に載せて
K 回まで継続(既存 backlog「llm-step-policy fail-closed 寛容度」の実データ版)。

**実装**: ①`parse-action` に正規化クローズを追加(`action.lisp`)。②`obtain-action`
ヘルパが LLM を再サンプル + 訂正ヒント付きで K 回(既定 3)試行し、scripted
`%diagnose` / llm-step `%llm-step` の即 give-up を置換。全 260 テスト緑。

### N3.(中)adaptive の demote 契機に give-up / parse 失敗を含める

**根拠**: adaptive の降格は governor `progress-stalled` のみが契機。parse 失敗は
`:give-up` decision で介入ではないため、guided が step 1 で I/O 破綻しても
**一度も demote せず** `:failed`(dial イベント 0)。**変更案**: 「policy が
give-up を返した」も降格トリガにする。最自律 dial が I/O で詰まったら下げる。

### N4.(高に昇格)compiled view に現在ソースを載せる — ✅ ① 実装済み (2026-06-13)

**実装(option ①)**: `patch-entry` に `content` を保持(`apply-interaction` が
lisp-edit-form `content` / lisp-patch-form `new_text` を取り込む)。`compile-context`
の "Recent patches" が各フォームの最新成功パッチ内容(編集後の現在ソース)を echo
(`+patch-content-limit+` 480 字 bound、オシレーション旧版はメタデータのみ)。
全 262 テスト緑。**canned 正解パッチで scripted が 5 メソッドを順に当て `:done`
(clean green)に到達**を確認 → ハーネスは多段タスクを完遂できる。実 LLM では律速が
モデルの素の信頼性(typo・空応答・幻 optional 引数)へ移った。option ②(パッチ後
自動 read)/③(scripted に read フェーズ + failure-analysis に Source facts)は
未着手(より完全なソース可視性が要る場合)。

**当初の根拠**:

**根拠**: failure view は run-tests 失敗(form+got 値)を良質に伝えるが、ソース
ファイル一覧や**現在のソース内容**を含まない → モデルが存在しない `class.lisp`
を patch、既存 defmethod でなく defun を捏造。N1+N2 実装後の再走では、scripted が
`observe` を正しく実装できたのに**ソースを観測できない**ため、パッチが効かない理由を
診断できず「patch history しか見えず実ソースを確認できないので直せない」と
**モデル自身が 3 度明言して give_up**。これが 5 メソッド整合実装を `:done` に
できない唯一の残ブロッカー(N1+N2 は I/O 契約を直したが必要条件にとどまる)。
**変更案**: scripted に read フェーズ(または source projection)を足し、対象
ファイルの現在ソース(+失敗シンボルの定義箇所/form_type)を diagnose view に載せる。
guided は read 可能なので、停滞検出と組み合わせて read を促す。

### N5.(設計)dial 選択をタスク種別にも対応させる

**根拠**: scripted は read ステップ無しでソースを観測しないため、既存クラスの
slot/accessor に整合した実装を書けず捏造する。「局所バグ修正」には向くが
「既存定義への整合実装」には read 可能 dial が要る。**変更案**: 整合実装系は
read を要する旨を guided agenda / ドキュメントに明示し、scripted を既定にしない。





### N6. template-fix-policy(最下段ダイヤル) — ✅ コア実装・実証済み (2026-06-13)

**根拠**: N1+N2+N4 後も Qwen は agency 層(計画・tool-call・完了判断)で全敗。
診断: 詰まるのは code-gen ではなく agency。**変更**: 最下段 `template-fix-policy`
を実装(spec `docs/superpowers/specs/2026-06-13-template-fix-policy-design.md`)。
ハーネス FSM が agency を 100% 所有し、LLM は穴埋め body だけ出す code-gen オラクル
に退化。リーダベース body 抽出 + per-form(prompt→snippet→抽出→ハーネス発行の
lisp-edit-form→load→test→K再試行/park→clean ゲート)。全 271 テスト緑。

**実証**: Qwen3.6-35B-A3B × clh-histogram full-5 で、全エージェントダイヤルが 0/5
だったのに **template-fix は 5/5 緑・`:done`(3/3 再現)**。`total`/`top-key` の
maphash アキュムレータも正答。`tools/run-template.lisp`。

**B2: DISCOVER のソース化 — ✅ 実装済み (2026-06-13)**: `discover-targets`
(リーダベースでソース解析→スタブ defmethod/defun を発見、class-text/contract/
package も導出)＋発見サブFSM(`:disc`: fs-read-file→解析→per-form)。注入
(`:targets`)経路も維持(テスト用)。canned 統合テストで注入なし `:done`、real Qwen
discovery モード(`CLH_DISCOVER`)でも 5/5 `:done`(再現)。

**精緻化 — ✅ 実装済み (2026-06-13)**:
- **失敗テスト cross-check**: 発見後にベースライン run-tests を取り、失敗に現れる
  シンボルのターゲットだけ残す(未テストのスタブは緑を妨げないので除外。失敗データが
  無ければ保守的に全保持)。`:disc-baseline-test`/`:disc-filter` 状態。
- **overload**: form 単位で解析するので、1 総称関数の複数 defmethod は別ターゲット
  (別特定子 form-name)になり曖昧性なし — テストで確認。
- **adaptive の `:give-up` demote**: `decide` で sub-level の `:give-up` を捕まえ、
  下位段があれば demote(level-index++/governor reset/dial イベント)して同ステップで
  再 decide。最下段の give-up のみ脱出。`progress-stalled` 経路は維持。これで
  template-fix を `:levels` 最下段に置けば、上位段の give-up で template-fix へ落ちる。
  全 277 テスト緑、real Qwen discovery も維持。

**残(follow-up)**:
- 複数ファイルの auto-list(`fs-list-directory`)。現状は `:source-files` 明示
  (既定 `src/main.lisp`)で多ファイルも可。
- 能力ベース開始の自動化(モデル×自律度 matrix / L5) — 規模大。
- guided/self-directed の step-fn 用 free-var チェック(scope 追跡が要り false-positive
  しやすい。誤変数 body は load/test の再試行が既に拾うため低優先)。
- **overload 部分修正の group-level retry (re-review B, 2026-06-13)**:
  `%overload-resolved-p` の count-decrease 分岐は *任意の* 減少を進捗として advance する
  ため、複数 assertion を持つ 1 overload を body が *一部だけ* 修正した場合も advance し、
  最終 clean gate で "suite still red" の安全な give-up になる(false `:done` は無し)。
  共有シンボルの集約からは overload 単位の full-fix と partial-fix を区別できず、retry は
  form を re-patch するため弱モデルでは *正しい兄弟 body を上書き* するリスクがある
  (template-fix が対象とする層でまさに危険)。よって overwrite-safe な advance-on-progress
  を意図的に選択。完全な解は group 単位 retry + body snapshot/revert(overload 群をまとめて
  patch→symbol green まで再試行し各 attempt の最良 body を保持)— 規模中、overload が稀なため
  低優先。docstring/spec(§5 Known limitation)に記載。

## 2026-07-18 clause template code review 由来

### locate-clause のコメント内 clause 形テキスト誤マッチ

`locate-clause`(src/agent/template-clause.lisp)は defpackage テキスト内の
open-paren を positional にスキャンして reader で読む。非マッチ clause を読めた
場合はその clause 全体の直後まで飛ぶため、**文字列内**の clause 形テキスト
(例: `(:documentation "... (:export #:x) ...")`)は誤マッチしない(テスト
`locate-clause-skips-clause-text-inside-strings` で固定)。しかし **コメント内**
の clause 形テキスト(例: defpackage 内の `;; see (:export #:x) below`)は
open-paren スキャンが素通しで読んでしまい誤マッチしうる。完全な対策は
positional スキャンをやめ、defpackage の先頭から `read-preserving-whitespace`
で clause を順に読む sequential read(コメントは reader が飛ばす)。fixture
014/015 とも defpackage 内コメントに clause 形テキストは無く、実害未観測のため
低優先。docstring に制約を明記済み。

## 2026-07-18 template dial blind campaign (Task 12/14/15) 由来

### resolved-p のシンボル部分文字列一致ヒューリスティックが構造的に脆い(B2/B3、未修正)

`default-symbol-resolved-p`(src/agent/template-protocol.lisp)は「対象シンボル名が
failed_tests のテキストに出てこなければ resolved」という設計。18 fixture ×
n=4 の blind sweep(results-2026-07-17-template-vocabulary.md の P4/P5)で、この
前提が崩れる2パターンを確認:

- **B2 — 失敗メッセージがそもそも演算子名を含まない**: rove の失敗表示は
  アサーション「フォーム」を引用するため、ローカル変数越しの呼び出し
  (`(search "Bob" s)`、`s` は `(describe-pair ...)` の戻り値)では演算子名
  `DESCRIBE-PAIR` が失敗テキストのどこにも現れない。編集が明確に間違って
  いても resolved と誤読される(006-format-arity で確認)。
- **B3 — dispatcher 自身が返す `symbol` フィールドが実際のテスト対象と違う**:
  dispatch システムプロンプトは「failing tests が参照する演算子名」を要求するが、
  issue 文中の CL キーワードや未束縛変数名をそのまま拾うことがある(011:
  `LET`(issue 文の "the second LET binding" から)を `COMPUTE-RESULT` の代わりに
  返す。010: `SIZE`(未束縛変数名)を `SUM-COUNTS` の代わりに返す)。symbol が
  一度誤っていると、正しい修正・誤った修正を問わずどんな失敗テキストにも
  マッチしないため resolved-p が原理的に機能しなくなる。

両方とも同じ症状(パークされずに前進 → 最終 clean gate で赤 → give-up 理由が
無情報な "suite still red")で現れる。この sweep 中に見つかった **2件の実装
バグ**(load-system が isError を立てずに `"status":"error"` だけで失敗を
返す実際の cl-mcp 形状を `%verify`/`%check` が見逃す)は修正・regression test
込みで着地したが(commits `6fceaf8`/`e2c8949`/`aee5b6f`)、B2/B3 はナロー
パッチでは直せない設計判断(dispatcher の `symbol` を baseline failure text に
実在検証するバリデーションゲートを足す、または symbol 部分一致ではなく
baseline 時点の failing *test 名* を対象ごとに追跡する方式へ resolved-p を
再設計する、等)が必要。旧12平均が 5.00/12(spec §7.3 の閾値 10/12 未達)に
留まる主因。中〜高優先 — 対応するまで blind template dial は guided dial の
blind baseline(7.75/12)を下回り続ける。

### insert-definition は「定義ゼロのファイル」で意図的に fail-closed(既知の制約)

`template-insert.lisp` の `%last-definition-span` は `definition-form-p`
(defun/defmethod/defgeneric/defclass/defmacro)なフォームのみをアンカー候補に
する。`defpackage`/`in-package` しかないファイル(何もかもが未定義のまっさらな
scratch プロジェクト)では候補ゼロとなり fail-closed で feedback を返す
(`insert-decision-fails-closed-with-no-definitions-to-anchor` で固定)。
authoring e2e(results doc の該当節)でこれを実際に踏み、scratch プロジェクトに
プレースホルダ定義を1つ置くことで回避した。意図した安全側の設計であり
バグではないが、まっさらな新規プロジェクトへの `insert-definition` 単体
ブートストラップは現状サポート外という制約として明記しておく。低優先
(通常は既存コードベースに何らかの定義があるため)。

## 2026-11-29 Phase 1 / 1.5(cl-mcp 3.3 互換・cl-spec 契約)由来

ロードマップ `docs/superpowers/specs/2026-11-29-practical-readiness-roadmap-design.md`、
互換スイート `tests/compat/`、計測 `tools/bench/` 由来の項目。✅ は同日に修正済み。

- ✅ **F1–F5**: unresolved verdict の破棄、status:error ロードの一本化、修飾 description の
  resolved-p、clean gate の正の証拠、repl-close の締め出し(互換ゴールデン E2/E4/E8/E9/E12)。
- ✅ **F6 agent_id**: cl-mcp 3.3 が全ツールに追加した agent_id を guided が 39% の呼び出しで
  捏造。environment で除去、view から非表示(E14)。**教訓**: ゴールデンは「ルールがツールに
  一致するか」だけでなく「スキーマがモデルに何を埋めさせるか」も見る。
- ✅ **N-1 本体だけの replace**: cl-mcp(全版)は defun を本体で置き換える replace を受理して
  定義を消す。environment で拒否し、失敗パッチとして記録(governor が数える)。
- ✅ **H-load(要計測 S4)**: guided の PARK の主因は「パッチ後の load-system 5 連続」。view の
  ロード行に seq・「最新パッチの後」・次の手(run-tests)を出した。S4 で効果を測る。
- **fs-set-project-root が agent の action space にある**(中、Phase 5): モデルがルートを
  別ディレクトリに変えられる(cl-mcp は / /tmp/ /home/ だけ拒否)。harness がルートを
  握るので、fix mission では action space から外すべき。比較計測のため Phase 1 では据え置き。
- ✅ **template の契約対応**(v1): dispatcher は失敗テストしか見ないので、F-B(テスト緑・契約赤)
  では対象を選べなかった。stub が無いとき、受入の spec oracle に一度問い合わせ、失敗した
  関数契約ごとにその defun を body 対象にする(`contract-targets`: 現行定義・失敗理由・
  縮小済み反例・seed をプロンプトに入れる)。対象の完了判定はその契約だけの spec-check-batch
  (`narrow-spec-oracle`: 同じ seed・試行数・baseline digest、verified 必須)で、run-tests の
  記号部分一致は使わない。契約対象が無ければ従来どおり dispatcher へ。
  残り: (1) 反例そのものへの `spec-check-input` を完了条件に足す(設計 §2.4)、
  (2) spec-describe の契約本文をプロンプトに入れる、(3) property の失敗を関数に結びつける、
  (4) テストも赤い F-A で、契約対象を直した後に dispatcher を回す。
  実機確認(2026-11-29、cl-mcp e22cf9e × cl-spec 358141c、fixture 021、snippet = 参照解の本体):
  契約問い合わせ → max-of を対象化 → snippet 1 回 → 契約だけの確認 verified → clean gate
  (テスト + 契約)緑で DONE。
- ✅ **body の置き換えで docstring が落ちる**(7 月からの挙動、stub 対象も同じ): body template は
  head + 新しい本体で定義を置き換えるので、元の docstring が消えていた(作業ツリーを傷める)。
  元の定義の docstring を payload に持ち、本体が自前の docstring を持たないときに戻す。
- **clean 契約ゲートの二重 kill**(低): all-of の 2 番目(spec-oracle :clean)が再度
  pool-kill-worker する。verification oracle の直後なら incremental で同じ fresh image を
  使える(spec-ledger の clean 導出は kill<load<check で成立する)。
- **spec-first authoring**(Phase 1.5 §5、計測後に着手): authoring-policy に `:mode :contract`。
- **cl-mcp への提案**(cl-mcp リポジトリ): (1) lisp-edit-form replace で content が
  form_type と違う種類の form なら拒否する(N-1 をサーバー側で)、(2) CI の cl-spec 固定
  (2538477、9/27)の更新(最新 358141c で統合スイート緑を確認済み)。
- ✅ **view の抜粋が 480 文字で切れる**(S3 guided の同一操作 PARK 14 件中 7 件): fixture 規模の
  ファイルの末尾にある不具合のフォームが view に届かず、同じファイルを読み直し続けた。抜粋を 8000 字に
  広げ、それでも切れる場合は読み方(lisp-read-file name_pattern / fs-read-file offset)を添える(a49dd79、S5 で計測)。
- ✅ **契約行の「re-run tests」**(P15 guided-contracts 023): パッチ前の契約結果に検証用の注記が付き、
  run-tests を繰り返した。契約行は「load-system してから replay で再確認」に(bca43bc、P15b で計測)。
- ✅ **stdio の待機が早期起床をタイムアウトと読む**(agent 側・legacy 側の両方): condition-wait を 1 回だけ
  呼んでいた。GC の信号などで早く戻ると、サーバーが応答済みでも「600 s でタイムアウト」。PR #14 の CI で
  compat-live が落ちて発覚。ループで待つように(390e018)。手元のベンチでも起こりうる。
- ✅ **cl-spec の判定ファイル**(Phase 2 生成器): ルートの `tests.lisp`(テスト登録)と `specs.lisp` を
  修正側として戻していた。判定側として PR の版を残し、採点前に戻す(0b7f798)。
- **scripted の言語知識の誤り**(中、P15): `remove-duplicates` の既定(最後を残す)や `(floor 1 2)` の値を
  誤り、「ビルドが古い」と結論して止まる。オラクルでは直らない層。scripted に「主張を repl-eval で
  確かめる」一手を許すか、guided へのエスカレーション(Phase 6)で扱う。
- **実リポジトリでの全文ヒントと dispatcher**(高、Phase 2/3): cl-spec の PR が触るファイルは中央値 96KB。
  scripted+hint の全文ヒントと template の dispatcher(全ソース引用)は成り立たない。局所化部品
  (Phase 3a)が前提。
- ✅ **template の restore が一度も効いていなかった**(高): 誤った編集を戻すのに snapshot を fs-write-file で
  書き戻していたが、cl-mcp は既存の .lisp の上書きを拒否する(2026-02 から、7 月の server でも)。結果を見ない
  設計だったので全件が黙って失敗(S3 で 28/28、P15t で 13/13)。再試行は編集後のテキストに当たり、PARK は
  壊れた編集を残した(作業ツリーを傷める)。テスト用 transport が上書きを受理していたので気づけなかった。
  編集の構造的な逆操作で戻す(`undo-edit-arguments`、2231a36)。transport も実 server どおり拒否するように。
  **教訓**: mock の寛容さが実 server の拒否を隠す。互換ゴールデンに「harness 自身が出す操作」も入れる。
- **guided の次の層: tool-call 構築と複数箇所の修正**(中、S5): 読み直し・再ロードのループは S5 で消えた。
  残る非 DONE は (1) lisp-patch-form の引数欠落(form_type/form_name なし、`patches` と個別引数の併用 —
  action-error-hint で「必須 4 引数」と例を返す余地)、(2) 同じ誤りが複数箇所にある修正の取りこぼし
  (003: import と 2 か所の呼び出し。修正後に旧記号を clgrep-search で数えて view に出せば気づける)、
  (3) 検証サイクルの停滞。どれも fixture 003 / 001 に集中しているので、n を増やして層ごとに数えてから着手。

## 2026-11-30 Phase 2 試走(cl-spec の merge 済み PR 10 件)由来

結果文書 `docs/benchmarks/results-2026-11-30-phase2-pilot.md`。✅ は同日に修正済み。

- ✅ **F7 モデルの `false` が `null` で届く**(高、全 dial): agent core の `parse-json`(t/nil 固定)も
  legacy の `parse-action`(yason 既定)も、JSON の `false`・`null`・`[]` をどれも NIL に読む。yason は NIL を
  `null` で書くので、`collapsed: false` が `collapsed: null` になる。7 月の cl-mcp は null を「指定なし」と
  読んで隠していたが、cl-mcp af1e611(2026-11、e22cf9e に含まれる)以降は真偽値の null を拒否する。
  試走で legacy の呼び出し 200 回中 51 回(26%)、guided 635 回中 26 回。S2/S3 の fixture でも legacy が
  20/92、16/89 回拒否されていた(fixture が小さいので 12/12 は解けていた)。environment が tools/list の
  型で引数を書き直す(真偽値の NIL → false、他の型の NIL → 省略、型を綴った文字列 → その値)。legacy は
  `false` を `yason:false` で保つ。互換シナリオ 35 と E16(40b0bc0)。**教訓**: 互換スイートに
  「モデルが書く値」(false・空配列・文字列の数値)を往復させるシナリオを入れる。
- ✅ **M1 tool 一覧に型・選択肢・単位がない**(高、guided): `fs-read-file`(文字単位)と `lisp-read-file`
  (行単位)が同じ `offset`/`limit` キーで並び、guided は .lisp を 60〜200 文字ずつ読んだ(342 回中 233 回が
  2000 文字未満、中央値 300 文字)。80 アクションを使い切った 5 run の主因。各キーに型・enum・整数の単位を
  出す(5a19bea、view あたり約 130 トークン増)。P2b で計測。
- ✅ **legacy の予算が fixture 用のまま**(bench): 20 ターン・4000 トークンで圧縮。実課題では 10/10 が
  最初の編集の前に切れた。`--legacy-budget matched`(80 回・16000 トークン、d21baec)。
- ✅ **パッチの `old_text` が空白でずれる**(高、全 dial): 試走で 13 回(guided 7・scripted 6)、S4 で 11 回、
  S5 で 7 回。guided pr212 は正しいフォームに 4 回連続で外して park(継続行の字下げを 22 と 19 で書いたが
  実際は 18)。environment が、書かれたとおりには無いが空白の連なりを無視すると一意に一致する `old_text` を
  ファイル自身のテキストに置き換える(一致が 0 か 2 以上、またはそのまま一致するなら触らない。578b3c5)。
  試走の 13 件を課題ファイルで再生すると 7 件が再アンカーされる(pr212 の 4 件すべて)。P2b には入っていない。
  cl-mcp 側の選択肢にもできる。
- **読み取りの費用**(高、Phase 3a): M1 の後も、guided はフォームを探すためにファイル全体を読む。
  局所化部品(失敗テスト → 呼ばれる記号 → `code-find` → `form_type`/`form_name` を view にピン止め)で
  直接フォームへ行かせる。
- ✅ **散文の返答が 3 回続くと guided は終わる**(高、P2b で 3/10 run): 返答は「次は〜を読む」と予告する
  1〜2 文で、後ろに JSON は無い(寛容な parse では拾えない)。止まった prompt を event log から組み立て直して
  標本を取ると、制約なしで 6/16、末尾に形式の一行を足して 5/8、`response_format: json_object` で 12/12 が
  有効なアクションだった。step prompt の末尾に一行(b089e85)、bench に `--json-mode on`(d241cfd)。
  **残り**: provider ごとのプロファイル(Phase 6 から前倒し)で JSON モードを既定にする。legacy にも同じ
  症状(P2b で 37 回)。
- **CL の知識の誤り**(中、Phase 6): scripted pr110 は `array-adjustable-p`・`vector-fill-pointer`(どちらも
  存在しない)と 2 次元配列の `length` で失敗し、「実行時の状態の問題」と結論した。プロジェクトのパッケージに
  intern された記号の UNDEFINED-FUNCTION には、名前の近い CL の記号(`adjustable-array-p`、`fill-pointer`)を
  添えられる。強いモデルへの昇格(Phase 6)も候補。
- **scripted + hint は実課題では成り立たない**(記録): 読み取りの手が無く、ヒントは 7〜209 KB の全文。
  10 run 中 6 run が初回でパッチなしに諦めた(うち 2 run は診断が正しかった)。fixture 用の dial として残す。

### P2b(2026-11-30、harness d21baec)由来

- ✅ **G1 未解決のテスト名の run-tests を停止則が空回りと数える**(高、guided): pr25 は
  基準実行 → 修飾なしのテスト名(verdict unresolved) → 基準実行、の 3 アクションで park した。view は 2 回目を
  「破棄した」と伝え、モデルはそれに従って基準を取り直していた。F1 は台帳だけを直していて、governor は
  `failed` の数だけを見ていた。0/0 の run も緑の run のように数を 0 に戻していた。台帳と governor が
  `run-tests-no-signal-reason` を共有する(bcd98c4)。
- **新しいトップレベルのフォームを足す手が分からない**(中、guided pr164): `defvar` を `lisp-patch-form` の
  `new_text` に既存フォームと並べて書き(cl-mcp: "trailing content after form")、キーを欠いたパッチも 2 回出して
  4 連続失敗で park。正しい道具は `lisp-edit-form` の `insert_after`。`action-error-hint` に
  "trailing content after form" → insert_after の案内を足す。`new_text` が「old_text のフォーム + 新しい
  トップレベルフォーム」なら insert_after に振り替える修復も可能。
- **未定義関数を「古いイメージ」と誤読する**(中、guided pr110): `vector-length`(存在しない)を書き、ロード時の
  style warning とテストのエラーの両方で cl-mcp が指摘したのに、40 アクションを worker の kill と再ロードに
  使った。上の「CL の知識の誤り」と同じ部品(近い名前の CL 記号を添える)が効く。view が「この警告は
  あなたの編集した関数の中」と結ぶ手もある。
- **外部でない記号をパッケージ修飾で書く**(低、guided pr212): `cl-spec/src/resolve:unknown-spec`(import している
  だけで export していない)。M2 で 4 回のミスは通るが、その後ロードで落ちる。`code-find` で記号の
  ホームパッケージを view に出すと防げる(Phase 3a の局所化部品の副産物)。
- **legacy は実課題でループする**(記録、Phase 3): 80 呼び出しでも編集 0 回(試走と合わせて 20 run)。呼び出しの
  62% が以前と同一の呼び出しで、1 つの `clgrep-search` を 65 回、退化して伸び続ける正規表現、45 回の履歴圧縮の
  後に同じ読み取りを 31 回。legacy には繰り返しの検出がない。実課題の parity の参照にはならない。
- **読み取りが view を埋める**(中、Phase 3a): 1 回の読み取りは先頭 8000 文字まで view に出るので、2 回で
  8000 トークンの予算がほぼ埋まる(散文で止まった 3 run の prompt は 33〜34K 文字)。予算を使い切った
  8 run は 80 アクション中 71〜79 が読み取り。局所化部品と、編集なしで読み続けたときの収束の促しを 3a で。

## 2026-11-30 Phase 5(サンドボックス)由来

- **緑の clean gate の後に、action の予算で park される**(低、kernel): `tools/sandbox/smoke.lisp` の mission を予算 10 手で走らせたときに起きた。
  - **数え方:** ハーネス自身の手も予算に数える。この run では、ベースラインの `load-system` と API の取得、clean gate の kill・load・run-tests と API の比較で 6 手だった。
  - **順番:** clean gate が緑で終わったあと、guided は次の手で finish を返す。しかし kernel はその手の前に governor の判定をするので、`actions: 10 >= 10` で park になった。
  - **報告:** `clean gate: PASS` なのに `parked` と出た。誤った done ではないので、I3 は守られている。分類の誤りである。
  - **起きる頻度:** P2c の 33 run(予算 80)では 0 件だった。
  - **直し方の候補:** governor が数える手を、モデルの手に限る(oracle が環境に出す action に印を付ける)。または、緑の gate の直後の 1 手は、finish なら予算の判定より先に通す。
  - **影響:** どちらも計測の条件を変えるので、P3a / P3c の後にする。
  - ✅ **2026-11-30:** Ornith の P2c 由来の stop gate(下)で覆った。governor が止める前に clean gate を走らせ、緑なら done にする。

## 2026-11-30 Ornith-1.5 での P2c 由来

結果文書 `docs/benchmarks/results-2026-11-30-phase3-ornith.md`。モデルは `ornith-ai/Ornith-1.5-35B-A3B-NVFP4`(12:37 に endpoint が切り替わり、計測をやり直すことになった)。完了は 2/40 で、Qwen3.8 は 8/33。

- ✅ **存在しないパスを、実在する末尾に付け替える**(高、environment。実装済み、計測は P3c の後):
  - **実装:** `%reroot-path`(`src/agent/environment.lisp`)。
    - 対象は読み取り系のツールだけ。
    - 規則は 2 つ。先頭の成分がルートにある `NAME.asd` の名前なら、それを落とす(裸の名前はルートそのもの)。そうでなければ、2 成分以上で最長の、実在する末尾に付け替える。
    - `..` を含むパスには触らない。
    - P2c の記録で再生すると、Ornith の読み取りの拒否 473 回中 247 回、Qwen3.8 の 33 回中 28 回を付け替える。
  - **規模:** cl-mcp が拒否した呼び出しは 2015 回中 621 回。そのうち 480 回が、何も指さないパスだった。全アクションの 24% にあたり、40 run 中 36 run で起きた。Qwen3.8 では 33 回。
  - **由来:**
    - 課題はテストをパッケージ名(`cl-spec/tests/map-spec-test::…`)で、受け入れ条件をテストシステム名(`cl-spec/tests`)で書く。
    - package-inferred では、`cl-spec/tests/map-spec-test` は `tests/map-spec-test.lisp` にある。システム名はディレクトリではない。
    - 両モデルとも、パッケージ名をパスとして書いた。エラー文は「存在しない」としか言わない。
  - **回収できる数:** 末尾がルートの下に実在するのは、480 回中 260 回。
    - 先頭の `cl-spec/` を落とすだけで足りるのが 163 回。
    - 架空の絶対ルートの後ろにあるのが 71 回。
    - そのほかの架空の接頭辞の後ろにあるのが 26 回。
    - ほかに、裸の `cl-spec` が 17 回あった(ルートのつもり)。
    - Qwen3.8 では、33 回中 28 回を回収できる。
  - **直し方:**
    - environment が、存在しない `path` / `file_path` を、ルートの下に実在する最長の末尾に書き換える。書き換えは `normalized_arguments` に記録する(F7 や再アンカーと同じ層)。
    - 書き込み系では、protected・scope の判定より前に書き換える。書き換え先がルートの外になることはない。
    - エラー文にも添える:「パスはプロジェクトのルートからの相対。package-inferred のパッケージ `cl-spec/src/x` は `src/x.lisp`」。
  - **計測:** P3c の後に、P3c と対にして測る。
- ✅ **park の前に clean gate を通す**(中、kernel。実装済み、計測は P3c の後):
  - **実装:** kernel の `policy-stop-gate`。
    - governor が run を止める(park・abort)前に、policy の stop gate を consult する。緑なら done にし、理由は「clean verification green at the stop gate (…)」とする。
    - llm-step-policy(guided・self-directed)は、ソースへのパッチが 1 つでも入っていれば clean gate を返す。
    - stop gate は、decide を委ねる policy にも委ねる。
      - mission の wrapper は、そのまま委譲する。人への依頼は、park で終わったときだけ積む。
      - adaptive は、いまの段に委ねる。
      - authoring は、fix の段でだけ fix dial に委ねる。
    - scripted と template は、既定の NIL のままにする。7 月の fixture の手順を変えないためである。
    - `analyze.py endings` は、これを `done at the stop gate` として分けて数える。
  - **事例(Ornith P2c の pr164-r3):**
    - 15 手目の挿入で修正は完成していた。独立採点は緑。
    - その後モデルは、`.lisp` を `fs-write-file` で 3 回上書きしようとして拒否された。続いて、存在しないフォームへの `lisp-edit-form` が失敗した。この 4 連続の失敗パッチで park になった。
    - 修正の後、テストは一度も走っていない。
  - **関係:** Phase 5 の「緑の clean gate の後に、予算で park される」と同じ穴である。タスクのテストが緑のまま止まっても、ハーネスはそれを見ない。
  - **直し方の候補:**
    - governor が park を決めたら、先に clean gate を走らせる。緑なら done にし、報告に停止の理由を「park の時点で clean gate が緑」と出す。
    - これで上の 2 件を一つの直しで覆える。
  - **影響:**
    - I3 は保たれる(done には緑の clean gate が要る)。
    - 費用は、park した run ごとに gate 1 回。
    - 計測の条件を変えるので、P3c の後にする。
- **起きていないハーネスの不具合を理由に諦める**(中、モデル依存):
  - **規模:** 6/40 run が give-up で終わった。Qwen3.8 は 0/33。
  - **事例:** うち 3 run は、起きていない不具合を理由にした。
    - pr153-r3 は 3 手で「fs-read-file が全パスで 400 でブロックされている」と書いた。実際には fs-read-file を一度も呼んでいない。
    - pr25-r2 は、自分が書いた誤ったパスを「サンドボックスのパスがずれた」とした。
    - pr201-r4 は、自分の呼び出しの誤り(CL-USER での `(load-system …)`、存在しない `cl-spec:load-system`)を「環境の問題」とした。
  - **候補:** 編集の前で、予算が多く残っているうちの give-up を一度だけ差し戻す。そのとき、ログの事実(呼んでいないツール、拒否の原因)を view に出す。
  - **扱い:** まず記録だけにする。
- **引数の組み立て**(低、モデル依存):
  - **件数:**
    - 必須の引数を欠いた呼び出しが 29 回。ツール一覧には `*` で必須の印が出ている。
    - `lisp-edit-form` の replace に、定義の本体だけを渡したのが 12 回。
    - `.lisp` を `fs-write-file` で上書きしようとしたのが 5 回。
    - `run-tests` に `framework: asdf` と `test` を併用したのが 6 run。選択実行は Rove のみ。
  - **候補:**
    - 最後のものは、`test` / `tests` があるとき `framework` を落とせば通る。
    - ほかは、エラー文の案内で足りるかを見る。

## 2026-11-30 Ornith-1.5 での P3a 由来

結果文書 `docs/benchmarks/results-2026-11-30-phase3-ornith.md` § P3a。spectrum probe(Phase 3a)を足した P3a は、P2c と対にして完了 1/40(P2c は 2/40)。Suspects は正しかった(24 run 中 20 run)が、遅いか、来なかった。

- ✅ **probe がモデルの最初の手の前に走らない**(高、guided。実装済み、計測は P3e):
  - **規模:** probe が走ったのは action 2〜59(中央値 19)。40 run 中 13 run では走らなかった。10 run はモデルが赤いテストを一度も走らせず、3 run は解決しないテスト名しか走らせなかった。
  - **原因:** 設計(`2026-11-30-spectrum-localization-design.md` §1)は「ベースラインの赤を観測した後」に probe を送る。だが bench の経路(`run-mission`)では、誰もベースラインを走らせない。guided はモデル自身の最初の赤い run を待っていた。
  - **実装:** guided の `%harness-step`。テストがまだ一度も走っていなければ、ハーネスが canonical の verify を自分で走らせ、赤なら続けて probe を送る。
    - green-stop は、ハーネス自身のベースラインの run を数えない。開始時点で受け入れ条件を満たすミッションが、最初の手で終わらないようにするため。
    - governor は、ベースラインの赤を「停滞した検証」の 1 回目に数える(設計どおり。閾値 3 は観測フェーズの 1 回を見込んでいる)。ベースラインの後、モデルが編集せずに続けて 2 回走らせると park になる。
    - ハーネスの手(ベースラインと probe)は、そのツールが action space にあるときだけ送る。action space の外の呼び出しは event log に残らないので、`generic-mcp` の条件では probe が毎ステップ送り直され、モデルに手番が回らなかった(P3a のコードからあった穴。実際の計測は `runtime-native` なので、当たっていない)。
- ✅ **`SYSTEM-LOAD` の番兵で probe を使い切る**(中、guided。実装済み、計測は P3e):
  - **事例:** pr110-r1、pr164-r2、pr212-r3。モデルの編集でテストシステムが読み込めなくなり、最初の赤が `SYSTEM-LOAD`(verdict `load-failed`)だった。probe はそれを失敗テストと取り違え、「no rove test of the project is loaded」で終わった。probe は一度きりなので、機会はそれで尽きた。
  - **実装:** probe の失敗テスト名と、足りない名前を探す理由から、`SYSTEM-LOAD` を除く。probe は本物の失敗テストを待つ。
- **正しい Suspects が完了に結びつかない**(記録のみ、モデル依存):
  - pr110 r2〜r4: 修正フォームが 1 位。モデルは 3〜17 回編集したが、テストは赤のままだった。ここでの律速は、修正そのものを書くこと。
  - pr54 r1〜r2(1 位)と pr215 r1〜r3(4 位): 一度も編集しなかった。3 run は予算で、1 run は stall rule で終わり、1 run は諦めた。
- **finding は行動予算に数えない**(低、記録のみ):
  - pr212-r1 は 73 行動と 77 件の finding で、kernel の 150 ステップ上限に達した。80 行動の予算より先だった。
  - finding も 1 回のモデル呼び出しである。150 ステップの上限が歯止めになっているので、いまは記録だけにする。
- **存在しないパスの率がスイープの間で揺れる**(計測上の注意):
  - P2c 23.8% → P3a 7.4%。だが P3a のハーネスは、probe が走るまで P2c と同じ view を出す。率は probe の前(9.1%)でも、probe のない run(10.1%)でも低かった。
  - P2c の中でも、繰り返しごとに 36% → 20% → 18% → 16% と下がっていた。原因はハーネスの外にあり、ここからは見えない。
  - **扱い:** P3d のパスの効果は、スイープ間の率ではなく、同じ run の中で比べる(付け替えた読み取り対、なお拒否された読み取り)。

## 2026-11-30 Ornith-1.5 での P3c 由来

結果文書 `docs/benchmarks/results-2026-11-30-phase3-ornith.md` § P3c。予算の見える化(317cba7)と名前つき読み取りの縮約(d963572)を足した P3c は、P3a と対にして完了 1/40(P3a も 1/40)。一度も編集しなかった run は 21 → 17。予算で切れた run は 12 のまま。

- **読み取りに使えない一手**(高、guided。記録のみ、設計待ち):
  - **規模:** 静かな連続が 30 に達した run は 19。そのあと 5 手以内に編集したのは 1 run。予算に触れた理由は 9 run にあったが、8 run は 69 手目より後で、直後の手は 6 run が読み取りだった。
  - **見立て:** view の警告は読まれても、行動を変えない。Ornith は「正しく編集するためにもう一度読む」を最後まで続ける。
  - **案:** 静かな連続が長くなったとき、または残りの手が少ないとき、guided が一手だけ編集ツールと give-up しか出さない。あるいは、編集をハーネスの手として求める。どの手でどのツールを出すかは方針の設計なので、設計を先に書く。
- **Ornith の大きな読み取りの形**(中、change ledger。記録のみ):
  - **規模:** §2.5 の縮約で収まるのは、P3c の 8000 文字越え 80 件のうち 17 件(Qwen3.8 の P2c は 463 件のうち 302 件)。残る 63 件は `content_pattern` 付き 42、`collapsed: false` 19、名前だけ 2。
  - Ornith は `content_pattern` に関数名を渡すので、呼び出し側まで展開される(pr54: `validate-fixture-replay` の 12 行と、135 行の呼び出し側)。
  - Ornith は Lisp を主に fs-read-file で読む(1 run あたり 25 回、lisp-read-file は 8 回)。P3c では 464 件が 8000 文字を越え、取り込みは先頭だけを残した。
  - **案:** Lisp ソースの大きな fs-read-file は、先頭ではなくファイルの outline を残す(次の読み取りでフォームを名指しできる)。`content_pattern` の読み取りは、パターンと同じ名前のフォームを呼び出し側より先に残す。
- **反復による park が 4 → 0**(記録のみ):
  - P3a の反復は fs-read-file と fs-list-directory のループで、P3c の 2 つの変更はどちらも触れない。効果とは数えない。
- **存在しないパスの率が逆向きに揺れた**(計測上の注意):
  - P3a 7.4% → P3c 17.1%。この経路は変えていない。P3a で記録した揺れの、逆向きである。P3d は run の中で比べる(既定どおり)。

## 2026-11-30 Ornith-1.5 での P3d 由来

結果文書 `docs/benchmarks/results-2026-11-30-phase3-ornith.md` § P3d。読み取りパスの付け替えと stop gate(e7551a6)を足した P3d は、P3c と対にして完了 0/40(P3c は 1/40)。付け替えは設計どおりに効いたが、完了は動かなかった。

- **付け替え規則の 2 つの穴**(低、environment。記録のみ):
  - **規模:** P3d で拒否された 76 件のうち 8 件。それ以前のスイープでは、再生して 3〜6 件ずつ。
  - システム名(`NAME.asd`)を落とすのは、パスの先頭にあるときだけ。`projects/common-cl/cl-spec/src` のように途中にあると落とさない(6 件)。
  - ルートの外の絶対パスは、先にルートの下に読み替えて存在を確かめる。`/src/backends/x.lisp` は読み替えると存在するので、規則はそのまま通し、cl-mcp がルートの外として拒否する(2 件)。
  - **案:** 途中のシステム名までを落とす。ルートの外の絶対パスは、相対に読んだもの全体を最初の候補にする。
- **付け替えたことをモデルに伝えない**(低、view。記録のみ):
  - 付け替えは action event に残るが、view には出ない。pr153-r4 は同じ誤ったパスを 13 回送った。読み取りはすべて成功したので、失った手はない。
  - **案:** 結果に「このパスとして読んだ」と一行添える。書き込みのパスは付け替えないので、モデルが正しいパスで書けるようになる。
- **付け替えでも拾えないパス**(記録のみ):
  - 残る 76 件の内訳は、ルートの下に似た名前もない 32、同じ名前が別のディレクトリにある 17、拡張子の欠落・誤り 13、ほか 14。
  - 名前だけで探すのは、別のファイルに当たりうるので、設計で避けている。モデル側の誤りとして残す。
- **stop gate が拾うべき run がなかった**(記録のみ):
  - ソースの patch がある状態で governor が止めた 9 run すべてで gate を走らせ、9 run とも赤だった(テストが赤 4、読み込み失敗 4、worker のヒープ枯渇 1)。独立採点が緑の run は 40 run 中 0。
  - 費用は止まる run ごとに 1 回(0.3〜62 秒)。P2c の pr164-r3 のような run が出るまで、効果は測れない。

## 2026-12-01 Ornith-1.5 での P3e 由来

結果文書 `docs/benchmarks/results-2026-11-30-phase3-ornith.md` § P3e。最初の一手の前にベースラインのテストと probe を走らせる P3e(81bb517)は、P3d と対にして完了 0/40(P3d も 0/40)。probe は全 40 run で 2 手目に走り、36 run で正しい候補を出した。それでも、一度も編集しなかった run は 20(P3d は 19)で減らなかった。モデルは読むのをやめる代わりに諦めた。

- **一部だけの置き換えに `lisp-patch-form` を案内する**(中、environment。記録のみ):
  - **規模:** P3e で断られた編集 62 件のうち 22 件。それ以前のスイープでも 12〜23 件ずつ。
  - `lisp-edit-form` の replace に定義の一部だけを渡すと、`%body-only-replace` が断る。cl-mcp に通すと定義全体がその断片に置き換わるので、断ること自体は正しい。
  - 断る文面は「定義全体を渡せ」と言うだけで、一部を変える道具を示さない。モデルは同じ形を送り直した。pr179-r4 は PR の修正行そのもの `(case-name (and case (function-case-name case)))` を、この形で 3 回送った。
  - **案:** 文面に「定義の一部を変えるなら lisp-patch-form(old_text はフォームから写す)」と添える。
- **略記の `form_type` を定義子として読む**(低、environment。記録のみ):
  - **規模:** P3e で 13 件(6 run)。それ以前のスイープでは 1〜4 件ずつ。
  - `class`・`package`・`method`・`condition` を送り、cl-mcp に「その種類のフォームはない」と断られ、同じ値で送り直した。
  - **案:** `class` を `defclass`、`package` を `defpackage`、`method` を `defmethod`、`condition` を `define-condition` と読み替える。`var` は `defvar`・`defparameter`・定数のどれか決まらないので、断ったままにする。
- **編集のパスも読み取りと同じ規則で付け替える**(低、environment。要判断):
  - **規模:** P3e で 7 件(4 run)。それ以前のスイープでは 0〜4 件ずつ。
  - `/data/`・`/workspace/` のような架空のルートを実在のパスの前に付けて書き込み、ルートの外として断られた。4 run とも、パッチ失敗の連続で止まった。
  - 書き込みは付け替えないと決めて e7551a6 を入れた(別のファイルを書き換えうるため)。ルートの外か、何も指さないパスで、その末尾が実在する場合だけに限る案。
- **最初の編集の前の諦めを一度だけ断る**(中、policy。記録のみ):
  - **規模:** P3e で諦めた 15 run のうち 11 run が理由に PR の修正フォームの名前を挙げ、そのうち 8 run は一度も編集を送っていない(P2c〜P3d では 1〜3 run)。
  - 理由文は修正を説明したうえで、手を出さない:「安全にパッチを当てられない」(pr179-r3)、「推測で直すより」(pr215-r3)、「調査はほぼ完了」(pr212-r4)。
  - **案:** 編集を一度も送っていない諦めは一度だけ断り、Suspects とモデル自身の最後の finding を返して、そこに書いた編集を求める。
  - P3c で挙げた「読み取りに使えない一手」はこれに置き換える。P3e のモデルは読むのをやめるときに諦めを選んだので、編集と諦めだけを許す一手では同じ諦めに当たる。
- **予算の節の手数表示が、早い諦めの口実になっている疑い**(中、view。記録のみ):
  - 予算の節が入る前(P2c・P3a)は、諦めの理由が手数の予算を挙げたことはなかった(14 件中 0)。入った P3c 以降は 36 件中 15 件が挙げ、うち 13 件は 20 手以上残っていた。pr215-r1 は 10 手目に「使える予算の内では終えられない」と書いた。画面には残り 70 手と出ていた。
  - スイープをまたいだ相関で、因果は示していない。
  - **案:** 同じハーネスで、手数の行を終盤(残り手数が少ないとき)だけ出す版と比べる。
- **probe の候補は正しいが、編集に結びつかない**(記録のみ):
  - 一度も編集しなかった 20 run のうち 16 run は、最初の画面に正しい候補があった。候補を名前で読むか編集した run は 40 run 中 24(P3d は 26 run 中 12)。
  - 位置の特定はもうボトルネックではない。残る層は、編集すると決めることと、編集の呼び出しを正しく組むこと。
