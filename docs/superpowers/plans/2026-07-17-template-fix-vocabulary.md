# template-fix 語彙拡張 + 診断ディスパッチ 実装計画

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** template-fix を「穴の形の語彙」(body/head/defpackage-clause/insert-definition) + 診断ディスパッチに一般化し、tool-arg 露出ゼロのまま rename・specializer・import/export・新規定義追加を可能にする。

**Architecture:** 既存 template-fix-policy の FSM (baseline→生成→編集→reload→正の証拠 done→clean gate) は不変。テンプレート種別を CLOS プロトコル (generic 4点: prompt/extract/edit-decision/resolved-p) に切り出し、診断 LLM (1回・構造化 JSON) が種別+ターゲットを選択する。Spec: `docs/superpowers/specs/2026-07-17-template-fix-vocabulary-design.md`。

**Tech Stack:** Common Lisp (SBCL/Roswell), ASDF package-inferred-system, Rove, cl-mcp (lisp-edit-form/lisp-patch-form/run-tests), ローカル vLLM (Qwen3.6)。

---

## 全タスク共通の絶対規則

1. **Lisp ソースの編集は cl-mcp ツールで行う** (`lisp-edit-form` / `lisp-patch-form`、新規ファイルは `fs-write-file` or Write で骨格→`lisp-edit-form` で展開)。shell の sed/awk は禁止。
2. **テスト実行は cl-mcp の `run-tests` ツール** (`{"system": "cl-harness/tests"}` 等)。編集後は run-tests が自動 force-reload する。相対パス系の偽失敗 (`develop-benchmarks/... not found`) が出たら `pool-kill-worker` (reset=true) してから再実行。
3. **LLM 実走は必ず直列**。同時に 2 本以上のハーネスプロセスを走らせない (vLLM が落ちる)。接続情報:
   ```bash
   export CL_HARNESS_LLM_BASE_URL="http://192.168.0.17:8000/v1"
   export CL_HARNESS_LLM_API_KEY="dummy"
   export CL_HARNESS_LLM_MODEL="nvidia/Qwen3.6-35B-A3B-NVFP4"
   ```
4. 各タスク末尾でコミット。メッセージ末尾に `Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>`。
5. パッケージ規約: `src/agent/<name>.lisp` = パッケージ `cl-harness/src/agent/<name>`。defpackage に `:local-nicknames` 禁止。新規ファイルは `cl-harness.asd` の対応する場所に登録 (テストは `cl-harness/tests` の :depends-on にも)。
6. 2スペースインデント・100桁以内・公開関数に docstring・トップレベルフォーム間に空行。コミット前に `mallet <touched files>` を実行し警告ゼロにする。

## 現行コードの読み方 (前提知識)

- `src/agent/template-policy.lisp` (695行) が現行実装。FSM 状態: `:init → :disc → :disc-baseline-test → :disc-filter → (:gen は decide 内інline) → :await-edit → :verify → :check → :final`。
- LLM 呼び出しは `policy-snippet-fn` (prompt文字列→応答文字列)。`make-judge-fn` (src/agent/judge.lisp) で作る。
- 編集は `lisp-edit-form` 引数をハーネスが全構築 (%make-edit-decision)。
- done 判定は正の証拠のみ (%form-resolved-p / %overload-resolved-p)。
- fixture 規約は `benchmarks/000-smoke/` 参照: `task.json` (id/description/system/test-system/issue/fixture-dir) + `fixture/<system>.asd` + `fixture/src/main.lisp` + `fixture/tests/main-test.lisp`。

---

# P1: プロトコル抽出 (純リファクタ)

### Task 1: template-protocol.lisp — edit-target と edit-template プロトコル

**Files:**
- Create: `src/agent/template-protocol.lisp`
- Create: `tests/agent/template-protocol-test.lisp`
- Modify: `cl-harness.asd` (tests の :depends-on に `cl-harness/tests/agent/template-protocol-test` を追加)

- [ ] **Step 1: 新ファイル骨格を作成**

`src/agent/template-protocol.lisp` を fs-write-file で作成 (以下全文):

```lisp
;;;; src/agent/template-protocol.lisp
;;;;
;;;; The edit-template protocol: each template kind (body / head /
;;;; defpackage-clause / insert-definition) implements four generics —
;;;; prompt construction, reply extraction/validation, tool-call
;;;; construction, and the positive done-evidence predicate. The
;;;; template-fix FSM (template-policy.lisp) drives kinds only through
;;;; this protocol. Spec:
;;;; docs/superpowers/specs/2026-07-17-template-fix-vocabulary-design.md

(defpackage #:cl-harness/src/agent/template-protocol
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/action
                #:strip-code-fence)
  (:export ;; target
           #:edit-target
           #:make-edit-target
           #:target-kind
           #:target-symbol
           #:target-file
           #:target-form-type
           #:target-form-name
           #:target-head
           #:target-contract
           #:target-original-body
           #:target-payload
           #:target-edited-p
           ;; protocol
           #:template-system-prompt
           #:template-prompt
           #:template-extract
           #:template-edit-decision
           #:template-resolved-p
           #:find-template
           #:register-template
           ;; shared reader helpers
           #:+whitespace+
           #:strip-reply
           #:read-body-forms
           #:read-spans
           #:definition-form-p
           #:method-form-p
           #:extract-definition-body
           #:degenerate-body-p
           #:entry-mentions-p
           #:default-symbol-resolved-p))

(in-package #:cl-harness/src/agent/template-protocol)

(defstruct (edit-target (:conc-name target-))
  "One hole to fill. KIND is the template keyword (:body / :head /
:defpackage-clause / :insert-definition). SYMBOL is the test-visible
operator name (upcased string) used for done evidence; FILE the source
path; FORM-TYPE / FORM-NAME the lisp-edit-form matcher of the EXISTING
form (for :insert-definition the anchor is chosen by the harness);
HEAD / CONTRACT / ORIGINAL-BODY as in the body template; PAYLOAD a
kind-specific plist; EDITED-P is set once an edit landed (drives
park-time snapshot restore)."
  (kind :body) symbol file (form-type "defmethod") form-name head
  contract original-body payload (edited-p nil))
```

- [ ] **Step 2: 共有ヘルパーを template-policy.lisp から移動**

以下の関数/変数を `src/agent/template-policy.lisp` から **そのままの本体で** `template-protocol.lisp` へ移し、名前を公開名に変える (lisp-edit-form の insert_after で protocol へ追加 → policy 側は Task 3 で置換するまで旧名を残す。**この Step では protocol 側に追加のみ**):

| 旧名 (template-policy) | 新名 (template-protocol) |
|---|---|
| `+whitespace+` | `+whitespace+` (同名) |
| `%strip` | `strip-reply` |
| `%read-body-forms` | `read-body-forms` |
| `%read-spans` | `read-spans` |
| `%definition-form-p` | `definition-form-p` |
| `%method-form-p` | `method-form-p` |
| `%extract-definition-body` | `extract-definition-body` |
| `%degenerate-body-p` | `degenerate-body-p` |
| `%mentions` + `%entry-mentions-p` | `entry-mentions-p` (%mentions は内部ヘルパーとして同居) |

さらに protocol generics と registry を追加:

```lisp
(defgeneric template-system-prompt (template)
  (:documentation "The oracle system prompt for this template kind."))

(defgeneric template-prompt (template target &key class-text feedback
                                                  failed-tests goal)
  (:documentation "The per-target user prompt. CLASS-TEXT / FEEDBACK /
FAILED-TESTS / GOAL are optional context strings supplied by the FSM."))

(defgeneric template-extract (template raw target &key package)
  (:documentation "Validate RAW (the LLM reply) into edit content.
Returns (values candidate NIL NIL) or (values NIL reason feedback)."))

(defgeneric template-edit-decision (template target candidate &key file-text)
  (:documentation "Build the fully harness-owned edit decision (a
kernel decision object) for CANDIDATE. FILE-TEXT is the pre-edit file
snapshot when the kind needs to locate/slice existing source. Returns
\(values decision NIL) or (values NIL feedback) when the target cannot
be located."))

(defgeneric template-resolved-p (template target result)
  (:documentation "Positive done evidence for TARGET given a run-tests
RESULT hash. Never true on tool errors or detail-less data."))

(defvar *templates* (make-hash-table :test 'eq)
  "Registry: template kind keyword -> singleton template instance.")

(defun register-template (kind instance)
  "Register INSTANCE as the implementation of KIND."
  (setf (gethash kind *templates*) instance))

(defun find-template (kind)
  "The template instance for KIND, or an error listing known kinds."
  (or (gethash kind *templates*)
      (error "unknown template kind ~S (known: ~{~S~^ ~})"
             kind (loop for k being the hash-keys of *templates* collect k))))

(defun default-symbol-resolved-p (target result)
  "The shared positive-evidence predicate: suite green, or failed_tests
present and TARGET's symbol absent from them. Tool errors and
detail-less failures are NOT resolved."
  (when (hash-table-p result)
    (let* ((failed (gethash "failed_tests" result))
           (failures (coerce (or failed #()) 'list))
           (sym (target-symbol target)))
      (cond
        (failures
         (notany (lambda (entry) (entry-mentions-p entry sym)) failures))
        ((eql (gethash "failed" result) 0) t)
        (t nil)))))
```

- [ ] **Step 3: 失敗するテストを書く**

`tests/agent/template-protocol-test.lisp` (全文):

```lisp
;;;; tests/agent/template-protocol-test.lisp
;;;;
;;;; Unit tests for src/agent/template-protocol.lisp: target struct
;;;; defaults, registry, and the shared resolved-p predicate.

(defpackage #:cl-harness/tests/agent/template-protocol-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/template-protocol
                #:make-edit-target
                #:target-kind
                #:target-symbol
                #:register-template
                #:find-template
                #:default-symbol-resolved-p
                #:read-spans
                #:degenerate-body-p))

(in-package #:cl-harness/tests/agent/template-protocol-test)

(defun %result (&key failed failed-tests)
  (let ((h (make-hash-table :test 'equal)))
    (when failed (setf (gethash "failed" h) failed))
    (when failed-tests
      (setf (gethash "failed_tests" h)
            (map 'vector
                 (lambda (name)
                   (let ((e (make-hash-table :test 'equal)))
                     (setf (gethash "test_name" e) name)
                     e))
                 failed-tests)))
    h))

(deftest target-defaults-to-body-kind
  (ok (eq :body (target-kind (make-edit-target :symbol "ADD")))))

(deftest registry-round-trips-and-errors-on-unknown
  (register-template :test-dummy :dummy-instance)
  (ok (eq :dummy-instance (find-template :test-dummy)))
  (ok (signals (find-template :no-such-kind))))

(deftest resolved-p-needs-positive-evidence
  (let ((tgt (make-edit-target :symbol "ADD")))
    ;; suite green
    (ok (default-symbol-resolved-p tgt (%result :failed 0)))
    ;; failures present, symbol absent
    (ok (default-symbol-resolved-p
         tgt (%result :failed 1 :failed-tests '("other-test"))))
    ;; failures present, symbol mentioned
    (ng (default-symbol-resolved-p
         tgt (%result :failed 1 :failed-tests '("add-returns-sum"))))
    ;; detail-less non-green is NOT resolved
    (ng (default-symbol-resolved-p tgt (%result :failed 3)))
    ;; non-hash (tool error) is NOT resolved
    (ng (default-symbol-resolved-p tgt nil))))

(deftest reader-helpers-are-reachable
  (ok (= 2 (length (read-spans "(defun a ()) (defun b ())"
                               (find-package :cl-user)))))
  (ok (degenerate-body-p '(nil))))
```

