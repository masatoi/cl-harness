# Phase 1 — 現行 cl-mcp での再現・互換テスト・CI Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** cl-mcp の応答が変わったときに cl-harness のどこが壊れるかを自動で検出でき、現行 cl-mcp + 現行モデルでの基準値が取り直されている状態にする。

**Architecture:** 固定したシナリオ列を実 cl-mcp に流して生の応答を「ゴールデン」として保存し、それを cl-harness の**実際の投影コード**(verification-ledger / verification-oracle / template の resolved-p / authoring の red-green 判定 / legacy verify / kernel のエラー検出)に通して導出状態を検証する。同じ期待値をライブの cl-mcp 子プロセスにも適用し(`cl-harness/compat` システム)、cl-harness と cl-mcp の両 CI から呼ぶ。計測は cl-harness と cl-mcp を sha でスナップショットして固定し、逐次 sweep と集計をリポジトリに置く。

**Tech Stack:** SBCL 2.5.0 + Roswell + ASDF package-inferred-system、Rove、yason、cl-mcp 3.3.0(stdio)、GitHub Actions、bash + python3(標準ライブラリのみ、ベンチの集計)。

Spec: `docs/superpowers/specs/2026-11-29-practical-readiness-roadmap-design.md`(§1.1 の差分 D1〜D7 が根拠)。

## Global Constraints

- Lisp ソースの読み書きは cl-mcp ツールのみ(`lisp-edit-form` / `lisp-patch-form` / 新規は `fs-write-file`)。
- Google Common Lisp Style、2 スペース、≤100 桁、トップレベル間 1 行空け、公開関数に docstring。
- `defpackage` に `:local-nicknames` を書かない(UIOP 3.3.1 の ECASE で落ちる)。
- 新しいソースファイルは `cl-harness.asd` の `:depends-on` 連鎖に足す。テストは `tests/` 以下、`*-test.lisp`。
- テストは `run-tests`(cl-mcp ツール)で `cl-harness/tests` / `cl-harness-next/tests`。コミット前に mallet。
- 互換修正の原則: **7/18 の挙動を新しい応答形式の下で復元する**。判定は fail-closed(迷ったら「緑ではない」)。
- ライブ互換テストとベンチは standalone プロセス(`ros run --load`)で走らせる。cl-mcp の `repl-eval` から子 cl-mcp を spawn しない(pool が無効になり clean 検証が名目化する)。
- ベンチ結果は `~/.local/share/cl-harness/bench/` に置く(`/tmp` と scratchpad は消える)。
- LLM endpoint は逐次のみ。
- リモートへの push / PR は作らない(ユーザー承認待ち、spec §3 U1)。

---

## File Structure

