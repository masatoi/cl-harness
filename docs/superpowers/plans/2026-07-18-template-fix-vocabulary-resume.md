# template-fix 語彙拡張 — 再開ハンドオフ (2026-07-18)

前セッションは plan `2026-07-17-template-fix-vocabulary.md` の Task 1〜11 を
subagent-driven（実装 → spec レビュー → 品質レビュー、指摘は同一エージェントで
修正 → 再レビュー）で完了した。本書は **Task 12 から再開するための自己完結
ハンドオフ**。plan 本体・spec と併読すること。

- Plan: `docs/superpowers/plans/2026-07-17-template-fix-vocabulary.md`
- Spec: `docs/superpowers/specs/2026-07-17-template-fix-vocabulary-design.md`
- Results doc（追記先）: `docs/benchmarks/results-2026-07-17-template-vocabulary.md`

## 1. 現在の状態

- HEAD `4bc6f76`（main、tree clean）。スイート **cl-harness/tests 838/0**・
  **cl-harness-next/tests 84/0**、`compile-system :force` 両系クリーン、mallet ゼロ。
- 完了フェーズ: P1（プロトコル抽出+snapshot 復元+ランナー、000 実走 DONE）、
  P2（head テンプレート、012/013 実走 DONE、各 LLM 1 コール）、
  P3（clause テンプレート、014/015 実走 DONE。014 は load-error baseline 経路を e2e 通過）、
  Task 11（診断ディスパッチ+policy 統合+ランナー dispatch モード。レビュー必須3件
  =nickname 正規化 / specializer form_name の span 照合 / form_type 誤りガイド、修正済み）。
- 新規モジュール: `src/agent/template-{protocol,body,head,clause,dispatch}.lisp`
  （テストは `tests/agent/` にミラー）。ランナー `tools/run-template-bench.lisp`
  （モード優先: CLH_TARGETS_JSON > CLH_DISPATCH=1 > CLH_DISCOVER=1、いずれも無ければ
  usage + exit 2。`;;; mode :` / `;;; template-bench log: <jsonl>` / `;;; status :` /
  `;;; reason :` を印字、DONE で exit 0）。
- 新 fixture: 012-rename-function / 013-method-specializer（head 用）、
  014-missing-import-src / 015-missing-export（clause 用）。すべて赤検証・修正可能性検証済み。

## 2. 残タスク

### Task 12: blind template ベンチ n=4（000-015、dispatch モード、逐次）

前セッションで dispatch 直前まで到達（未実行）。手順:

1. sweep スクリプトを scratchpad に作成（下の雛形）。**実行前に 000 を dispatch モードで
   1 本スモーク**し、失敗したら 64 走を焼かずにイベントログで診断・停止。
2. `ls -d benchmarks/0*/` の 16 fixture を **前半8/後半8 に分けて**（Bash 10分制限対策、
   同一 TAG で TSV に追記）run1..run4 の 4 sweep を**厳密に逐次**実行。
3. 集計: per-fixture DONE/4 表 + per-run 合計。never-DONE/flaky はイベントログ
   （.out に jsonl パスが出る）で敗因を1行分類。
4. Results doc に「P4 — blind template dial, first integrated measurement (n=4)」を追記
   （比較行: guided blind 7.75 / legacy 11-12 / scripted+hint 11）。P3 節の日付
   「(2026-07-18)」→ 2026-07-17 に修正（既知 nit）。
   コミット: `bench: blind template dial first integrated measurement (n=4)`。

判定基準（spec §7.3）: 旧12平均 ≥10/12（003 は分母に含む）、body 領域
（000/001/002/005-011）回帰ゼロ、012-015 は per-fixture 報告。

**設計上の期待値（誤帰属しないこと）**:
- **003 → 0/4 期待**: バグはテスト scaffold。dispatch はテストファイルを既定除外し、
  `:allow-test-targets` の配管（policy initarg / runner env）は未実装。
- **013 → 0/4 期待**: cat メソッドの body "Woof" が degenerate → stub discovery が
  :body ターゲットとして先取りし dispatcher は呼ばれない。body fill では dog テストは
  直らず park。dial 順序の既知制約であり dispatcher の欠陥ではない。
  （改善レバー候補: 「発見ターゲット全滅後に dispatch へフォールバック」。実装するかは
  Task 15 の基準判定を見てから決める。）

sweep 雛形（TAG と fixture 列を引数に、TSV へ追記）:

```bash
#!/usr/bin/env bash
# sweep-template.sh <run-tag> <fixture-id>...
set -u
TAG="$1"; shift
REPO=/home/wiz/.roswell/local-projects/cl-harness
SCRATCH="$(cd "$(dirname "$0")" && pwd)"
OUT="$SCRATCH/results-template-$TAG.tsv"
LOGDIR="$SCRATCH/template-$TAG-logs"; mkdir -p "$LOGDIR"
export CL_HARNESS_LLM_BASE_URL=http://192.168.0.17:8000/v1 \
       CL_HARNESS_LLM_API_KEY=dummy \
       CL_HARNESS_LLM_MODEL=nvidia/Qwen3.6-35B-A3B-NVFP4
wait_for_llm() { for i in $(seq 1 60); do curl -s --max-time 5 "$CL_HARNESS_LLM_BASE_URL/models" | grep -q '"id"' && return 0; sleep 60; done; return 1; }
for id in "$@"; do
  taskdir="$REPO/benchmarks/$id"
  wait_for_llm || { printf '%s\tLLM-DOWN\t-\n' "$id" >> "$OUT"; continue; }
  eval "$(python3 - "$taskdir/task.json" <<'PY'
import json, sys, shlex
t = json.load(open(sys.argv[1]))
print("SYSTEM=%s" % shlex.quote(t["system"]))
print("TESTSYS=%s" % shlex.quote(t["test-system"]))
print("ISSUE=%s" % shlex.quote(t["issue"]))
PY
)"
  sb="$SCRATCH/sandbox-template-$TAG/$id"; rm -rf "$sb"; mkdir -p "$(dirname "$sb")"
  cp -r "$taskdir/fixture" "$sb"
  srcs=$(cd "$sb" && ls src/*.lisp | sort | paste -sd, -)
  echo "=== $id start $(date +%H:%M:%S) ==="
  MCP_PROJECT_ROOT="$sb" CLH_SYSTEM="$SYSTEM" CLH_TEST_SYSTEM="$TESTSYS" CLH_GOAL="$ISSUE" \
  CLH_DISPATCH=1 CLH_SOURCE_FILES="$srcs" \
  timeout 900 ros run --load "$REPO/tools/run-template-bench.lisp" > "$LOGDIR/$id.out" 2>&1
  rc=$?
  status=$(grep -oP ';;; status : \K\S+' "$LOGDIR/$id.out" | tail -1)
  [ -z "$status" ] && status="RC=$rc"
  printf '%s\t%s\t%s\n' "$id" "$status" "$rc" >> "$OUT"
  echo "=== $id -> $status (rc=$rc) ==="
done
echo "sweep done: $OUT"; cat "$OUT"
```

### Task 13: fixtures 016-new-function / 017-new-method（insert 用）

plan の Task 13 どおり（ファイル全文が plan にある）。ポイント: 016 は `average` を
**export しつつ未定義**にして「undefined-function AVERAGE を名指す失敗エントリ」の
クリーンな赤にする（load は緑）。017 は defgeneric area + circle メソッド + rect クラス
定義済みで rect メソッド欠落 → no-applicable-method の赤。クリーンイメージで
「ロード可能かつ赤」+ /tmp コピーでの修正可能性（定義追加→緑）を検証してからコミット。

### Task 14: template-insert.lisp + dispatch 解禁 + 016/017 実走

plan の Task 14 + 以下の申し送りを反映:

- **dispatch の insert 解禁**: `src/agent/template-dispatch.lisp` に TODO コメントが
  **3箇所**ある（`+dispatch-system-prompt+` の kind 列挙 / `parse-dispatch-reply` の
  unknown-kind feedback / `validate-dispatch-targets` の insert 拒否分岐）。Task 14 で
  すべて lift し、insert の検証規則（symbol が全ソースで未定義）を有効化する。
- insert の edit-decision: アンカーは「definition-form-p を満たす**最後の** top-level
  span」（in-package や defparameter を form_type にしない。定義ゼロなら fail-closed）。
  defmethod アンカーの form_name は `definition-head-text` で specializer 込みに。
- extract: 完全な新定義1フォーム、演算子名が target-symbol と string-equal、
  degenerate 拒否、proper-list ガード（head の %headerp と同様の dotted 対策）。
- 実走: 016/017 を注入モードで DONE 確認 → blind（dispatch）でも各1本、dispatcher が
  insert-definition を選ぶことを確認。イベントログと最終ファイルで重複定義なしを目視。

### Task 15: 最終統合ベンチ + authoring 連携 e2e + docs