- [ ] **Step 4: .asd 登録 + テストが RED であることを確認**

`cl-harness.asd` の `cl-harness/tests` defsystem に `"cl-harness/tests/agent/template-protocol-test"` を追加 (lisp-patch-form)。run-tests `{"system": "cl-harness/tests", "test": "cl-harness/tests/agent/template-protocol-test::target-defaults-to-body-kind"}` — 初回はファイル未完成ならロードエラー、完成後は PASS になるまで実装を直す。

- [ ] **Step 5: スイート全緑を確認して commit**

run-tests `{"system": "cl-harness/tests"}` → Passed 771+新規, Failed 0。
`mallet src/agent/template-protocol.lisp tests/agent/template-protocol-test.lisp` → 警告ゼロ。

```bash
git add -A && git commit -m "feat(agent): edit-template protocol + generalized edit-target

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>"
```

### Task 2: template-body.lisp — body 種別のプロトコル実装

**Files:**
- Create: `src/agent/template-body.lisp`
- Create: `tests/agent/template-body-test.lisp`
- Modify: `cl-harness.asd`

- [ ] **Step 1: body 実装を作成**

`src/agent/template-body.lisp`: `extract-method-body` と `+template-snippet-system-prompt+` を template-policy.lisp から**本体そのまま**移動し (内部で使う %strip 等は protocol の公開名に置換)、以下のクラス+メソッドを追加:

```lisp
(defclass body-template () ()
  (:documentation "The original template-fix hole: replace one
definition's body; the harness re-wraps under the FSM-owned head."))

(defmethod template-system-prompt ((template body-template))
  +template-snippet-system-prompt+)

(defmethod template-prompt ((template body-template) target
                            &key class-text feedback failed-tests goal)
  (declare (ignore failed-tests goal))
  (format nil
          "CLASS (use these slots/accessors only):~%~A~2%~
METHOD TO IMPLEMENT:~%(~A ~A <YOUR BODY HERE>)~2%~
CONTRACT: ~A~@[~2%PREVIOUS ATTEMPT FAILED: ~A~]~2%~
Reply with ONLY the body s-expression(s)."
          (or class-text "")
          (target-form-type target)
          (target-head target)
          (or (target-contract target) "(none)")
          feedback))

(defmethod template-extract ((template body-template) raw target
                             &key (package (find-package :cl-user)))
  (extract-method-body raw
                       :head (target-head target)
                       :form-type (target-form-type target)
                       :package package))

(defmethod template-edit-decision ((template body-template) target candidate
                                   &key file-text)
  (declare (ignore file-text))
  (values
   (make-decision
    :kind :act :tool "lisp-edit-form"
    :arguments (alexandria:plist-hash-table
                (list "file_path" (target-file target)
                      "form_type" (target-form-type target)
                      "form_name" (target-form-name target)
                      "operation" "replace"
                      "content" candidate)
                :test #'equal)
    :reason (format nil "template-fix(body): ~A" (target-symbol target)))
   nil))

(defmethod template-resolved-p ((template body-template) target result)
  (default-symbol-resolved-p target result))

(register-template :body (make-instance 'body-template))
```

defpackage は protocol / kernel(make-decision) / action(strip-code-fence) から import。`extract-method-body` と `+template-snippet-system-prompt+` を :export。

- [ ] **Step 2: テストを移設+新設**

`tests/agent/template-body-test.lisp` を新設: 既存 `tests/agent/template-policy-test.lisp` から **extract-method-body 系の deftest をそのまま移し** (import 元を template-body に変更)、プロトコル経由のテストを追加:

```lisp
(deftest body-edit-decision-builds-full-replace
  (multiple-value-bind (decision feedback)
      (template-edit-decision (find-template :body)
                              (make-edit-target
                               :symbol "ADD" :file "src/main.lisp"
                               :form-type "defun" :form-name "add"
                               :head "add (x y)")
                              "(defun add (x y)\n  (+ x y))")
    (ok (null feedback))
    (let ((args (decision-arguments decision)))
      (ok (equal "lisp-edit-form" (decision-tool decision)))
      (ok (equal "replace" (gethash "operation" args)))
      (ok (equal "add" (gethash "form_name" args))))))
```

(decision アクセサ名は `src/agent/kernel.lisp` の make-decision 定義を読んで正確に合わせること。)

- [ ] **Step 3: .asd 登録・RED→GREEN・スイート全緑**

run-tests で新テスト単体 → 全スイート。template-policy-test から移した分が二重定義にならないよう、**移動元の deftest は template-policy-test.lisp から削除** (Edit で正確に)。

- [ ] **Step 4: Commit**

```bash
git add -A && git commit -m "feat(agent): body template as the first edit-template implementation

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>"
```

### Task 3: template-policy.lisp をプロトコル委譲に置換

**Files:**
- Modify: `src/agent/template-policy.lisp`
- Modify: `tests/agent/template-policy-test.lisp` (import 追随)

- [ ] **Step 1: 委譲リファクタ**

template-policy.lisp を次のように変更 (lisp-edit-form / lisp-patch-form):

1. defpackage: template-protocol (edit-target 一式 + find-template + template-* generics) と template-body (extract-method-body, +template-snippet-system-prompt+) を import。**既存 export はすべて維持** (`fix-target`/`make-fix-target`/`extract-method-body`/`+template-snippet-system-prompt+` は再輸出になる)。
2. 移動済みヘルパー群 (`%strip` `%read-body-forms` `%read-spans` `%definition-form-p` `%method-form-p` `%extract-definition-body` `%degenerate-body-p` `%mentions` `%entry-mentions-p` `+whitespace+` `extract-method-body` `+template-snippet-system-prompt+` `defstruct fix-target`) を**削除**し、protocol/body の公開名を使うよう参照を置換。
3. `fix-target` 互換: 

```lisp
(defun make-fix-target (&rest args &key &allow-other-keys)
  "Backward-compatible constructor: a :body edit-target."
  (apply #'make-edit-target :kind :body args))
```

   (`fix-target` の型名 export は deftype で温存: `(deftype fix-target () 'edit-target)`)
4. `%target-template` ヘルパー: `(find-template (target-kind tgt))`。
5. `%build-prompt` → `(template-prompt (%target-template tgt) tgt :class-text (policy-class-text policy) :feedback (policy-feedback policy) :goal (policy-goal policy))` — slot `goal` (initarg :goal, initform nil) をここで追加。`:failed-tests` の配線は Task 7 Step 3 (`policy-failed-summary` の定義とセット) まで行わない。`%gen` の extract 呼び出し → `template-extract`。system-prompt は snippet-fn 側にあるので変更なし (Task 7 Step 4 で種別対応にする)。
   互換注意: 既存テスト/tools が `fix-target-p` や copier を使っていないか `clgrep-search` で確認し、使っていれば同名の薄いラッパーを足す。
6. `%make-edit-decision` → protocol 呼び出し + 状態遷移:

```lisp
(defun %make-edit-decision (policy candidate)
  (let ((tgt (policy-current policy)))
    (multiple-value-bind (decision feedback)
        (template-edit-decision (%target-template tgt) tgt candidate
                                :file-text (%snapshot-for policy tgt))
      (cond (decision
             (setf (policy-state policy) :await-edit)
             decision)
            (t
             (setf (policy-feedback policy) feedback)
             (incf (policy-attempts policy))
             (if (< (policy-attempts policy) (policy-k policy))
                 (%gen policy)
                 (progn (%park-current policy
                                       (or feedback "could not locate target"))
                        (%advance policy))))))))
```

   (`%snapshot-for` は Task 4 で実装。ここでは `(declare (ignore ...))` せず nil を返すスタブ `(defun %snapshot-for (policy tgt) (declare (ignore policy tgt)) nil)` を置く。)
7. `%form-resolved-p` の本体を `(template-resolved-p (%target-template (policy-current policy)) (policy-current policy) result)` 委譲に置換 (overload 系 %overload-resolved-p / %symbol-shared-p / pre-count は**そのまま残す** — target-set レベルの判定なので)。%overload-resolved-p 内の %form-resolved-p 呼び出しも委譲経由になることを確認。

- [ ] **Step 2: スイート全緑 + 回帰確認**

run-tests 全スイート緑。特に `template-policy-test` と `adaptive-policy-test`(template を最下段に使う場合あり) の緑を確認。

- [ ] **Step 3: Commit**

```bash
git add -A && git commit -m "refactor(agent): template-policy delegates to the edit-template protocol

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>"
```

### Task 4: park 時のスナップショット復元

**Files:**
- Modify: `src/agent/template-policy.lisp`
- Modify: `tests/agent/template-policy-test.lisp`
- (必要なら) Modify: `src/agent/action-space.lisp`

- [ ] **Step 1: action-space の確認**

`lisp-read-file` で `src/agent/action-space.lisp` を読み、`fs-write-file` が `:runtime-native` 条件で許可されているか確認。無ければ許可リストに追加し、`tests/agent/action-space-test.lisp` に「runtime-native は fs-write-file を許す」テストを足す (既存テストのパターンを踏襲)。

- [ ] **Step 2: 失敗するテストを書く**

FSM テスト (既存 template-policy-test の canned-kernel パターンを踏襲。既存テストがどう kernel を偽装しているか読み、同じ流儀で):
- 「edit 直前に対象ファイルの fs-read-file (:snapshot 状態) が発行される」
- 「edit 適用済みターゲットが park されると fs-write-file (スナップショット内容) が発行され、その後次ターゲットへ進む」
- 「edit 未適用で park されたターゲットは restore を発行しない」

- [ ] **Step 3: 実装**

policy に slots 追加: `snapshots` (initform `(make-hash-table :test 'equal)`, file→text), `pending-candidate`, `pending-restore`。状態 `:snapshot` / `:restore` を ecase に追加。