| File | 役割 |
|---|---|
| `tests/develop-bench-test.lisp` (modify) | fixture 解決を `asdf:system-relative-pathname` に(dpd 非依存) |
| `src/agent/mcp-stdio.lisp` (modify) | `pinned-stdio-command`: cl-mcp ツリーを `CL_SOURCE_REGISTRY` で固定する argv |
| `src/agent/projection.lisp` (modify) | `result-status-error-message`(load-system の `status:"error"` 判定の唯一の実装)、`result-error-p` がそれを含む |
| `src/agent/kernel.lisp` (modify) | `%result-error-text` が status error も last-action-error にする |
| `src/agent/verification-ledger.lisp` (modify) | `verdict` による破棄(unresolved / result-unknown / no-tests-ran / all-skipped / pass-incomplete) |
| `src/agent/verification-oracle.lisp` (modify) | clean gate は正の証拠のみ合格(verdict pass か無し、`passed>0`、`failed=0`)、status error のロードは失敗 |
| `src/agent/template-protocol.lisp` (modify) | `%mentions` はパッケージ接頭辞を除いて照合 |
| `src/agent/template-policy.lisp`, `src/agent/authoring-policy.lisp` (modify) | 重複していた `%load-status-error-message` を共通関数へ委譲 |
| `src/verify.lisp` (modify) | legacy: status error のロードを `:load-failed` に |
| `tests/compat/scenarios.lisp` (create) | シナリオ定義(キャプチャとライブ互換テストで共有) |
| `tests/compat/expectations.lisp` (create) | 応答 provider を受け取り意味を検証する関数群(ゴールデン・ライブで共有) |
| `tests/compat/golden-test.lisp` (create) | ゴールデン応答でのオフライン互換テスト(通常スイート) |
| `tests/compat/live-test.lisp` (create) | 実 cl-mcp でのライブ互換テスト(`cl-harness/compat`) |
| `tests/compat/golden/<sha>/*.json` (create) | 正規化済みゴールデン応答(`db9f5fa`=7/18、`e22cf9e`=11/29) |
| `tools/compat/capture-golden.lisp` (create) | ゴールデンのキャプチャ |
| `tools/compat/run-live.lisp` (create) | ライブ互換テストの standalone ランナー(CI 用、失敗で非 0 終了) |
| `tools/ci/compile-check.lisp` (create) | cl-harness 系サブシステムだけを強制再コンパイルし、full WARNING で失敗 |
| `.github/workflows/ci.yml`, `.github/workflows/lint.yml` (create) | cl-harness の CI |
| cl-mcp `.github/workflows/cl-harness-compat.yml` (create, cl-mcp リポジトリの別ブランチ) | cl-mcp 側の互換ジョブ |
| `tools/bench/snapshot.sh` (create) | `git archive` で sha のスナップショットを作る |
| `tools/bench/run-fixture.lisp` (create) | 1 fixture × 1 dial の mission ランナー(legacy / scripted / guided / template) |
| `tools/bench/sweep.sh` (create) | 逐次 sweep + manifest + endpoint 生存待ち |
| `tools/bench/aggregate.py` (create) | 集計(表・平均・標準偏差・対応比較・符号検定) |
| `tools/bench/README.md` (create) | 再現手順 |
| `docs/benchmarks/results-2026-11-29-current-cl-mcp-reproduction.md` (create) | 再測定の結果 |

---

### Task 1: テストの dpd 依存を除く

**Files:** Modify `tests/develop-bench-test.lisp` (`%suite-dir`)

- [x] **Step 1: 失敗を確認** — `run-tests cl-harness/tests` が fresh worker でも 6 件失敗(`develop-task.json not found`)。worker の `*default-pathname-defaults*` は server の起動ディレクトリ(`/home/wiz/`)、cwd だけがプロジェクトルート。
- [x] **Step 2: 修正** — `%suite-dir` を `(asdf:system-relative-pathname "cl-harness" "develop-benchmarks/")` に。
- [x] **Step 3: 確認** — `cl-harness/tests` 850/0(pending 3)、`cl-harness-next/tests` 84/0。
- [ ] **Step 4: Commit** — `git commit -m "test: resolve develop-bench fixtures relative to the system, not the dpd"`

### Task 2: cl-mcp 固定ランチャー

**Files:** Modify `src/agent/mcp-stdio.lisp`; Test `tests/agent/mcp-stdio-test.lisp`

**Interfaces:**
- Produces: `cl-harness/src/agent/mcp-stdio:pinned-stdio-command (cl-mcp-directory &key (base *default-stdio-command*))` → argv list `("env" "CL_SOURCE_REGISTRY=(:source-registry (:directory \"<dir>/\") :inherit-configuration)" . base)`。facade `cl-harness-agent` から再輸出。

- [ ] **Step 1: 失敗するテスト**

```lisp
(deftest pinned-stdio-command-pins-server-and-workers
  (let ((cmd (cl-harness/src/agent/mcp-stdio:pinned-stdio-command "/opt/cl-mcp")))
    (ok (equal "env" (first cmd)))
    (ok (equal "CL_SOURCE_REGISTRY=(:source-registry (:directory \"/opt/cl-mcp/\") :inherit-configuration)"
               (second cmd)))
    (ok (equal cl-harness/src/agent/mcp-stdio:*default-stdio-command* (cddr cmd)))))
```

