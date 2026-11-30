# Phase 2 — 実課題ベンチ(リポジトリ履歴由来) Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:executing-plans. U2(課題元)は 2026-11-29 に
> 決定済み: cl-spec を主な課題元、cl-harness 自身の履歴を補助、cl-mcp は見送り(§0)。

**Goal:** 1 ファイル 1 バグの fixture ではなく、merge 済み PR から作った「修正を戻して回帰テストだけ残す」課題で、
各 dial の完遂率・時間・費用と**律速**を測る。結果で Phase 3〜6 の優先順位を決める。

**Architecture:** 課題生成器(git + gh、LLM 不使用)が PR ごとに開始状態・受入テスト・参照状態を作り、
校正器が「参照で全採点緑・開始で受入テスト赤・無関係なテストは緑・決定的」を確かめてから登録する。
実行と採点は Phase 1 の `tools/bench/`(固定スナップショット、逐次、manifest、独立採点)をそのまま使う。

Spec: `docs/superpowers/specs/2026-11-29-practical-readiness-roadmap-design.md` Phase 2、
cl-mcp `docs/superpowers/specs/2026-10-23-autonomous-development-benchmark-design.md` §5〜§8。

## 0. 2026-11-29 の実測(課題元の判断材料)

- **cl-mcp の履歴は cl-mcp 自身の worker で扱えない。** 現行 server(e22cf9e)の worker に cl-mcp の
  過去チェックアウトをプロジェクトとしてロードすると、1 週間前(0419eb0)・v3.2.0・9 月(25d693a)の
  いずれも `COMPILE-FILE-ERROR`。原因は package variance(worker には server 側の cl-mcp パッケージが
  載っており、export の違うチェックアウトはロードを拒否される)。構造的な制約で、課題側の工夫では直らない。
- **cl-spec の履歴は使える見込み。** cl-spec は worker に事前ロードされない(cl-spec ツールグループを
  有効にしない限り)。merge 済み PR 103 件、うち src/ と tests/ の両方を触るもの 84 件、
  src が 3 ファイル以下は 47 件(2026-09-12〜11-28)。cl-spec は自前の契約(`cl-spec/specs`)を持つので、
  Phase 1.5 の契約オラクルを隠し採点にも使える。
- cl-mcp を課題元にするには「エージェントの検証を別プロセスで行う」モード(worker にプロジェクトを
  ロードしない)が要る。runtime-native の利点が消えるので、優先度は低い。

推奨(U2): **cl-spec を主な課題元にする。** cl-harness 自身の履歴を補助に使う。cl-mcp は別プロセス検証モードを
作るまで見送る。(2026-11-29 に決定。)

### 0.1 cl-spec の課題化と校正(2026-11-29、cl-mcp e22cf9e)