```lisp
(defun %snapshot-for (policy tgt)
  "The pre-edit file text captured for TGT's file, or NIL."
  (gethash (target-file tgt) (policy-snapshots policy)))

(defun %ensure-snapshot-then-edit (policy candidate)
  "If TGT's file has no snapshot yet, read it first (:snapshot state);
otherwise emit the edit decision now."
  (let ((tgt (policy-current policy)))
    (if (%snapshot-for policy tgt)
        (%make-edit-decision policy candidate)
        (progn
          (setf (policy-pending-candidate policy) candidate
                (policy-state policy) :snapshot)
          (make-decision
           :kind :act :tool "fs-read-file"
           :arguments (alexandria:plist-hash-table
                       (list "path" (target-file tgt)) :test #'equal)
           :reason "snapshot before first edit")))))

(defun %snapshot (policy kernel)
  "Store the snapshot text, then emit the pending edit."
  (let ((text (%result-text (kernel-last-result kernel)))
        (tgt (policy-current policy)))
    (when (stringp text)
      (setf (gethash (target-file tgt) (policy-snapshots policy)) text))
    (%make-edit-decision policy (policy-pending-candidate policy))))

(defun %park-current (policy reason)
  (let ((tgt (policy-current policy)))
    (when tgt
      (push (cons (target-symbol tgt) reason) (policy-parked policy))
      (when (and (target-edited-p tgt) (%snapshot-for policy tgt))
        (setf (policy-pending-restore policy) (target-file tgt))))))

(defun %maybe-restore-then-advance (policy)
  "If a park requested a restore, emit the fs-write-file first; else advance."
  (let ((file (policy-pending-restore policy)))
    (if file
        (progn
          (setf (policy-pending-restore policy) nil
                (policy-state policy) :restore)
          (make-decision
           :kind :act :tool "fs-write-file"
           :arguments (alexandria:plist-hash-table
                       (list "path" file
                             "content" (gethash file (policy-snapshots policy)))
                       :test #'equal)
           :reason "restore parked target's file"))
        (%advance policy))))
```

- `%gen` 成功パスは `%make-edit-decision` でなく `%ensure-snapshot-then-edit` を呼ぶ。
- `%await-edit` の成功分岐で `(setf (target-edited-p tgt) t)`。
- park→advance の全呼び出し箇所 (`%gen` 尽き / `%await-edit` / `%verify` / `%check`) を `(%park-current ...)` + `(%maybe-restore-then-advance policy)` に統一。
- `:restore` 状態の decide: 結果を確認せず (エラーでも続行、reason に記録) `(%advance policy)`。

- [ ] **Step 4: GREEN + スイート全緑 + Commit**

```bash
git add -A && git commit -m "feat(agent): snapshot-based park restore for template targets

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>"
```

### Task 5: 汎用ベンチランナー + P1 実走回帰

**Files:**
- Create: `tools/run-template-bench.lisp`

- [ ] **Step 1: ランナーを作成**

`tools/run-template-bench.lisp` (全文。run-template.lisp の流儀を踏襲):

```lisp
;;;; run-template-bench.lisp — drive the template dial against a benchmarks/
;;;; fixture sandbox. Targets are injected via CLH_TARGETS_JSON (a JSON array
;;;; of target specs) until the dispatcher lands (P4 adds CLH_DISPATCH=1).
;;;;   env: CL_HARNESS_LLM_* MCP_PROJECT_ROOT CLH_SYSTEM CLH_TEST_SYSTEM
;;;;        CLH_GOAL CLH_TARGETS_JSON [CLH_SOURCE_FILES=src/main.lisp,...]
;;;;   ros run --load tools/run-template-bench.lisp

(require :asdf)
(asdf:load-system :cl-harness)

(defpackage #:run-template-bench (:use #:cl #:cl-harness-agent))
(in-package #:run-template-bench)

(defun env (n &optional default)
  (or (uiop:getenv n) default (error "missing ~A" n)))

(defun thinking-off ()
  (let ((ctk (make-hash-table :test 'equal))
        (top (make-hash-table :test 'equal)))
    (setf (gethash "enable_thinking" ctk) 'yason:false
          (gethash "chat_template_kwargs" top) ctk)
    top))

(defparameter *provider*
  (make-openai-provider :base-url (env "CL_HARNESS_LLM_BASE_URL")
                        :api-key (env "CL_HARNESS_LLM_API_KEY")
                        :model (env "CL_HARNESS_LLM_MODEL")
                        :max-tokens 2048
                        :extra-body (thinking-off)))

(defun parse-target (h)
  (cl-harness/src/agent/template-protocol:make-edit-target
   :kind (intern (string-upcase (gethash "kind" h "body")) :keyword)
   :symbol (gethash "symbol" h)
   :file (gethash "file" h)
   :form-type (gethash "form_type" h "defun")
   :form-name (gethash "form_name" h)
   :head (gethash "head" h)
   :contract (gethash "contract" h)
   :payload (let ((p (gethash "payload" h)))
              (when (hash-table-p p)
                (loop for k being the hash-keys of p using (hash-value v)
                      append (list (intern (string-upcase k) :keyword) v))))))

(defun targets-from-env ()
  (let ((json (uiop:getenv "CLH_TARGETS_JSON")))
    (when (and json (plusp (length json)))
      (mapcar #'parse-target
              (coerce (cl-harness/src/agent/json:parse-json json) 'list)))))

(defun source-files ()
  (uiop:split-string (env "CLH_SOURCE_FILES" "src/main.lisp")
                     :separator ","))

(defun policy-factory (mission)
  (declare (ignore mission))
  (make-instance
   'cl-harness/src/agent/template-policy:template-fix-policy
   :system (env "CLH_SYSTEM") :test-system (env "CLH_TEST_SYSTEM")
   :snippet-fn (make-judge-fn *provider*
                              :system-prompt
                              cl-harness/src/agent/template-body:+template-snippet-system-prompt+)
   :targets (targets-from-env)
   :source-files (source-files)
   :clear-fasls t :k 3))

(defun env-factory (mission log)
  (declare (ignore mission))
  (make-cl-mcp-environment :condition :runtime-native :event-log log))

(defun governor-factory (mission)
  (declare (ignore mission))
  (make-instance 'governor :max-actions 300
                 :max-consecutive-failed-patches nil
                 :max-stalled-verify-cycles nil
                 :max-consecutive-identical-actions nil))

(defun main ()
  (let* ((log-path (merge-pathnames
                    (format nil "tmplbench-~A.jsonl" (get-universal-time))
                    (uiop:temporary-directory)))
         (mission (make-instance 'mission :id "template-bench"
                                 :goal (env "CLH_GOAL" "fix the failing tests")
                                 :log-path log-path))
         (queue (make-instance 'mission-queue)))
    (enqueue-mission queue mission)
    (format t "~&;;; template-bench log: ~A~%" log-path)
    (finish-output)
    (multiple-value-bind (status reason)
        (run-mission mission queue
                     :environment-factory #'env-factory
                     :policy-factory #'policy-factory
                     :governor-factory #'governor-factory
                     :max-steps 300)
      (format t "~&;;; status : ~A~%;;; reason : ~A~%" status reason)
      (finish-output)
      (uiop:quit (if (eq status :done) 0 1)))))

(main)
```

注意: `cl-harness-agent` パッケージが `make-openai-provider`/`make-judge-fn`/`make-cl-mcp-environment`/`governor`/`mission`/`mission-queue`/`enqueue-mission`/`run-mission` を export していることを確認して use する (足りなければ package-qualified 名を使う)。`cl-harness/src/agent/json:parse-json` の実シグネチャは json.lisp を読んで合わせる。

- [ ] **Step 2: P1 実走回帰 (LLM 直列)**

000-smoke で body 注入 1 本を実走し DONE を確認:

```bash
SCRATCH=<session scratchpad>; SB="$SCRATCH/p1-smoke"; rm -rf "$SB"
cp -r benchmarks/000-smoke/fixture "$SB"
export CL_HARNESS_LLM_BASE_URL="http://192.168.0.17:8000/v1" \
       CL_HARNESS_LLM_API_KEY="dummy" \
       CL_HARNESS_LLM_MODEL="nvidia/Qwen3.6-35B-A3B-NVFP4"
MCP_PROJECT_ROOT="$SB" CLH_SYSTEM=smoke CLH_TEST_SYSTEM=smoke/tests \
CLH_GOAL="fix add" \
CLH_TARGETS_JSON='[{"kind":"body","symbol":"ADD","file":"src/main.lisp","form_type":"defun","form_name":"add","head":"add (x y)","contract":"Return the sum of X and Y."}]' \
timeout 600 ros run --load tools/run-template-bench.lisp
```

Expected: `;;; status : DONE`。失敗したらイベントログ (出力された jsonl パス) を読み修正。

- [ ] **Step 3: Commit**

```bash
git add -A && git commit -m "feat(tools): generic template bench runner (injected targets)

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>"
```

---

# P2: head テンプレート

### Task 6: fixtures 012-rename-function / 013-method-specializer

**Files:**
- Create: `benchmarks/012-rename-function/{task.json,fixture/rename-function.asd,fixture/src/main.lisp,fixture/tests/main-test.lisp}`
- Create: `benchmarks/013-method-specializer/{task.json,fixture/method-specializer.asd,fixture/src/main.lisp,fixture/tests/main-test.lisp}`

- [ ] **Step 1: 012 を作成** (既存 002 の .asd/tests 構造を丸ごと踏襲。system 名 `rename-function`)

`benchmarks/012-rename-function/task.json`:

```json
{
  "id": "012-rename-function",
  "description": "rename-function: farewell is undefined because defun was misspelled farewel.",
  "system": "rename-function",
  "test-system": "rename-function/tests",
  "issue": "The rename-function/tests::farewell-says-bye rove test fails because rename-function:farewell is undefined. Fix the definition name so the exported function exists.",
  "fixture-dir": "fixture"
}
```

`fixture/src/main.lisp`:

```lisp
(defpackage #:rename-function/src/main
  (:nicknames #:rename-function)
  (:use #:cl)
  (:export #:farewell))

(in-package #:rename-function/src/main)

(defun farewel (name)
  "Return a farewell message for NAME."
  (format nil "Bye ~A" name))
```

`fixture/tests/main-test.lisp`:

```lisp
(defpackage #:rename-function/tests/main-test
  (:use #:cl #:rove))

(in-package #:rename-function/tests/main-test)

(deftest farewell-says-bye
  (ok (equal "Bye Ann" (uiop:symbol-call :rename-function :farewell "Ann"))))
```