- [ ] **Step 2: 実行して失敗を確認**(未定義関数)
- [ ] **Step 3: 実装**

```lisp
(defun pinned-stdio-command (cl-mcp-directory &key (base *default-stdio-command*))
  "Argv that runs BASE with cl-mcp resolved from CL-MCP-DIRECTORY.
The pin goes through CL_SOURCE_REGISTRY, not a central-registry push in
the server: the worker pool's processes inherit the server's
environment but not its ASDF state, so only an environment pin reaches
them (measured 2026-11-29). The source registry is searched before
Roswell's and Quicklisp's local-projects, so another installed cl-mcp
cannot win."
  (list* "env"
         (format nil "CL_SOURCE_REGISTRY=(:source-registry (:directory ~S) :inherit-configuration)"
                 (uiop:native-namestring
                  (uiop:ensure-directory-pathname cl-mcp-directory)))
         base))
```

- [ ] **Step 4: 実行して緑を確認**
- [ ] **Step 5: Commit** — `feat(agent): pinned-stdio-command pins cl-mcp for the server and its workers`

### Task 3: シナリオ定義とゴールデンのキャプチャ

**Files:** Create `tests/compat/scenarios.lisp`, `tools/compat/capture-golden.lisp`, `tests/compat/golden/{db9f5fa,e22cf9e}/*.json`

**Interfaces:**
- Produces: package `cl-harness/tests/compat/scenarios` exporting
  - `*scenarios*` — list of `(name tool args-fn)`。`args-fn` は sandbox ルート(pathname)を受け取り引数 hash-table を返す。順序が意味を持つ(状態遷移: 赤 → 未定義変数 → リーダーエラー → 修正 → clean)。
  - `prepare-sandbox (directory)` — `benchmarks/000-smoke/fixture/` を DIRECTORY にコピー。
  - `run-scenarios (send-fn root &key (edit-settle 1.1))` — 各シナリオを SEND-FN(`(tool args) → 生の JSON-RPC 応答文字列`)で流し、`(name . raw)` の alist を返す。編集系の後は EDIT-SETTLE 秒待つ(同一秒 FASL 問題をゴールデンに混ぜない。7/18 版でキャプチャが偽の「ロード成功」になった原因)。
  - `normalize-raw (raw &key root cl-mcp-dir)` — 絶対パスを `$ROOT` / `$CL_MCP` に、`o-<hex>-<n>` を `o-ID` に、`tid=<n>` を `tid=N` に置換。
- シナリオ名(ゴールデンのファイル名 `NN-<name>.json`): initialize, tools-list, set-project-root, worker-identity, load-ok, run-tests-red, run-tests-main-system, run-tests-unknown-name, run-tests-scoped-red, edit-undefined-var, load-undefined-var, run-tests-undefined-var, edit-reader-error, load-reader-error, run-tests-reader-error, edit-fix, load-after-fix, run-tests-green, kill-worker, clean-load, clean-run-tests, patch-old-text-miss, edit-form-not-found, read-outside-root, repl-error, code-find, read-collapsed, clgrep, list-dir, project-info。

- [ ] **Step 1:** scenarios.lisp を作る(scratchpad の probe.lisp のシナリオ列をデータ化)。`lisp-check-parens`。
- [ ] **Step 2:** capture-golden.lisp(env `CLH_CL_MCP_DIR`、`CLH_GOLDEN_OUT`、`pinned-stdio-command` で spawn、`run-scenarios` → `normalize-raw` → ファイル)。
- [ ] **Step 3:** 両 sha でキャプチャ:
  `CLH_CL_MCP_DIR=~/.cache/cl-harness/cl-mcp/<sha> CLH_GOLDEN_OUT=tests/compat/golden/<sha>/ ros run --load tools/compat/capture-golden.lisp`
  期待: 30 ファイル × 2、`04-worker-identity` が `$CL_MCP` を指す(worker も固定された証拠)、7/18 版の `14-load-reader-error` が `status:"error"`。