- merge 済み PR 105 件のうち、判定側と修正側の両方を触り、修正側が 3 ファイル以下のもの 45 件。
  deftest の追加・変更が無い 2 件(#53, #107)を除いた 43 件を課題にした。
- 校正の結果(`~/.local/share/cl-harness/tasks/calibration-2026-11-29-cl-spec.jsonl`):

  | class | 件数 |
  |---|---|
  | **usable** | **30**(70%) |
  | load-red(修正がテストのコンパイルに要る API を足す、別枠) | 5 |
  | start-green(修正前から受入が緑) | 4 |
  | collateral(受入以外も落ちる) | 4 |
  | nondeterministic / reference-red | 0 / 0 |

  参照状態の 2 回の実行は全課題で一致した。校正は 1 課題あたり中央値 103 秒(新しいサーバー 3 回、全テスト 3 回)。
- usable 30 件: #25 #50 #51 #54 #94 #106 #110 #121 #122 #141 #153 #161 #163 #164 #165 #177 #179 #180 #181 #182
  #187 #194 #196 #201 #205 #211 #212 #213 #214 #215。
- 試走: PR 番号に沿って等間隔に 10 件(#25 #54 #110 #153 #164 #179 #182 #201 #212 #215)を、
  legacy(blind)・guided(blind)・scripted + scope ヒントで各 1 回。

### 0.2 試走の結果(2026-11-30、`docs/benchmarks/results-2026-11-30-phase2-pilot.md`)

- **完遂:** guided 2/10。2 件とも採点は緑。legacy と scripted + hint は 0/10。静かな誤完了は 0、I3 違反も 0。
- **局所化は律速ではなかった。** legacy と guided は 20 run すべてで修正対象のファイルを読み、
  そのうち 13 run は修正するフォームを name_pattern で読んでいた。
- **律速の上位 2 層:**
  - **予算:** 失敗 28 run のうち 15 run を終わらせた。
    - legacy は 7 月の上限(20 ターン)を、最初の編集の前に使い切った(10/10)。
    - guided は 80 アクションのほとんどを読み取りに使った(5 run)。
  - **tool-call 構築:** 予算を食った原因でもある。
    - 単位: view の tool 一覧では `fs-read-file`(文字単位)と `lisp-read-file`(行単位)の
      offset/limit が同じキーで、型も単位も出ていなかった。guided の `fs-read-file` 342 回のうち
      233 回が 2000 文字未満で、中央値は 300 文字。
    - 型: 整数や配列を文字列で書いた(25 回)。
    - パッチ: `old_text` の空白ずれ(13 回、うち 1 run は park)。
- **環境: harness の不具合 F7。** モデルの `false` を `null` で送っていた
  (cl-mcp af1e611 以降は真偽値の null を拒否)。legacy の呼び出しの 26%、guided の 4% が拒否された。
- **その他:**
  - 停止判断: scripted + hint は 6/10 が初回で、パッチなしに諦めた。
  - CL の知識: 存在しない関数名を使った(1 run)。
  - 返答形式: 散文の返答が続いた(2 run)。
- **対策(2026-11-30):**
  - F7 を修正(40b0bc0)。
  - tool 一覧に型・選択肢・単位を出す(M1、5a19bea)。
  - legacy の予算を next に揃える `--legacy-budget matched`(d21baec)。
- **P2b(2026-11-30、harness d21baec、n=1):** 同じ 10 件・同じ pin で再計測した。
  - **完遂:** guided 0/10(試走で解けた pr25・pr110 が別の止まり方をした。符号検定 p = 0.5)、
    legacy(matched)0/10。guided は temperature を送らずサーバーがサンプリングするので、n=1 では
    変化とノイズを分けられない。
  - **修正の効果:**
    - 拒否された呼び出しは 76 → 31 に減った。真偽値と JSON 型の拒否は 0 になった。
    - 2000 文字未満の読み取りは 233 → 9。
    - 80 アクションを使い切った run は 5 → 3。
  - **止まり方が手前に移った:**
    - 散文の返答 3 連続(3 run)。返答は「次は〜を読む」と予告する 1〜2 文で、後ろに JSON は無い。
    - 停止則(2 run)。1 件は harness の不具合 G1(未解決のテスト名の run-tests を空回りと数えた)、
      もう 1 件は存在しない関数 `vector-length` を書いた CL の知識の問題。
    - パッチの連続失敗(2 run)。
  - **legacy:** 80 呼び出しでも編集は 0 回(試走と合わせて 20 run で 0 回)。呼び出しの 62% が
    以前と同一の呼び出しの繰り返しで、律速は予算ではなくループ。
  - **追加の修正:**
    - G1(bcd98c4)。
    - step prompt の末尾に返答形式の一行を足した(b089e85)。
    - `sweep.sh --json-mode on`(d241cfd、response_format json_object)。止まった prompt を event log から
      組み立て直して標本を取ると、制約なしで 6/16、末尾の一行つきで 5/8、JSON モードで 12/12 が有効な
      アクションだった(`tools/bench/prompt-probe.lisp`)。
- **P2c(実行中):** harness d241cfd、guided、`--json-mode on`、同じ 10 件で n=4。Phase 3a と対で比べる基準値になる。

### 0.3 チェックポイントの結論(2026-11-30)

失敗した guided run 18 件(試走と P2b)を、止めた層で数えた:

| 層 | 件数 | 施策 |
|---|---|---|
| 予算(80 アクション、うち 71〜79 が読み取り) | 8 | Phase 3a の局所化部品 |
| 返答形式(散文 3 連続) | 4 | 出力の制約(bench の JSON モードは実装済み。モデル別プロファイルへ) |
| tool-call 構築(パッチ 4 連続失敗) | 3 | M2、編集のヒント、3a のフォーム特定 |
| 停止則(harness の不具合 G1 / 複数箇所の修正が半分 / CL の知識) | 1 / 1 / 1 | G1 修正済み / 3a・3b / Phase 6 の昇格 |

**順位:**
1. Phase 3a(局所化の部品)。
2. 出力の制約をモデル別プロファイルへ。Phase 6 から一部を前倒しする。
3. Phase 4。
4. Phase 3b/3c。
5. Phase 5。
6. Phase 6 の残り。

Phase 3 の parity の関門は定義し直す。legacy は実課題の参照にならない(20 run で編集 0 回)。
そこで fixture での parity は回帰の基準として残し、実課題では next の dial どうしを比べる。
詳細: `docs/benchmarks/results-2026-11-30-phase2-pilot.md` § Checkpoint。

## 1. 課題生成器 `tools/tasks/mine_pr.py`(実装済み 2026-11-29)

PR ごとに(LLM も Lisp も使わない):
1. `gh pr view N --json number,title,body,mergeCommit,closingIssuesReferences`。
2. 参照状態 = merge コミット。開始状態 = merge コミットから、**判定側以外**の変更 Lisp ファイル(.lisp/.asd)を
   第 1 親の内容に戻したもの(追加ファイルは削除)。判定側 = `tests/` `test/` `t/` `specs/` 配下と、ルート直下の
   `tests.lisp` `specs.lisp` `*-test(s)/-spec(s)/-fixture(s).lisp`。判定側の変更は PR の版のまま残す = 受入テスト。
   (cl-spec はテストパッケージをルートの `tests.lisp` に登録し、自前の契約を `specs.lisp` に置く。初版はこれを
   修正側として戻したため、PR が足したテストファイルが読み込まれず、開始状態が「受入テスト不在の緑」になった。)
3. 受入テスト名 = PR が追加・変更した deftest(判定側 .lisp の差分をフォーム単位で比較)。
4. 課題文 = リンクされた issue の題と本文(先頭 2000 字)。無ければ PR タイトル。PR 本文(解法を含みうる)は使わない。
5. `~/.local/share/cl-harness/tasks/<repo>-pr<N>/`:`task.json`(system、test-system、受入テスト名、
   scope = PR が触った修正側ファイル、judge-paths = 採点前に戻す判定側、issue、source = pr/merge/parent)、
   `fixture/`(`git archive` の展開)、`reference/`(PR の版、sandbox には入れない)。リポジトリ内には置かない
   (サイズと著作権の両面で)。git から再生成できる。

## 2. 校正器(`tools/bench/calibrate.lisp` の拡張、実装済み)

新しい pinned cl-mcp で、開始状態 1 回・参照状態 2 回、受入テスト(スコープ実行)と全テストを走らせて分類する
(`CLH_CALIBRATE_OUT` に 1 課題 1 行の JSON)。
- `usable`: 開始状態でスイートが走り、落ちるのは受入テストだけ(全体の失敗数 = 受入の失敗数、テスト総数が参照と同じ)。
  参照状態は全緑で 2 回とも同じ。
- 除外: `reference-red`(参照が緑でない)、`nondeterministic`(参照 2 回が違う)、`start-green`(修正前から受入が緑)、
  `collateral`(受入以外も落ちる)。
- `load-red`(開始状態がロードできない = 修正がテストのコンパイルに要る API を足す)は別枠で数える。
- 未実装: cl-spec 自前の契約(`cl-spec/specs`)の verified 確認、所要時間からの採点タイムアウトの校正。

## 3. 実行と採点(実装済み)

- `sweep.sh --task-root ~/.local/share/cl-harness/tasks --fixtures "cl-spec-pr214 ..."`(task root は manifest に固定)。
  課題ごとに専用 sandbox、新しい cl-mcp。cl-spec 課題では cl-spec ツールグループは使わない(修理対象が cl-spec 自身)。
- 採点: 判定側(tests/ と judge-paths)を fixture 原本に戻したコピーで、新しい cl-mcp で全テストと受入テスト
  (スコープ実行)。`grade_acceptance_*`、`task_kind: "pr"`。静かな誤完了 = DONE かつ採点が赤。
- `--hint` は PR の scope ファイルを見せる。ただし scope は中央値 96KB(最大 292KB)あり、全文ヒントは
  実リポジトリでは現実的でない。template の dispatcher(全ソースを引用)も同じ理由で対象外。
- 停止理由は 10/23 §7 の分類(finished / time_limit / agent_error / tool_setup_error /
  infrastructure_error)を metadata に追加。

## 4. 測るもの

- dial(legacy / guided / scripted+hint / template)× 課題、n≥2 で予備、律速が見えたら n≥4。
- 主指標: 予算内完遂率、一完遂あたりの時間と LLM 呼び出し。
- 律速の分類(event log から自動集計): 局所化(正しいファイル・フォームに到達したか)、tool-call 構築
  (拒否・不正引数の率)、検証の呼び出し(誤スコープ・誤システム)、停止判断(緑の後の空回り)、
  予算切れ、環境(ロード失敗・タイムアウト)。
- チェックポイント: 分類の上位 2 層に対する施策を Phase 3〜6 から選ぶ。