(`uiop:symbol-call` を使うのは、`rename-function:farewell` を直接書くと**テストファイルの read 時**に unexported エラーになり、undefined-function という意図した赤にならないため。002 の tests がどう書いているかを読み、同じ流儀ならそれに合わせる。)

`fixture/rename-function.asd` は 002 の .asd をコピーして system 名を全置換。

- [ ] **Step 2: 013 を作成** (system 名 `method-specializer`)

`fixture/src/main.lisp`:

```lisp
(defpackage #:method-specializer/src/main
  (:nicknames #:method-specializer)
  (:use #:cl)
  (:export #:dog #:cat #:speak))

(in-package #:method-specializer/src/main)

(defclass dog () ())

(defclass cat () ())

(defgeneric speak (animal)
  (:documentation "Return the sound ANIMAL makes as a string."))

;; BUG: the method is specialized on CAT but the suite exercises DOG.
(defmethod speak ((animal cat))
  "Woof")
```

`fixture/tests/main-test.lisp`:

```lisp
(defpackage #:method-specializer/tests/main-test
  (:use #:cl #:rove)
  (:import-from #:method-specializer #:dog #:speak))

(in-package #:method-specializer/tests/main-test)

(deftest speak-dog-woofs
  (ok (equal "Woof" (speak (make-instance 'dog)))))
```

task.json は 012 と同じ形式 (issue: "The method-specializer/tests::speak-dog-woofs test fails with no-applicable-method: speak is specialized on the wrong class. Fix the method's specializer.")。

- [ ] **Step 3: クリーンイメージで「ロード可能かつ赤」を検証**

```bash
for f in 012-rename-function 013-method-specializer; do
  sys=$(python3 -c "import json;print(json.load(open('benchmarks/$f/task.json'))['system'])")
  ros run --non-interactive --eval "(progn (push (truename \"benchmarks/$f/fixture/\") asdf:*central-registry*) (handler-case (progn (asdf:load-system :$sys) (asdf:test-system :$sys) (format t \"~&GREEN-UNEXPECTED~%\")) (error (c) (format t \"~&RED-AS-EXPECTED: ~A~%\" c))) (uiop:quit 0))"
done
```

Expected: 両方 `RED-AS-EXPECTED` (かつ load 自体のエラーでないこと — rove の test-op 失敗であることを出力で確認)。rove の test-op が error を signal しない場合は `(rove:run :<sys>/tests)` の戻り値 NIL を赤の証拠に使う。

- [ ] **Step 4: Commit**

```bash
git add benchmarks/012-rename-function benchmarks/013-method-specializer
git commit -m "bench: add head-template fixtures 012-rename-function / 013-method-specializer

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>"
```

### Task 7: template-head.lisp

**Files:**
- Create: `src/agent/template-head.lisp`
- Create: `tests/agent/template-head-test.lisp`
- Modify: `cl-harness.asd`

- [ ] **Step 1: 失敗するテストを書く** (`tests/agent/template-head-test.lisp`)

```lisp
;;;; tests/agent/template-head-test.lisp

(defpackage #:cl-harness/tests/agent/template-head-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/template-protocol
                #:make-edit-target #:find-template
                #:template-extract #:template-edit-decision)
  (:import-from #:cl-harness/src/agent/template-head
                #:head-end-position #:recompose-definition))

(in-package #:cl-harness/tests/agent/template-head-test)

(defun %head-target (&key (form-name "farewel") (form-type "defun"))
  (make-edit-target :kind :head :symbol "FAREWELL" :file "src/main.lisp"
                    :form-type form-type :form-name form-name))

(deftest head-end-skips-name-and-lambda-list
  (let ((text "(defun farewel (name)
  \"doc\"
  (format nil \"Bye ~A\" name))"))
    ;; position right after the lambda-list's closing paren
    (ok (= (length "(defun farewel (name)")
           (head-end-position text (find-package :cl-user))))))

(deftest head-end-handles-defmethod-qualifier-and-specializers
  (let ((text "(defmethod speak :around ((a cat) x) x)"))
    (ok (= (length "(defmethod speak :around ((a cat) x)")
           (head-end-position text (find-package :cl-user))))))

(deftest recompose-preserves-body-verbatim
  (let ((original "(defun farewel (name)
  \"Return a farewell.\"  ; keep this comment
  (format nil \"Bye ~A\" name))"))
    (let ((new (recompose-definition original "farewell (name)"
                                     (find-package :cl-user))))
      (ok (uiop:string-prefix-p "(defun farewell (name)" new))
      (ok (search "keep this comment" new))
      (ok (search "(format nil \"Bye ~A\" name))" new)))))

(deftest head-extract-accepts-bare-header
  (multiple-value-bind (candidate reason)
      (template-extract (find-template :head)
                        "farewell (name)"
                        (%head-target))
    (declare (ignore reason))
    (ok (equal "farewell (name)" candidate))))

(deftest head-extract-unwraps-full-definition-reply
  (multiple-value-bind (candidate)
      (template-extract (find-template :head)
                        "(defun farewell (name) (format nil \"Bye ~A\" name))"
                        (%head-target))
    (ok (equal "farewell (name)" candidate))))

(deftest head-extract-rejects-prose
  (multiple-value-bind (candidate reason feedback)
      (template-extract (find-template :head)
                        "you should rename it"
                        (%head-target))
    (declare (ignore reason))
    (ok (null candidate))
    (ok (stringp feedback))))

(deftest head-edit-decision-replaces-old-form
  (let* ((file-text "(in-package :x)

(defun farewel (name)
  (format nil \"Bye ~A\" name))")
         (tgt (%head-target)))
    (multiple-value-bind (decision feedback)
        (template-edit-decision (find-template :head) tgt "farewell (name)"
                                :file-text file-text)
      (ok (null feedback))
      (let ((args (cl-harness/src/agent/kernel:decision-arguments decision)))
        (ok (equal "farewel" (gethash "form_name" args)))
        (ok (uiop:string-prefix-p "(defun farewell (name)"
                                  (gethash "content" args)))))))

(deftest head-edit-decision-fails-closed-when-form-missing
  (multiple-value-bind (decision feedback)
      (template-edit-decision (find-template :head) (%head-target)
                              "farewell (name)"
                              :file-text "(defun other () 1)")
    (ok (null decision))
    (ok (stringp feedback))))
```

(NOTE: kernel の decision アクセサ名 (`decision-arguments`/`decision-tool` 等) は `src/agent/kernel.lisp` の実物を読んで正確に合わせる。)

- [ ] **Step 2: 実装** (`src/agent/template-head.lisp` 全文の骨子)

```lisp
;;;; src/agent/template-head.lisp
;;;;
;;;; The head template: fix a definition's NAME / lambda-list /
;;;; specializers while the harness preserves the body VERBATIM
;;;; (comments included) via reader-positioned text surgery. Covers the
;;;; rename (002-shape) and wrong-specializer (004-shape) failures that
;;;; are out of the body template's model.

(defpackage #:cl-harness/src/agent/template-head
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/kernel #:make-decision)
  (:import-from #:cl-harness/src/agent/template-protocol
                #:template-system-prompt #:template-prompt
                #:template-extract #:template-edit-decision
                #:template-resolved-p #:register-template
                #:default-symbol-resolved-p
                #:target-symbol #:target-file #:target-form-type
                #:target-form-name #:target-contract
                #:read-spans #:read-body-forms #:strip-reply
                #:definition-form-p)
  (:export #:head-template
           #:head-end-position
           #:recompose-definition
           #:+head-system-prompt+))

(in-package #:cl-harness/src/agent/template-head)

(defparameter +head-system-prompt+
  "You are a Common Lisp definition-header oracle. You are given one
definition whose header (name and lambda list / specializers) is wrong,
plus the failing tests. Reply with ONLY the corrected header: the
definition name followed by the lambda list, e.g.
  greet (name)
or for a method
  speak ((animal dog))
No defun/defmethod keyword, no body, no markdown, no prose.")

(defun head-end-position (text package)
  "Character position in TEXT (one whole definition form) right after
the lambda-list: reads operator, name, any qualifier atoms, then the
lambda-list, using the real reader (*read-eval* nil)."
  (let ((*package* package) (*read-eval* nil))
    (with-input-from-string (stream text)
      ;; enter the outer form
      (loop for ch = (read-char stream)
            until (char= ch #\())
      (read stream)                     ; operator
      (read stream)                     ; name
      (loop for form = (read stream)
            until (listp form)          ; qualifiers are atoms
            finally (return (file-position stream))))))

(defun recompose-definition (original-text new-head package)
  "ORIGINAL-TEXT with its header replaced by NEW-HEAD; the body text
after the lambda-list is preserved verbatim."
  (let* ((end (head-end-position original-text package))
         (operator (let ((*read-eval* nil) (*package* package))
                     (with-input-from-string (s original-text)
                       (loop for ch = (read-char s) until (char= ch #\())
                       (string-downcase (princ-to-string (read s)))))))
    (format nil "(~A ~A~A" operator new-head (subseq original-text end))))

(defclass head-template () ())

(defmethod template-system-prompt ((template head-template))
  +head-system-prompt+)

(defmethod template-prompt ((template head-template) target
                            &key class-text feedback failed-tests goal)
  (declare (ignore class-text))
  (format nil
          "CURRENT DEFINITION (its header is wrong):~%~A~2%~
FAILING TESTS:~%~A~2%~
GOAL: ~A~@[~2%PREVIOUS ATTEMPT FAILED: ~A~]~2%~
Reply with ONLY the corrected header (name and lambda list)."
          (or (getf (cl-harness/src/agent/template-protocol:target-payload
                     target)
                    :original-form-text)
              "(unavailable — infer from tests)")
          (or failed-tests "(none captured)")
          (or goal (target-contract target) "make the failing tests pass")
          feedback))

(defmethod template-extract ((template head-template) raw target
                             &key (package (find-package :cl-user)))
  (let ((text (strip-reply raw)))
    (when (zerop (length text))
      (return-from template-extract
        (values nil :empty "reply was empty; emit `name (lambda-list)`")))
    (multiple-value-bind (forms end err)
        (read-body-forms (concatenate 'string "(" text ")") package)
      (declare (ignore end))
      ;; A full-definition reply: unwrap name + lambda-list.
      (multiple-value-bind (inner-forms inner-end inner-err)
          (read-body-forms text package)
        (declare (ignore inner-end))
        (when (and (not inner-err) (= 1 (length inner-forms))
                   (definition-form-p (first inner-forms)))
          (let* ((form (first inner-forms))
                 (rest (cddr form))
                 (quals '()))
            (loop while (and rest (not (listp (first rest))))
                  do (push (pop rest) quals))
            (return-from template-extract
              (let ((*print-case* :downcase) (*package* package)
                    (*print-pretty* nil))
                (values (format nil "~A~{ ~S~} ~S"
                                (string-downcase
                                 (princ-to-string (second form)))
                                (nreverse quals) (first rest))
                        nil nil))))))
      (when (or err (null forms) (not (symbolp (first forms)))
                (notany #'listp forms))
        (return-from template-extract
          (values nil :malformed
                  "emit ONLY `name (lambda-list)` — a symbol then a list")))
      (values text nil nil))))

(defmethod template-edit-decision ((template head-template) target candidate
                                   &key file-text)
  (unless (stringp file-text)
    (return-from template-edit-decision
      (values nil "no file snapshot available to locate the definition")))
  (let* ((package (find-package :cl-user))
         (spans (read-spans file-text package))
         (span (find-if
                (lambda (span)
                  (let ((form (first span)))
                    (and (consp form) (symbolp (second form))
                         (string-equal (symbol-name (second form))
                                       (target-form-name target)))))
                spans)))
    (unless span
      (return-from template-edit-decision
        (values nil (format nil "form ~A not found in ~A"
                            (target-form-name target)
                            (target-file target)))))
    (destructuring-bind (form start end) span
      (declare (ignore form))
      (let* ((original (subseq file-text start end))
             (content (recompose-definition original candidate package)))
        (values
         (make-decision
          :kind :act :tool "lisp-edit-form"
          :arguments (alexandria:plist-hash-table
                      (list "file_path" (target-file target)
                            "form_type" (target-form-type target)
                            "form_name" (target-form-name target)
                            "operation" "replace"
                            "content" content)
                      :test #'equal)
          :reason (format nil "template-fix(head): ~A" (target-symbol target)))
         nil)))))

(defmethod template-resolved-p ((template head-template) target result)
  (default-symbol-resolved-p target result))

(register-template :head (make-instance 'head-template))
```