- [ ] **Step 4: Commit** — `test(compat): scenario script + golden cl-mcp responses (db9f5fa, e22cf9e)`

### Task 4: オフライン互換テスト(赤を確認)

**Files:** Create `tests/compat/expectations.lisp`, `tests/compat/golden-test.lisp`; Modify `cl-harness.asd`(`cl-harness/tests` の depends-on に `cl-harness/tests/compat/golden-test`)

**Interfaces:**
- Consumes: Task 3 のシナリオ名。
- Produces: package `cl-harness/tests/compat/expectations` exporting `check-all (provider label)`。PROVIDER は `(name) → JSON-RPC 応答 hash-table`(`"result"` か `"error"` を持つ)。

検証する意味(各 sha で):

| チェック | 入力 | 期待 |
|---|---|---|
| E1 赤の記録 | run-tests-red を verification-ledger に | `active-failures` に `ADD-RETURNS-SUM`、reason に `Expect` |
| E2 誤スコープの破棄 (D1) | run-tests-unknown-name | `last-test` は NIL のまま、`last-invocation-error` あり |
| E3 メインシステム名の破棄 (D4) | run-tests-main-system | invocation error |
| E4 失敗ロード (D2) | load-reader-error | ledger の `load-result-ok-p` NIL、`result-error-p` T、kernel の `%result-error-text` 非 NIL、legacy `parse-verify-result` が `:load-failed` |
| E5 ロード不能のテスト実行 | run-tests-reader-error | template の `default-symbol-resolved-p` NIL、legacy は `:passed` でない |
| E6 緑 | run-tests-green | ledger の failures 全解決、resolved-p T、legacy `:passed`(load-after-fix と組で) |
| E7 clean | kill-worker → clean-load → clean-run-tests | `clean-verified-p` T |
| E8 パッケージ接頭辞 (D3) | run-tests-red、対象記号 `"SRC"`(接頭辞の中にだけ現れる) | `default-symbol-resolved-p` T(`ADD` を対象にすると NIL) |
| E9 clean gate の正の証拠 | verification-oracle を、ゴールデンを返す偽 environment で評価: green → pass、main-system(0/0, result-unknown) → fail、reader-error ロード → fail(理由が load-system) | 上記 |
| E10 エラーヒント | patch-old-text-miss / edit-form-not-found / read-outside-root の error message | `action-error-hint` が非 NIL |
| E11 ツール一覧 | tools-list | `:runtime-native` の action-space が参照するツールがすべて存在、`render-tool-schemas` が patch ツールの必須キーを含む |

- [ ] **Step 1:** expectations.lisp と golden-test.lisp を書く(各 sha ごとに 1 deftest、`check-all` を呼ぶ)。
- [ ] **Step 2:** `run-tests cl-harness/tests` で **E2(e22cf9e)、E4、E8(e22cf9e)、E9 が赤**であることを確認(D1〜D3 と clean gate の穴の再現)。ほかは緑。
- [ ] **Step 3: Commit** — `test(compat): golden-driven expectations (red: D1 D2 D3 + clean-gate evidence)`

### Task 5: 互換修正

**Files:** Modify `src/agent/projection.lisp`, `src/agent/kernel.lisp`, `src/agent/verification-ledger.lisp`, `src/agent/verification-oracle.lisp`, `src/agent/template-protocol.lisp`, `src/agent/template-policy.lisp`, `src/agent/authoring-policy.lisp`, `src/verify.lisp`

**Interfaces:**
- Produces: `cl-harness/src/agent/projection:result-status-error-message (result)` → string or NIL。`result-error-p` は isError **または** status error で T。

- [ ] **Step 1: projection** — 共通判定を追加し `result-error-p` を拡張:

