# Phase 2 — 実課題ベンチ(リポジトリ履歴由来) Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:executing-plans. 着手前にユーザー判断 U2(課題元)を確認すること。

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
作るまで見送る。

## 1. 課題生成器 `tools/tasks/mine-prs.sh` + `tools/tasks/build-task.lisp`

PR ごとに:
1. `gh pr view N --json mergeCommit,files,title,body,closingIssuesReferences`。
2. 参照状態 = merge コミット。開始状態 = merge コミットから、`tests/` 以外の変更ファイルを第 1 親の内容に戻したもの
   (追加ファイルは削除)。`tests/` の変更は残す = 受入テスト。
3. 受入テスト名 = PR が追加・変更した deftest(`clgrep-search` で差分の deftest を列挙)。
4. 課題文 = リンクされた issue の本文。無ければ PR タイトル + 本文の「問題の説明」部分(解法・差分の記述は除く)。
5. `benchmarks-real/<repo>-pr<N>/task.json`(system、test-system、受入テスト名、変更してよい範囲 =
   PR が触った src ファイル、課題文、開始/参照の sha)。ソースはスナップショットから展開する(リポジトリ内に
   コピーしない。サイズと著作権の両面で)。

## 2. 校正器(`tools/bench/calibrate.lisp` の拡張)

- 参照状態: 受入テスト緑、全テスト緑、(cl-spec なら)`cl-spec/specs` の契約 verified。
- 開始状態: 受入テストの少なくとも 1 件が赤、それ以外は参照と同じ結果。
- 決定性: 参照状態を 2 回実行して同じ結果。所要時間の上限(採点のタイムアウト)を校正。
- 失格: いずれかを満たさない PR は理由つきで除外し、件数を報告する。

## 3. 実行と採点

- 既存の `sweep.sh` / `run-fixture.lisp`(task.json の形式を共通化)。課題ごとに専用 sandbox、新しい cl-mcp。
- 採点は Phase 1.5 と同じ独立採点(受入テストと全テストを fixture 原本に戻したコピーで、新しい cl-mcp で)。
  cl-spec 課題では契約も(mission の seed と非公開 seed)。
- 停止理由は 10/23 §7 の分類(finished / time_limit / agent_error / tool_setup_error /
  infrastructure_error)を metadata に追加。

## 4. 測るもの

- dial(legacy / guided / scripted+hint / template)× 課題、n≥2 で予備、律速が見えたら n≥4。
- 主指標: 予算内完遂率、一完遂あたりの時間と LLM 呼び出し。
- 律速の分類(event log から自動集計): 局所化(正しいファイル・フォームに到達したか)、tool-call 構築
  (拒否・不正引数の率)、検証の呼び出し(誤スコープ・誤システム)、停止判断(緑の後の空回り)、
  予算切れ、環境(ロード失敗・タイムアウト)。
- チェックポイント: 分類の上位 2 層に対する施策を Phase 3〜6 から選ぶ。