実装上の注意:
- `read-spans` の戻り値は `(form start end)` のリスト (multiple-values に注意して受ける)。
- defmethod ターゲットの form_name は specializer 付きが必要な場合がある (`"speak ((animal cat))"`)。013 の注入では form_name にその形を渡す。span 検索は `(second form)` の**名前一致**で行い、複数一致 (オーバーロード) 時は最初の一致でよい (v1 制約としてコメントに明記)。
- `template-prompt` の FAILING TESTS 文字列は Task 8 で policy から渡す (下記)。

- [ ] **Step 3: policy に failed-tests/goal コンテキストを配線**

template-policy.lisp: slot `goal` (initarg :goal, initform nil) を追加し、`%build-prompt` 相当の呼び出しで `:goal (policy-goal policy)` と `:failed-tests (policy-failed-summary policy)` を渡す。

```lisp
(defun policy-failed-summary (policy)
  "A short textual summary of the latest failed_tests for prompts."
  (let ((result (policy-last-tests-result policy)))
    (when (hash-table-p result)
      (let ((failed (gethash "failed_tests" result)))
        (when (and failed (plusp (length failed)))
          (with-output-to-string (out)
            (loop for entry across failed
                  for i from 0 below 5
                  do (format out "- ~A: ~A~%"
                             (gethash "test_name" entry)
                             (or (gethash "reason" entry)
                                 (gethash "description" entry) "")))))))))
```

head ターゲットの payload `:original-form-text` は `%snapshot` で埋める: snapshot 取得時、現在ターゲットが :head で payload 未設定なら span を引いて `(setf (getf ...) ...)`… ただし struct の payload plist 更新は `(setf (target-payload tgt) (list* :original-form-text text (target-payload tgt)))`。**edit-decision 側でも file-text から取り直すので、これはプロンプト表示用**。gen が snapshot より先に走る順序 (gen→snapshot→edit) を考慮し、head/clause/insert ターゲットは **gen の前に snapshot を取る**よう `%advance`/`%finish-discovery` の直後で kind≠:body なら :snapshot 状態を先行させる:

```lisp
(defun %start-target (policy)
  "First decision for the current target: non-body kinds snapshot the
file BEFORE generation so the prompt can show the original form."
  (let ((tgt (policy-current policy)))
    (cond ((null tgt) (%clean-consult policy))
          ((and (not (eq (target-kind tgt) :body))
                (not (%snapshot-for policy tgt)))
           (setf (policy-pending-candidate policy) nil
                 (policy-state policy) :snapshot)
           (make-decision :kind :act :tool "fs-read-file"
                          :arguments (alexandria:plist-hash-table
                                      (list "path" (target-file tgt))
                                      :test #'equal)
                          :reason "snapshot before generation"))
          (t (%gen policy)))))
```

`%snapshot` は pending-candidate が nil なら (gen 前 snapshot) → payload に original-form-text を埋めて `(%gen policy)`、非 nil なら従来どおり edit へ。`%advance`/`%finish-discovery` の `(%gen policy)` 呼び出しを `(%start-target policy)` に置換。

- [ ] **Step 4: system-prompt の種別対応**

snippet-fn は system プロンプト固定 (body 用) のため、head では誤誘導になる。policy の LLM 呼び出しを「system プロンプトも種別から取る」形へ: policy に `provider` を直接持たせるのは大改造なので、**snippet-fn の契約を (system-prompt user-prompt → reply) の 2 引数関数に拡張**する:

- `run-template-bench.lisp` / `run-template.lisp` の snippet-fn 構築を `(lambda (system user) (funcall (make-judge-fn *provider* :system-prompt system) user))` に変更。
- policy の `%gen`: `(funcall (policy-snippet-fn policy) (template-system-prompt (%target-template tgt)) prompt)`。
- 既存テスト (canned snippet-fn) は 2 引数に追随 (`(lambda (sys usr) (declare (ignore sys)) ...)`)。
- 後方互換は不要 (snippet-fn の利用箇所は run-template*.lisp とテストのみ。grep `snippet-fn` で全箇所を確認して更新)。

- [ ] **Step 5: RED→GREEN、スイート全緑、mallet、Commit**

```bash
git add -A && git commit -m "feat(agent): head template — rename/specializer fixes with verbatim body

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>"
```

### Task 8: head を 012/013 で実走検証 (LLM 直列)

- [ ] **Step 1: 012 実走**

```bash
SB="$SCRATCH/p2-012"; rm -rf "$SB"; cp -r benchmarks/012-rename-function/fixture "$SB"
MCP_PROJECT_ROOT="$SB" CLH_SYSTEM=rename-function CLH_TEST_SYSTEM=rename-function/tests \
CLH_GOAL="rename-function:farewell is undefined; the definition name is misspelled" \
CLH_TARGETS_JSON='[{"kind":"head","symbol":"FAREWELL","file":"src/main.lisp","form_type":"defun","form_name":"farewel"}]' \
timeout 600 ros run --load tools/run-template-bench.lisp
```

Expected: DONE。失敗したらイベントログで LLM 応答と extract/decision を確認し、プロンプト/抽出を調整 (調整は TDD: 先に unit テストへ症例を追加)。

- [ ] **Step 2: 013 実走**

```bash
SB="$SCRATCH/p2-013"; rm -rf "$SB"; cp -r benchmarks/013-method-specializer/fixture "$SB"
MCP_PROJECT_ROOT="$SB" CLH_SYSTEM=method-specializer CLH_TEST_SYSTEM=method-specializer/tests \
CLH_GOAL="speak is specialized on the wrong class; tests call it on a dog" \
CLH_TARGETS_JSON='[{"kind":"head","symbol":"SPEAK","file":"src/main.lisp","form_type":"defmethod","form_name":"speak ((animal cat))"}]' \
timeout 600 ros run --load tools/run-template-bench.lisp
```

Expected: DONE。注意: form_name の specializer 形式が lisp-edit-form の matcher と一致すること (span 検索は名前一致なので "speak" でも見つかるが、**lisp-edit-form の form_name には specializer 付きが必須**。edit-decision は target-form-name をそのまま matcher に使うため、013 は specializer 付きで注入する)。

- [ ] **Step 3: 結果を docs に記録して Commit**

`docs/benchmarks/results-<today>-template-vocabulary.md` を新設し、P2 実走結果 (fixture / status / 备考) を表で記録。以降のタスクで追記していく。

```bash
git add -A && git commit -m "bench: head template validated on 012/013 (injected targets)

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>"
```

---

# P3: defpackage-clause テンプレート

### Task 9: fixtures 014-missing-import-src / 015-missing-export

**Files:** (012/013 と同じ構造)
- Create: `benchmarks/014-missing-import-src/...` (system `missing-import-src`)
- Create: `benchmarks/015-missing-export/...` (system `missing-export`)

- [ ] **Step 1: 014** — src が 2 ファイル構成。`src/util.lisp`:

```lisp
(defpackage #:missing-import-src/src/util
  (:use #:cl)
  (:export #:add-one))

(in-package #:missing-import-src/src/util)

(defun add-one (n)
  "Return N + 1."
  (1+ n))
```