```lisp
(defun result-status-error-message (result)
  "Failure detail when a tools/call RESULT reports failure through its own
\"status\" field — load-system answers a compile failure with
{\"status\":\"error\",\"message\":...} and no isError — else NIL. The one
implementation of this check: three policies once carried private copies
and the ledgers carried none (2026-11-29 compat audit)."
  (when (and (hash-table-p result) (equal (gethash "status" result) "error"))
    (let ((message (gethash "message" result)))
      (or (and (stringp message) message)
          (first-content-text result)
          "tool reported status error"))))
```
  (`first-content-text` は既存 `result-text` の本体を limit なしで切り出した内部関数。)
  `result-error-p` の本体を `(or <isError 判定> (and (result-status-error-message result) t))` に。
- [ ] **Step 2: kernel** — `%result-error-text` を `(or <isError のテキスト> (result-status-error-message result))` に。
- [ ] **Step 3: template-policy / authoring-policy** — `%load-status-error-message` の本体を `(result-status-error-message result)` への委譲に(docstring は残す)。
- [ ] **Step 4: verification-ledger** — `verdict` が `("unresolved" "result-unknown" "no-tests-ran" "all-skipped" "pass-incomplete")` のとき invocation error として破棄(`%invocation-error-text` の最初の分岐。テキストは `"run-tests verdict <v>: <最初の reason か summary の 1 行目>"`)。`%not-found-reason-p` は `"No test found for"` に加え `"not found in the"` も認める(verdict が無い古い応答用)。
- [ ] **Step 5: verification-oracle** — ロードは `result-error-p`(status error を含む)で失敗に。テストの合格は `(and (eql failed 0) (integerp passed) (plusp passed) (member verdict '(nil "pass") :test #'equal))`。それ以外の failed=0 は `pass-p nil`、理由 `"run-tests gave no positive evidence (verdict ~A, ~A passed)"`。
- [ ] **Step 6: template-protocol** — `%mentions` はテキストからパッケージ接頭辞(`[^\s()'"`,;]+::?` の直前部分)を取り除いてから大文字小文字無視の部分一致:

```lisp
(defun %strip-package-prefixes (text)
  "TEXT with every PACKAGE: / PACKAGE:: qualifier removed, so a symbol name
is matched only where it names the symbol. cl-mcp ≥ 3.3 prints failure
descriptions package-qualified (SMOKE/SRC/ADD:ADD), and the package part
often contains the very operator name being matched."
  (with-output-to-string (out)
    (let ((start 0) (n (length text)))
      (loop
        (when (>= start n) (return))
        (let ((end (or (position-if #'%token-break-p text :start start) n)))
          (let* ((token (subseq text start end))
                 (colon (position #\: token :from-end t)))
            (write-string (if (and colon (plusp colon))
                              (subseq token (1+ colon))
                              token)
                          out))
          (when (< end n) (write-char (char text end) out))
          (setf start (1+ end)))))))
```
  (`%token-break-p` = 空白、`(`、`)`、`'`、`"`、`` ` ``、`,`、`;`。キーワード `:foo` は先頭コロンなので残る。)
- [ ] **Step 7: legacy verify** — `parse-verify-result` のロード失敗判定を `(or (%is-error load-result) (equal (gethash "status" load-result) "error"))` に。
- [ ] **Step 8:** `run-tests cl-harness/tests` 全緑、`cl-harness-next/tests` 緑。既存の単体テストで挙動が変わったものは理由を確認して期待値を直す(fail-closed 方向の変化のみ許容)。
- [ ] **Step 9: Commit**(修正ごとに 1 コミット)

### Task 6: ライブ互換テスト

**Files:** Create `tests/compat/live-test.lisp`, `tools/compat/run-live.lisp`; Modify `cl-harness.asd`(`cl-harness/compat` システム)

**Interfaces:**
- 環境変数: `CL_HARNESS_COMPAT_CL_MCP_DIR`(あれば `pinned-stdio-command`)、`CL_HARNESS_COMPAT_MCP_COMMAND`(空白区切り argv、上より優先)。どちらも無ければ `*default-stdio-command*`。
- `cl-harness/compat` は一時ディレクトリに sandbox を作り、cl-mcp を 1 回 spawn、`run-scenarios` の結果を provider にして `check-all` を呼ぶ。
- `tools/compat/run-live.lisp`: `(asdf:load-system "cl-harness/compat")` → `(rove:run :cl-harness/tests/compat/live-test)` → 失敗なら exit 1。

- [ ] **Step 1:** 実装。
- [ ] **Step 2:** `ros run --load tools/compat/run-live.lisp` を現行 sha と 7/18 sha で実行し両方緑を確認。
- [ ] **Step 3: Commit** — `test(compat): live compat suite against a real cl-mcp subprocess`

### Task 7: cl-harness の CI

**Files:** Create `tools/ci/compile-check.lisp`, `.github/workflows/ci.yml`, `.github/workflows/lint.yml`

- ci.yml のジョブ:
  - `unit`: Roswell + sbcl-bin/2.5.0、`ros config set dynamic-space-size 4096`、`ros install rove`、`CL_SOURCE_REGISTRY` に workspace、`rove cl-harness.asd` と `rove cl-harness-next.asd`。
  - `compile`: `ros run --load tools/ci/compile-check.lisp`(cl-harness 系サブシステムだけを `:force` 対象にし、full WARNING を数えて非 0 終了)。
  - `compat-live`: matrix `cl-mcp-ref: [main, v3.3.0]`。cl-mcp を `$RUNNER_TEMP/cl-mcp` に clone、`CL_HARNESS_COMPAT_CL_MCP_DIR` を指して `ros run --load tools/compat/run-live.lisp`。
- lint.yml: mallet(cl-mcp の Lint ジョブと同じ導入方法)で `src/*.lisp src/agent/*.lisp next/src/*.lisp tests/*.lisp tests/agent/*.lisp tests/compat/*.lisp`。

- [ ] **Step 1:** compile-check.lisp を書き、ローカルで `ros run --load tools/ci/compile-check.lisp` が 0 終了。
- [ ] **Step 2:** ローカルで mallet を同じ glob で実行し、出た指摘を直す(既存の legacy 3 件を含む)。
- [ ] **Step 3:** workflow を書く。ローカルで各ジョブの `run:` を同じ順に実行して通ることを確認(push は U1 の承認後)。
- [ ] **Step 4: Commit** — `ci: unit, compile-warning, lint and live cl-mcp compat jobs`

### Task 8: cl-mcp 側の互換ジョブ(cl-mcp リポジトリ、ローカルブランチ)

**Files:** cl-mcp に Create `.github/workflows/cl-harness-compat.yml`

- cl-mcp のチェックアウト(この PR)+ `masatoi/cl-harness` を固定 ref(`CL_HARNESS_REF`、既定は Phase 1 マージ後の sha)で `$RUNNER_TEMP/cl-harness` に。他の cl-mcp が入っていないことを確認(specs ジョブと同じ検査)。`CL_SOURCE_REGISTRY` に両方。`CL_HARNESS_COMPAT_CL_MCP_DIR=$GITHUB_WORKSPACE ros run --load $RUNNER_TEMP/cl-harness/tools/compat/run-live.lisp`。
- 互換テストが落ちたときの読み方を workflow のコメントに書く(cl-harness が読むフィールドの変更 = 両側で合意が要る)。

- [ ] **Step 1:** cl-mcp で `git switch -c ci/cl-harness-compat`(ユーザーの作業ツリーを汚さないよう、`git worktree add` で別ディレクトリに作る)。
- [ ] **Step 2:** workflow を書き、ジョブの run 手順をローカルで再現して緑を確認。
- [ ] **Step 3:** ローカルコミットのみ。PR は承認後。

### Task 9: 計測基盤をリポジトリに置く

**Files:** Create `tools/bench/{snapshot.sh,run-fixture.lisp,sweep.sh,aggregate.py,README.md}`

**Interfaces:**
- `snapshot.sh <repo-dir> <sha>` → `~/.cache/cl-harness/snapshots/<basename(repo)>/<sha>/` を作って(既存なら再利用)パスを出力。
- `run-fixture.lisp`(env): `CLH_BENCH_FIXTURE`(`benchmarks/NNN-*` の絶対パス)、`CLH_BENCH_DIAL`(`legacy|scripted|guided|template`)、`CLH_BENCH_RUN_DIR`(出力先)、`CLH_BENCH_HINT`(`1` で src/*.lisp 全文を hint に)、`CLH_CL_MCP_DIR`、`CL_HARNESS_LLM_*`。sandbox は RUN_DIR 下にコピー。出力:
  - `metadata.json`: `{fixture, dial, hint, status, reason, stop_reason, started_at, finished_at, elapsed_s, actions, llm_calls, clean_gate_green, harness_sha, cl_mcp_sha, model}`(next は event log から actions / clean gate を数える。legacy は run 結果から)。
  - `events.jsonl`(next)/ `transcript.jsonl`(legacy)、`diff.patch`(fixture と sandbox の差分)、`stdout.log`。
  - プロトコル(7 月と同じ): next は governor 80 actions / 連続失敗パッチ 4 / 同一アクション 5、`enable_thinking:false`、max_tokens 8192、guided は blind、scripted は hint 付き、template は `CLH_DISPATCH` 相当の dispatch モード。legacy は `generic-mcp`、temperature 0、max_tokens 4096、`enable_thinking:false`。
- `sweep.sh <experiment-id> <dial> <n> <fixture-glob> [--hint] --harness-sha <sha> --cl-mcp-sha <sha>`: スナップショットを用意 → `manifest.json`(全条件、`/v1/models` の実モデル ID、ホスト、開始時刻)→ 反復 r=1..n × fixture を逐次実行、各 run の前に endpoint の生存を待つ(最大 30 分)、run ごとの wall clock 上限 1800 秒。
- `aggregate.py <exp-dir> [--compare <exp-dir>] [--out report.md]`: fixture × 反復の表(D/P/F/E)、反復ごとの合計、平均・標準偏差、fixture ごとの DONE/n、比較時は fixture 単位の改善/悪化/同数と符号検定の両側 p 値。

- [ ] **Step 1:** スクリプトを書き、1 fixture × 1 dial で疎通(000-smoke / guided)。所要時間を記録して sweep 全体の見積もりを出す。
- [ ] **Step 2:** aggregate.py を、偽の metadata.json 数個でテスト(表・平均・符号検定が手計算と一致)。
- [ ] **Step 3: Commit** — `bench: committed sweep tooling (snapshots, runner, manifest, aggregate)`

### Task 10: 再測定と結果文書

- 実験(すべて Qwen3.8-27B-NVFP4、逐次):
  - S1 = harness `e4ab6ff` × cl-mcp `db9f5fa`(7/18 スタック)
  - S2 = harness `e4ab6ff` × cl-mcp `e22cf9e`(cl-mcp だけ更新 → D1〜D3 の影響)
  - S3 = harness(Phase 1 修正後)× cl-mcp `e22cf9e`
  - 主対象: guided blind(000-011)と legacy blind(000-011)を S1/S2/S3 で n=2、S3 は n=4 に拡張。次点: scripted+hint(000-011)と template dispatch(000-017)を S3 で n=2。
- [ ] **Step 1:** sweep をバックグラウンドで逐次に流す(キューは 1 本)。
- [ ] **Step 2:** aggregate → `docs/benchmarks/results-2026-11-29-current-cl-mcp-reproduction.md`(manifest の要約、表、S1→S2→S3 の対応比較、偽 DONE の監査結果、event log の所在)。
- [ ] **Step 3: Commit** — `docs(bench): current cl-mcp reproduction on Qwen3.8-27B`
