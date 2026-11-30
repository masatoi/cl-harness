# Phase 6 昇格 — 完了しなかった mission を、引き継ぎ資料つきで次のモデルへ design

日付: 2026-11-30
状態: 実装。テストは偽の provider と偽の MCP だけ(U3: 有料呼び出しはしない)。
上位文書: `2026-11-29-practical-readiness-roadmap-design.md` Phase 6。

> 昇格: 弱いモデルで DONE に届かなかった mission だけ、引き継ぎ資料つきで強いモデルに上げる
> (adaptive は dial を下げる。モデルを上げる軸を足す)。

## 0. 目的

- 安いモデル(ローカルの Qwen)で先に試す。届かなかった mission だけを、強いモデル(Claude)に回す。
- 1 回目の試行で分かったことを、2 回目の試行に渡す。中身は、止まった理由、怪しい箇所、試したこととその失敗、残った失敗、調べて分かったこと。

## 1. 形

- **指定:** `run-mission-spec spec :escalate-to (list provider ...)`。
  - 1 回目の試行は、いつもの provider(または step-fn)で走る。
  - DONE でなければ、次の provider で 2 回目を走らせる。DONE になるか、provider が尽きるまで続ける。
- **作業ツリー:**
  - 試行ごとに、元の HEAD から新しい worktree とブランチを作る。2 回目以降のブランチは `cl-harness/<id>-<stamp>-<k>`。
  - 前の試行の変更は、そのブランチに残る。次の試行には持ち越さない。弱いモデルの途中の編集が誤っていても、強いモデルを惑わせないためである。
- **goal:** 次の試行の goal は、元の goal に「前の試行」の節を足したもの(§2)。
- **予算:** すべての provider について、始める前に `check-mission-budget` で確かめる。料金の分かるモデルには `budget.usd` が要る。上限は試行ごとにかかる。
- **報告:**
  - 最後の試行の報告に `escalation` を足す。前の試行それぞれについて、モデル、結果、理由、ブランチ、費用を書く。
  - 各試行の報告は、それぞれの mission dir に残る。
- **返り値:** 最後の試行の (status report-path branch)。

## 2. 次の試行に渡す節

```
A previous attempt (model /models/Qwen3.8-27B-NVFP4) did not finish: budget (governor intervention: ...).
You start from the original code; its changes are on branch cl-harness/fix-a-20261130-120000.
- Suspects: src/cache.lisp:42 (defun evict ...) — run by 1/1 failing, 0/12 passing
- What it tried: src/cache.lisp (defun evict) replace — failed: ...
- Remaining failures: CACHE-TEST::EVICTS-THE-OLDEST-ENTRY: expected 1, got 3
- Findings: ...
```

- **出所:** 前の試行の報告の handoff 節。I2 を守り、event log から作る。
- **量:** 各項目は最大 5 件に抑え、1 行ずつ切り詰める。

## 3. CLI

- **指定:** `CL_HARNESS_ESCALATE_MODEL=<model>` で 1 段の昇格を足す。
- **provider:** `provider-from-environment` と同じ規則で作る。Claude なら `ANTHROPIC_API_KEY` を使う。

## 4. 不変条件

- **I3:** どの試行の DONE も、その試行の clean gate の緑を持つ。
- **I4:** 試行ごとに作業ツリーとブランチを分ける。project の作業ツリーには書かない。
- **U3:** 有料のモデルは、利用者が `CL_HARNESS_ESCALATE_MODEL` と `budget.usd` を与えたときだけ使う。

## 計画のステップの昇格(2026-11-30 追記)

`run-mission-plan :escalate-to`(CLI では計画にも `CL_HARNESS_ESCALATE_MODEL`)。

- **どこから始めるか:** ステップの試行は、元の HEAD ではなく、そのステップの前のコミットから始める。前のステップの成果の上でやり直すためである。
- **失敗した試行の扱い:**
  - 変更があれば、そのコミットを `<計画のブランチ>-<ステップ id>-<k>` のブランチに残す。
  - そのうえで、worktree を `reset --hard` と `clean -fdx` で、ステップの前に戻す。git は控えた gitdir で走らせる。
  - 変更がなければ、何も残さない。引き継ぎ資料には「it changed nothing」と書く。
- **次の試行:** goal に、前の試行の `%handoff-note` を添える。
  - 報告は `<plan-dir>/<ステップ id>-<k>/` に書く。
  - plan.md には「## Earlier attempts」の節を足す。
- **後続のステップ:** 最初の provider で続ける。昇格は、そのステップだけのものである。