plan の Task 15 + 以下:

- blind template sweep を **000-017（18 fixture）× n=4** で再実行（Task 12 のスクリプトの
  fixture 列を拡張）。spec §7.3 の4基準で最終判定（(a) 新 fixture 012-017 平均 ≥5/6、
  (b) 旧12平均 ≥10/12・003 は既定設定で分母に含む、(c) body 回帰ゼロ、(d) 比較表更新）。
  基準未達の場合: 敗因分類 → 安価な修正（プロンプト/検証の TDD 修正）なら1巡だけ回す、
  構造的なら正直に記録（spec §9 のとおり）。003/013 の期待値も最終表に明記。
- authoring 連携 e2e: `tools/run-tdd.lisp` を読み、:fix-policy を dispatch 有効の
  template-fix-policy に差し替えた `tools/run-tdd-template.lisp` を作成して 1 本実走
  （goal 例 "Add and test a clamp function (clamp x lo hi)"）。結果を results doc に記録。
- docs: README.md / next/README.md に template 語彙（4種）+ dispatch と blind template の
  測定値を追記。spec に「実装完了・結果へのポインタ」1行追記。
  `docs/improvement-backlog.md` に未解決 failure mode を追記。
- 最終検証: 両スイート全緑・compile :force・mallet（src/agent + tests/agent + tools）。
- メモリ更新（`~/.claude/.../memory/next-fix-bench-scripted-qwen-baseline.md` に
  campaign 結果を追記）。

## 3. レビュー持ち越し事項（campaign 後に対応 / 判断）

Task 11 品質レビューの Important-can-wait / Minor（`src/agent/template-dispatch.lisp`）:
1. load エラー本文が dispatch prompt に届かない（failed_tests のみ参照。baseline
   run-tests のツールエラー本文を evidence にフォールバックさせる）。
2. 複数 target の all-or-nothing feedback に「完全な配列を再送せよ」の一文がない。
3. 却下した前回応答（raw reply）を retry prompt に echo しない（K 収束改善余地）。
4. yason の生 condition が feedback に漏れる（正規化推奨）。

その他の記録済み既知制限（対応不要 or backlog 済み）:
- `locate-clause`: コメント内の clause 形テキストに誤マッチしうる（backlog 済み、
  完全対策は sequential read）。複数 `:import-from` は先頭マッチ（v1）。
- `%await-edit` リトライは restore write 失敗時に自己修復しない（文書化済みトレードオフ）。
- head+defclass は validate を通るが必ず無駄死に（K 消費のみ、fail-safe）。
- テストの canned transport は lisp-edit-form の適用をモデル化していない
  （patch-form のみ。将来 body 修正後の refresh content を assert するなら要拡張）。
- `%result` テストヘルパが protocol-test / body-test に重複（3個目が出たら共有化）。
- 012/013 は 002/004 の in-model ミラー（ベンチ集計はカテゴリ完成として解釈）。

## 4. 運用ルール（前セッションで確立）

- **LLM**: `CL_HARNESS_LLM_BASE_URL=http://192.168.0.17:8000/v1` / KEY=dummy /
  `MODEL=nvidia/Qwen3.6-35B-A3B-NVFP4`。**実走は常に1プロセス**（並列で vLLM が落ちる、
  復旧 ~15分）。実走前に `curl -s $BASE/models` で生存確認。
- **Claude セッション上限**に達したら、リセット時刻（エラーメッセージに表示）まで待って
  同じ地点から再開する。
- Lisp 編集は cl-mcp ツール（lisp-edit-form は delete 対応 / lisp-patch-form /
  新規は fs-write-file + lisp-check-parens。コメントのみ plain Edit 可）。shell sed 禁止。
- run-tests の相対パス偽失敗（develop-benchmarks/... not found）= stale worker →
  `pool-kill-worker reset=true`。パッケージ再編後の reload NAME-CONFLICT も同様。
- 進め方: subagent-driven（実装 → spec レビュー → 品質レビュー。CHANGES REQUIRED は
  同一実装エージェントに修正させ再レビュー）。フェーズ毎コミット、メッセージ末尾に
  `Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>`。コミット前 mallet ゼロ。
- 前セッションの scratchpad（sweep 生成物・sandbox・過去 TSV）:
  `/tmp/claude-1000/-home-wiz--roswell-local-projects-cl-harness/098b4beb-1d7e-4cb6-9af4-3acec726d2f6/scratchpad`
  （tmpfs につき再起動で消える。必要物は本書と results doc に転記済み）。