`src/main.lisp` (BUG: :import-from が #:double を書き忘れ #:add-one しか import していない、ではなく **symbol 名を誤記**):

```lisp
(defpackage #:missing-import-src/src/main
  (:nicknames #:missing-import-src)
  (:use #:cl)
  (:import-from #:missing-import-src/src/util
                #:add-1)
  (:export #:bump-twice))

(in-package #:missing-import-src/src/main)

(defun bump-twice (n)
  "Return N bumped twice."
  (add-one (add-one n)))
```

→ ロード時: `:import-from` の `#:add-1` は util に存在しないため **uiop:define-package がエラー** (package-inferred で defpackage は define-package に書き換えられ、存在しない symbol の import はエラーになる — 実挙動を Step 3 で確認し、もしエラーにならない処理系挙動なら `add-one` 参照が undefined-function になる別の赤で成立するのでそれでもよい)。test は `(ok (= 7 (missing-import-src:bump-twice 5)))`。task.json issue: "Loading fails (or bump-twice is broken) because src/main.lisp's defpackage imports a misspelled symbol from the util package. Fix the :import-from clause."

- [ ] **Step 2: 015** — `src/main.lisp`:

```lisp
(defpackage #:missing-export/src/main
  (:nicknames #:missing-export)
  (:use #:cl)
  (:export #:main-entry))

(in-package #:missing-export/src/main)

(defun main-entry ()
  "Entry point."
  (scale 21 2))

(defun scale (n factor)
  "Return N * FACTOR."
  (* n factor))
```

test: `(ok (= 10 (uiop:symbol-call :missing-export :scale 5 2)))` — `scale` が unexported なので symbol-call が「not external」相当で失敗 → 赤。issue: "The tests call missing-export:scale but the defpackage does not export it. Fix the :export clause."

- [ ] **Step 3: クリーンイメージで赤検証** (Task 6 Step 3 と同じコマンド形。014 は load エラーでも可 — その場合の表示 `RED-AS-EXPECTED: <load error>` を記録)

- [ ] **Step 4: Commit** (`bench: add clause-template fixtures 014/015`)

### Task 10: template-clause.lisp

**Files:**
- Create: `src/agent/template-clause.lisp`
- Create: `tests/agent/template-clause-test.lisp`
- Modify: `cl-harness.asd`

- [ ] **Step 1: 失敗するテストを書く** — 要点 (完全なファイルは head-test の構造を踏襲):

```lisp
(deftest locate-clause-finds-span
  (let ((text "(defpackage #:foo (:use #:cl) (:import-from #:bar #:baz) (:export #:e))"))
    (multiple-value-bind (clause-text start end)
        (locate-clause text :import-from (find-package :cl-user))
      (declare (ignore start end))
      (ok (equal "(:import-from #:bar #:baz)" clause-text)))))

(deftest clause-extract-accepts-single-clause
  (multiple-value-bind (candidate)
      (template-extract (find-template :defpackage-clause)
                        "(:import-from #:bar #:quux)"
                        (%clause-target))
    (ok (equal "(:import-from #:bar #:quux)" candidate))))

(deftest clause-extract-rejects-non-clause
  (multiple-value-bind (candidate reason feedback)
      (template-extract (find-template :defpackage-clause)
                        "(defpackage #:foo)"
                        (%clause-target))
    (declare (ignore reason))
    (ok (null candidate)) (ok (stringp feedback))))

(deftest clause-edit-decision-is-a-patch
  (let ((file-text "(defpackage #:missing-import-src/src/main
  (:use #:cl)
  (:import-from #:missing-import-src/src/util
                #:add-1)
  (:export #:bump-twice))

(in-package #:missing-import-src/src/main)"))
    (multiple-value-bind (decision feedback)
        (template-edit-decision (find-template :defpackage-clause)
                                (%clause-target)
                                "(:import-from #:missing-import-src/src/util
                #:add-one)"
                                :file-text file-text)
      (ok (null feedback))
      (let ((args (cl-harness/src/agent/kernel:decision-arguments decision)))
        (ok (equal "lisp-patch-form" (cl-harness/src/agent/kernel:decision-tool decision)))
        (ok (equal "defpackage" (gethash "form_type" args)))
        (ok (search "#:add-1" (gethash "old_text" args)))
        (ok (search "#:add-one" (gethash "new_text" args)))))))

(deftest clause-edit-decision-fails-closed-without-clause
  (multiple-value-bind (decision feedback)
      (template-edit-decision (find-template :defpackage-clause)
                              (%clause-target)
                              "(:import-from #:x #:y)"
                              :file-text "(defpackage #:other (:use #:cl))")
    (ok (null decision))
    (ok (stringp feedback))))
```

`%clause-target` ヘルパー:

```lisp
(defun %clause-target ()
  (make-edit-target :kind :defpackage-clause :symbol "ADD-ONE"
                    :file "src/main.lisp" :form-type "defpackage"
                    :form-name "missing-import-src/src/main"
                    :payload (list :clause-key :import-from)))
```

- [ ] **Step 2: 実装** — 骨子:

```lisp
(defparameter +clause-keywords+
  '(:import-from :export :use :shadow :shadowing-import-from :nicknames))

(defparameter +clause-system-prompt+
  "You are a Common Lisp defpackage-clause oracle. You are given a
defpackage form with one wrong clause, plus the failing evidence.
Reply with ONLY the corrected clause s-expression, e.g.
  (:import-from #:my-pkg #:the-symbol)
or
  (:export #:a #:b)
No defpackage wrapper, no markdown, no prose.")

(defun locate-clause (defpackage-text clause-key package)
  "Find the (:CLAUSE-KEY ...) subform inside DEFPACKAGE-TEXT.
Returns (values clause-text start end) or NIL. Uses READ-FROM-STRING
for exact spans (strings/comments handled by the reader)."
  (let ((*package* package) (*read-eval* nil)
        (key-name (symbol-name clause-key)))
    (loop with pos = 0
          for open = (position #\( defpackage-text :start pos)
          while open
          do (handler-case
                 (multiple-value-bind (form next)
                     (read-from-string defpackage-text nil nil :start open)
                   (when (and (consp form) (keywordp (first form))
                              (string-equal (symbol-name (first form))
                                            key-name))
                     (return (values (subseq defpackage-text open next)
                                     open next)))
                   (setf pos (1+ open)))
               (error () (setf pos (1+ open)))))))
```

- target 規約: `target-form-name` = パッケージ名 (defpackage matcher 用)、`target-file` = defpackage のあるファイル、payload `:clause-key` = keyword (診断/注入が指定)。symbol = テスト可視シンボル (ADD-ONE / SCALE)。
- `template-edit-decision`: file-text から read-spans で defpackage span (op= "DEFPACKAGE" かつ (second form) 名が form-name に string-equal) を探し、その text 内で `locate-clause`。見つかった old clause text → `lisp-patch-form` decision:

```lisp
(make-decision
 :kind :act :tool "lisp-patch-form"
 :arguments (alexandria:plist-hash-table
             (list "file_path" (target-file target)
                   "form_type" "defpackage"
                   "form_name" (target-form-name target)
                   "old_text" clause-text
                   "new_text" candidate)
             :test #'equal)
 :reason (format nil "template-fix(clause): ~A" (target-symbol target)))
```

- clause が見つからない場合 (015 の :export はある想定だが将来の欠落ケース): `(values nil "clause not found ...")` — fail-closed。
- `template-extract`: strip → read 1 form → consp + keywordp first + member +clause-keywords+ (string-equal で比較。パッケージ差異を吸収するため `(intern (symbol-name (first form)) :keyword)` で正規化)。candidate は **strip 済み生テキスト** (プリントし直さない — `#:` 表記を保つ)。
- `template-resolved-p` = default-symbol-resolved-p。
- `register-template :defpackage-clause` (+ alias `:clause` も同じインスタンスで register)。
- prompt: payload `:original-form-text` (= defpackage 全文。%snapshot が埋める — head と同じ機構が kind 非依存に働くことを確認) + failed-tests + goal。

- [ ] **Step 3: 014/015 実走 (LLM 直列)**

```bash
# 014: import 節の修正
CLH_TARGETS_JSON='[{"kind":"defpackage-clause","symbol":"ADD-ONE","file":"src/main.lisp","form_type":"defpackage","form_name":"missing-import-src/src/main","payload":{"clause-key":"import-from"}}]'
# 015: export 節の修正
CLH_TARGETS_JSON='[{"kind":"defpackage-clause","symbol":"SCALE","file":"src/main.lisp","form_type":"defpackage","form_name":"missing-export/src/main","payload":{"clause-key":"export"}}]'
```

(sandbox 準備・env は Task 8 と同形。) Expected: 両方 DONE。014 は baseline load が赤でも FSM が進むこと (baseline load/run-tests 失敗は許容されている) を確認 — 進まなければ %disc-filter/%baseline 系の該当分岐を直す (絶対に偽 DONE 側に緩めない)。
payload の clause-key は run-template-bench の parse-target で keyword 化される (`:CLAUSE-KEY "import-from"` → 実装側で `(intern (string-upcase v) :keyword)` に正規化するヘルパーを protocol に置く)。

- [ ] **Step 4: 結果記録 + Commit** (`feat(agent): defpackage-clause template + fixtures validation`)

---

# P4: 診断ディスパッチ + blind ベンチ

### Task 11: template-dispatch.lisp

**Files:**
- Create: `src/agent/template-dispatch.lisp`
- Create: `tests/agent/template-dispatch-test.lisp`
- Modify: `cl-harness.asd`

- [ ] **Step 1: 失敗するテストを書く** — canned judge-fn で:

```lisp
(deftest parse-dispatch-accepts-array-and-object
  (ok (= 2 (length (parse-dispatch-reply
                    "[{\"template\":\"body\",\"file\":\"src/main.lisp\",\"form_type\":\"defun\",\"form_name\":\"add\",\"symbol\":\"ADD\"},
                      {\"template\":\"head\",\"file\":\"src/main.lisp\",\"form_type\":\"defun\",\"form_name\":\"farewel\",\"symbol\":\"FAREWELL\"}]"))))
  (ok (= 1 (length (parse-dispatch-reply
                    "{\"template\":\"body\",\"file\":\"src/main.lisp\",\"form_type\":\"defun\",\"form_name\":\"add\",\"symbol\":\"ADD\"}")))))

(deftest parse-dispatch-rejects-unknown-template
  (multiple-value-bind (targets feedback)
      (parse-dispatch-reply "{\"template\":\"rewrite-everything\",\"file\":\"a\",\"symbol\":\"X\"}")
    (ok (null targets)) (ok (stringp feedback))))

(deftest validate-rejects-missing-form-and-test-files
  (let ((sources '(("src/main.lisp" . "(defun add (x y) 1)")
                   ("tests/main-test.lisp" . "(deftest t1 (ok t))"))))
    (flet ((spec (&rest kv)
             (alexandria:plist-hash-table kv :test #'equal)))
      ;; body target naming a missing form -> rejected with feedback
      (multiple-value-bind (valid feedback)
          (validate-dispatch-targets
           (list (spec "template" "body" "file" "src/main.lisp"
                       "form_type" "defun" "form_name" "sub" "symbol" "SUB"))
           sources)
        (ok (null valid))
        (ok (search "sub" feedback)))
      ;; test file -> rejected unless :allow-test-targets
      (multiple-value-bind (valid feedback)
          (validate-dispatch-targets
           (list (spec "template" "body" "file" "tests/main-test.lisp"
                       "form_type" "defun" "form_name" "t1" "symbol" "T1"))
           sources)
        (declare (ignore feedback))
        (ok (null valid)))
      ;; insert whose symbol IS already defined -> rejected
      (multiple-value-bind (valid feedback)
          (validate-dispatch-targets
           (list (spec "template" "insert-definition" "file" "src/main.lisp"
                       "symbol" "ADD"))
           sources)
        (declare (ignore feedback))
        (ok (null valid)))
      ;; a correct body target passes
      (multiple-value-bind (valid feedback)
          (validate-dispatch-targets
           (list (spec "template" "body" "file" "src/main.lisp"
                       "form_type" "defun" "form_name" "add" "symbol" "ADD"))
           sources)
        (declare (ignore feedback))
        (ok (= 1 (length valid)))))))

(deftest dispatch-targets-retries-then-fails-closed
  (let* ((calls 0)
         (flaky (lambda (prompt)
                  (declare (ignore prompt))
                  (incf calls)
                  (if (< calls 3)
                      "sorry, I think you should..."
                      "[{\"template\":\"body\",\"file\":\"src/main.lisp\",\"form_type\":\"defun\",\"form_name\":\"add\",\"symbol\":\"ADD\"}]"))))
    (multiple-value-bind (targets reason)
        (dispatch-targets flaky "fix add" "- add-test: failed"
                          '(("src/main.lisp" . "(defun add (x y) 1)"))
                          :k 3)
      (declare (ignore reason))
      (ok (= 1 (length targets)))
      (ok (eq :body (cl-harness/src/agent/template-protocol:target-kind
                     (first targets))))))
  (multiple-value-bind (targets reason)
      (dispatch-targets (lambda (p) (declare (ignore p)) "garbage")
                        "goal" "" '(("src/main.lisp" . "(defun add () 1)"))
                        :k 2)
    (ok (null targets))
    (ok (stringp reason))))
```

- [ ] **Step 2: 実装** — 骨子:

```lisp
(defparameter +dispatch-system-prompt+
  "You are a Common Lisp fix planner. You are given a goal, failing
test evidence, and source files. Decide the SMALLEST edit that fixes
the failure and reply with ONLY a JSON array of edit targets:
[{\"template\": one of \"body\" | \"head\" | \"defpackage-clause\" | \"insert-definition\",
  \"file\": source file path,
  \"form_type\": \"defun\"|\"defmethod\"|\"defclass\"|\"defmacro\"|\"defpackage\",
  \"form_name\": name of the EXISTING form to edit (for defmethod include
                 specializers, e.g. \"speak ((animal cat))\"; omit for
                 insert-definition),
  \"symbol\": the operator name the failing tests reference,
  \"clause_key\": for defpackage-clause only — \"import-from\"|\"export\"|...,
  \"contract\": one sentence: what the edit must achieve}]
Rules: body = the definition exists and its body is wrong. head = the
definition's NAME or lambda-list/specializers are wrong (e.g. tests
call a name that does not exist but a near-miss definition does).
defpackage-clause = an :import-from/:export clause is wrong or
incomplete. insert-definition = the tests need a definition that does
not exist at all. No markdown, no prose.")

(defparameter +kind-aliases+
  '(("body" . :body)
    ("head" . :head)
    ("defpackage-clause" . :defpackage-clause)
    ("clause" . :defpackage-clause)
    ("insert-definition" . :insert-definition)
    ("insert" . :insert-definition)))

(defun %spec-kind (spec)
  "The template kind keyword for SPEC's \"template\" string, or NIL."
  (cdr (assoc (gethash "template" spec) +kind-aliases+ :test #'equal)))

(defun parse-dispatch-reply (raw)
  "Parse RAW into a list of spec hash-tables. Returns (values specs NIL)
or (values NIL feedback). Accepts a JSON array or a single object."
  (handler-case
      (let* ((parsed (cl-harness/src/agent/json:parse-json
                      (strip-code-fence raw)))
             (specs (cond ((hash-table-p parsed) (list parsed))
                          ((or (listp parsed) (vectorp parsed))
                           (coerce parsed 'list))
                          (t nil))))
        (cond
          ((null specs)
           (values nil "reply was not a JSON array of edit targets"))
          ((notevery #'hash-table-p specs)
           (values nil "every array element must be a JSON object"))
          ((notevery #'%spec-kind specs)
           (values nil (format nil "unknown template kind; use one of ~{~A~^, ~}"
                               (mapcar #'car +kind-aliases+))))
          ((notevery (lambda (s) (stringp (gethash "file" s))) specs)
           (values nil "every target needs a \"file\""))
          ((notevery (lambda (s) (stringp (gethash "symbol" s))) specs)
           (values nil "every target needs a \"symbol\""))
          (t (values specs nil))))
    (error (condition)
      (values nil (format nil "reply was not valid JSON: ~A" condition)))))

(defun %test-file-p (path)
  (or (search "tests/" path) (search "-test" path)))

(defun %defined-in-sources-p (name sources package)
  "True when a top-level definition named NAME exists in any SOURCES entry."
  (some (lambda (entry)
          (some (lambda (span)
                  (let ((form (first span)))
                    (and (definition-form-p form)
                         (symbolp (second form))
                         (string-equal (symbol-name (second form)) name))))
                (read-spans (cdr entry) package)))
        sources))

(defun %form-exists-p (spec sources package)
  "True when SPEC's form_name names a top-level form in SPEC's file.
For defpackage targets the match is on the package name."
  (let* ((file (gethash "file" spec))
         (text (cdr (assoc file sources :test #'equal)))
         (name (gethash "form_name" spec)))
    (and (stringp text) (stringp name)
         (let ((bare (subseq name 0 (or (position #\Space name)
                                        (length name)))))
           (some (lambda (span)
                   (let ((form (first span)))
                     (and (consp form) (symbolp (second form))
                          (string-equal (symbol-name (second form)) bare))))
                 (read-spans text package))))))

(defun validate-dispatch-targets (specs sources
                                  &key allow-test-targets
                                       (package (find-package :cl-user)))
  "Split SPECS into harness-verified targets. Returns (values targets
feedback): FEEDBACK is NIL when every spec validated, else a corrective
message and TARGETS is NIL (all-or-nothing keeps the retry loop simple)."
  (let ((problems '()))
    (dolist (spec specs)
      (let ((kind (%spec-kind spec))
            (file (gethash "file" spec)))
        (cond
          ((not (assoc file sources :test #'equal))
           (push (format nil "~A is not among the mission's source files" file)
                 problems))
          ((and (%test-file-p file) (not allow-test-targets))
           (push (format nil "~A is a test file; fix the source instead" file)
                 problems))
          ((eq kind :insert-definition)
           (when (%defined-in-sources-p (gethash "symbol" spec) sources package)
             (push (format nil "~A is already defined; use body or head instead"
                           (gethash "symbol" spec))
                   problems)))
          (t
           (unless (%form-exists-p spec sources package)
             (push (format nil "form ~A not found in ~A"
                           (gethash "form_name" spec) file)
                   problems))))))
    (if problems
        (values nil (format nil "~{- ~A~^~%~}" (nreverse problems)))
        (values (mapcar #'build-edit-target specs) nil))))

(defun build-edit-target (spec)
  "An edit-target from a validated dispatch SPEC hash-table."
  (make-edit-target
   :kind (%spec-kind spec)
   :symbol (string-upcase (gethash "symbol" spec))
   :file (gethash "file" spec)
   :form-type (or (gethash "form_type" spec) "defun")
   :form-name (gethash "form_name" spec)
   :head (gethash "form_name" spec)
   :contract (gethash "contract" spec)
   :payload (let ((clause (gethash "clause_key" spec)))
              (when clause
                (list :clause-key
                      (intern (string-upcase clause) :keyword))))))

(defun dispatch-targets (judge-fn goal failed-summary sources
                         &key (k 3) allow-test-targets
                              (package (find-package :cl-user)))
  "One diagnosis round (<=K attempts, corrective feedback fed back).
SOURCES is an alist of (path . text). Returns (values targets NIL) or
\(values NIL reason). Fail-closed: no guessed targets, ever."
  (let ((feedback nil))
    (dotimes (attempt k)
      (declare (ignorable attempt))
      (let ((raw (handler-case
                     (funcall judge-fn (%dispatch-prompt goal failed-summary
                                                         sources feedback))
                   (error (condition)
                     (setf feedback (format nil "model call error: ~A" condition))
                     nil))))
        (when raw
          (multiple-value-bind (specs parse-feedback) (parse-dispatch-reply raw)
            (if (null specs)
                (setf feedback parse-feedback)
                (multiple-value-bind (targets validate-feedback)
                    (validate-dispatch-targets
                     specs sources :allow-test-targets allow-test-targets
                                   :package package)
                  (if targets
                      (return-from dispatch-targets (values targets nil))
                      (setf feedback validate-feedback))))))))
    (values nil (or feedback "dispatch exhausted"))))

(defun %dispatch-prompt (goal failed-summary sources feedback)
  (format nil "GOAL: ~A~2%FAILING TESTS:~%~A~2%SOURCE FILES:~%~:{FILE ~A:~%```~%~A~%```~%~}~
~@[~%YOUR PREVIOUS REPLY WAS REJECTED:~%~A~2%~]~
Reply with ONLY the JSON array."
          (or goal "make the failing tests pass")
          (or failed-summary "(no per-test detail; the system may fail to load)")
          (mapcar (lambda (entry) (list (car entry) (cdr entry))) sources)
          feedback))
```

検証規則 (validate):
- `template` ∈ {body, head, defpackage-clause (alias clause), insert-definition (alias insert)}
- `file` が sources のキーに存在。テストファイル (パスに `tests/` または `-test` を含む) は allow-test-targets なしでは reject。
- body/head: `form_name` の名前が read-spans (該当 file text) に存在。
- defpackage-clause: file 内に defpackage があり `clause_key` が +clause-keywords+ 相当。
- insert-definition: `symbol` が **どの source にも定義されていない** (spans の (second form) 名と不一致)。
- reject 時は不合格理由を列挙した feedback を作り再試行へ。

- [ ] **Step 3: policy 統合**

template-policy に initarg `:dispatch-fn` (nil なら従来動作) を追加。`%disc` で読んだ source を `(policy-source-texts policy)` alist に蓄積 (slot 追加)。`%disc-filter` の末尾: targets が空 かつ dispatch-fn があれば `%finish-discovery` の代わりに:

```lisp
(defun %dispatch (policy)
  "Run the diagnosis dispatcher and queue its targets."
  (multiple-value-bind (targets reason)
      (dispatch-targets (policy-dispatch-fn policy)
                        (policy-goal policy)
                        (policy-failed-summary policy)
                        (policy-source-texts policy)
                        :k (policy-k policy))
    (cond (targets
           (setf (policy-targets policy) targets)
           (%finish-discovery policy))
          (t
           (push (cons "dispatch" (or reason "dispatch failed"))
                 (policy-parked policy))
           (%clean-consult policy)))))
```

(dispatch は decide 内の同期 LLM 呼び出し — %gen と同じ流儀。) discover 由来 stub targets が既にあれば dispatch はスキップ (stub fill が優先)。

- [ ] **Step 4: ランナー対応** — run-template-bench.lisp: `CLH_DISPATCH=1` で `:dispatch-fn (lambda (prompt) (funcall (make-judge-fn *provider* :system-prompt +dispatch-system-prompt+) prompt))` を渡す (dispatch-fn の契約は user-prompt→reply の 1 引数で十分。+dispatch-system-prompt+ は template-dispatch から export)。`CLH_SOURCE_FILES` に複数ファイルを渡せることを確認 (014 は `src/util.lisp,src/main.lisp`)。

- [ ] **Step 5: スイート全緑 + Commit** (`feat(agent): diagnosis dispatcher for the template dial`)

### Task 12: blind template ベンチ (n=4, 直列)

- [ ] **Step 1: sweep スクリプト作成** — scratchpad に `sweep-template.sh` (sweep-next.sh を土台に): 各 fixture で `CLH_DISPATCH=1`、`CLH_TARGETS_JSON` なし、`CLH_SOURCE_FILES` は fixture の `src/*.lisp` を列挙して渡す (ls から生成)。fixture 毎に endpoint 生存待ち (`curl $BASE/models`)。**絶対に直列**。

- [ ] **Step 2: 旧 000-011 + 新 012-017 (P5 完了後は 18; この時点では 000-015 の 16) を n=4 で sweep**

P4 時点では 000-015。1 sweep ≈ 16 fixtures × 1-3 LLM call。4 回連続実行し、結果 TSV を保存。

**判定 (spec §7.3)**: 旧 12 平均 ≥ 10/12 (既定設定、003 は分母に含む)、012-015 は 4/4 近傍、body 領域回帰ゼロ。未達なら敗因をイベントログで分類し、(a) プロンプト/検証の修正 (TDD) → 再 sweep、(b) 構造的な場合は結果を正直に記録して次フェーズへ (spec の成功基準は P5 完了時の最終判定)。

- [ ] **Step 3: results doc へ追記 + Commit** (`bench: blind template dial first integrated measurement`)

---

# P5: insert-definition + authoring 連携

### Task 13: fixtures 016-new-function / 017-new-method

- [ ] **Step 1: 016** (system `new-function`) — `src/main.lisp`:

```lisp
(defpackage #:new-function/src/main
  (:nicknames #:new-function)
  (:use #:cl)
  (:export #:total #:average))

(in-package #:new-function/src/main)

(defun total (numbers)
  "Return the sum of NUMBERS."
  (reduce #'+ numbers :initial-value 0))

;; NOTE: average is exported but never defined — the suite needs it.
```

test: `(deftest average-of-list (ok (= 2 (new-function:average '(1 2 3)))))` → undefined-function AVERAGE で赤。issue: "The tests call new-function:average but it is not defined. Add the missing definition."

- [ ] **Step 2: 017** (system `new-method`) — `src/main.lisp`:

```lisp
(defpackage #:new-method/src/main
  (:nicknames #:new-method)
  (:use #:cl)
  (:export #:rect #:circle #:area))

(in-package #:new-method/src/main)

(defclass circle ()
  ((radius :initarg :radius :reader radius)))

(defclass rect ()
  ((w :initarg :w :reader rect-w)
   (h :initarg :h :reader rect-h)))

(defgeneric area (shape)
  (:documentation "Return SHAPE's area as a number."))

(defmethod area ((shape circle))
  (* pi (radius shape) (radius shape)))
```

test: `(deftest rect-area (ok (= 12 (new-method:area (make-instance 'new-method:rect :w 3 :h 4)))))` → no-applicable-method で赤。issue: "area has no method for rect; add the missing defmethod using rect-w and rect-h."

- [ ] **Step 3: 赤検証 + Commit** (Task 6 Step 3 と同形)

### Task 14: template-insert.lisp

**Files:**
- Create: `src/agent/template-insert.lisp` / `tests/agent/template-insert-test.lisp`
- Modify: `cl-harness.asd`, `src/agent/template-dispatch.lisp` (insert 検証は実装済み — 有効化テスト)

- [ ] **Step 1: 失敗するテスト** — 要点:

```lisp
(defun %insert-target ()
  (make-edit-target :kind :insert-definition :symbol "AVERAGE"
                    :file "src/main.lisp" :form-type "defun"))

(deftest insert-extract-accepts-full-definition
  (let ((raw "(defun average (numbers)
  (/ (reduce #'+ numbers) (length numbers)))"))
    (multiple-value-bind (candidate reason)
        (template-extract (find-template :insert-definition) raw
                          (%insert-target))
      (declare (ignore reason))
      (ok (equal raw candidate)))))

(deftest insert-extract-rejects-wrong-name
  (multiple-value-bind (candidate reason feedback)
      (template-extract (find-template :insert-definition)
                        "(defun mean (xs) (/ (reduce #'+ xs) (length xs)))"
                        (%insert-target))
    (declare (ignore reason))
    (ok (null candidate))
    (ok (search "average" (string-downcase feedback)))))

(deftest insert-extract-rejects-degenerate
  (multiple-value-bind (candidate)
      (template-extract (find-template :insert-definition)
                        "(defun average (n) nil)"
                        (%insert-target))
    (ok (null candidate))))

(deftest insert-extract-rejects-non-definition
  (multiple-value-bind (candidate)
      (template-extract (find-template :insert-definition)
                        "(/ (reduce #'+ xs) (length xs))"
                        (%insert-target))
    (ok (null candidate))))

(deftest insert-decision-anchors-after-last-form
  (let ((file-text "(in-package :x)

(defun total (numbers)
  (reduce #'+ numbers :initial-value 0))"))
    (multiple-value-bind (decision feedback)
        (template-edit-decision (find-template :insert-definition)
                                (%insert-target)
                                "(defun average (xs) (/ (total xs) (length xs)))"
                                :file-text file-text)
      (ok (null feedback))
      (let ((args (cl-harness/src/agent/kernel:decision-arguments decision)))
        (ok (equal "insert_after" (gethash "operation" args)))
        (ok (equal "total" (gethash "form_name" args)))
        (ok (equal "defun" (gethash "form_type" args)))))))

(deftest insert-decision-fails-closed-on-empty-file
  (multiple-value-bind (decision feedback)
      (template-edit-decision (find-template :insert-definition)
                              (%insert-target)
                              "(defun average (xs) xs)"
                              :file-text "")
    (ok (null decision))
    (ok (stringp feedback))))
```

- [ ] **Step 2: 実装** — 骨子:

```lisp
(defparameter +insert-system-prompt+
  "You are a Common Lisp definition oracle. The failing tests need a
definition that does not exist yet. Reply with ONLY the complete new
definition as one s-expression — (defun ...) / (defmethod ...) /
(defclass ...) — no markdown, no prose. Use only the package's
existing functions, classes and accessors shown in the source.")
```

- extract: strip → read-body-forms → 1 form・definition-form-p・`(second form)` 名が target-symbol と string-equal・(defun/defmethod は) extract-definition-body が非 degenerate。candidate = strip 済み生テキスト。
- edit-decision: file-text の read-spans から **definition-form-p を満たす最後の span** をアンカーに選ぶ (in-package や defparameter を form_type にしない。定義フォームが 1 つも無ければ fail-closed で feedback)。anchor: form_type = 演算子 downcase, form_name = `(second form)` 名 (defmethod anchor なら specializer 付き head を discover-targets の head-text と同じ方式で構築 — 共通化できるなら protocol へ関数を移す)。decision:

```lisp
(make-decision
 :kind :act :tool "lisp-edit-form"
 :arguments (alexandria:plist-hash-table
             (list "file_path" (target-file target)
                   "form_type" anchor-form-type
                   "form_name" anchor-form-name
                   "operation" "insert_after"
                   "content" candidate)
             :test #'equal)
 :reason (format nil "template-fix(insert): ~A" (target-symbol target)))
```

- prompt: source 全文 (payload :original-form-text = **ファイル全文**。insert は form でなくファイルが文脈) + failed-tests + goal/contract。%snapshot の payload 埋めは kind=insert ならファイル全文を入れる。
- resolved-p = default。register :insert-definition (+ alias :insert)。

- [ ] **Step 3: 016/017 実走 (注入)** → DONE 確認。017 の anchor が defmethod (area circle) になること・重複定義にならないことをイベントログと sandbox の最終ファイルで目視確認。

- [ ] **Step 4: blind (dispatch) でも 016/017 を各 1 本実走** → dispatch が insert-definition を選ぶことを確認。

- [ ] **Step 5: スイート全緑 + Commit** (`feat(agent): insert-definition template`)

### Task 15: 最終統合ベンチ + authoring 連携 e2e + ドキュメント

- [ ] **Step 1: blind template sweep 000-017 (18 fixtures) × n=4、直列** — Task 12 のスクリプトの fixture リストを更新して実行。spec §7.3 の 4 基準で判定し、per-fixture 表 + 失敗分類を results doc に記録。

- [ ] **Step 2: authoring 連携 e2e (1 本、LLM 直列)** — `tools/run-tdd.lisp` を読み、その :fix-policy を dispatch 有効の template-fix-policy に差し替えた variant ランナー `tools/run-tdd-template.lisp` を作成 (run-tdd.lisp をコピーし policy 構築部のみ変更)。goal 例: "Add and test a clamp function (clamp x lo hi)" を空の scratch プロジェクト (016 fixture のコピーでよい) に対して実行 → authoring がテストを書き、dispatch が insert-definition を選び、green で DONE することを確認。結果を results doc に記録。

- [ ] **Step 3: ドキュメント更新**
  - `next/README.md` / `README.md`: template dial の語彙 (4種) と dispatch、blind template の測定値を追記。
  - spec (2026-07-17-template-fix-vocabulary-design.md) に「実装完了・結果へのポインタ」の 1 行を追記。
  - `docs/improvement-backlog.md`: sweep で見つかった未解決 failure mode を追記。

- [ ] **Step 4: 最終検証**
  - run-tests 両スイート全緑 (cl-harness/tests + cl-harness-next/tests)。
  - `(asdf:compile-system :cl-harness :force t)` 警告なし (再定義通知は除く)。
  - `mallet src/agent/*.lisp tests/agent/*.lisp tools/*.lisp` 警告ゼロ。

- [ ] **Step 5: Commit** (`docs+bench: template vocabulary final measurement and docs`)

---

## 実行順序と依存

Task 1→2→3→4→5 (P1) → 6→7→8 (P2) → 9→10 (P3) → 11→12 (P4) → 13→14→15 (P5)。厳密にこの順。fixture 作成 (6,9,13) はコード実装と独立だが、実走検証タスクは直前のテンプレート実装に依存する。

## LLM 実走の共通注意

- 実走は **1 本ずつ** (直列)。sweep スクリプトも fixture ループ内で直列。
- endpoint 死活: `curl -s --max-time 5 $CL_HARNESS_LLM_BASE_URL/models | grep -q '"id"'` を実走前に確認。落ちていたら ~15 分待って再確認。
- Claude 側の rate limit に達した場合は **07:10 (JST) まで待機して再開**。
- イベントログ (ランナーが表示する jsonl) が一次証拠。失敗解析は必ずログから。
