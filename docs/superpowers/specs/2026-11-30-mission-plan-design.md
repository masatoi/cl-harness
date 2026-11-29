# Phase 3b develop 相当 — mission の計画(ステップの列)と TDD のステップ design

日付: 2026-11-30
状態: 3b-1(計画の実行と TDD のステップ)を実装。3b-2(計画を書く planner)は後続。
上位文書: `2026-11-29-practical-readiness-roadmap-design.md` Phase 3 の関門 2。

> develop 相当: goal → 計画 → サブ mission(各ステップは authoring-policy の TDD)を Phase 4 の mission spec の列として表現する。

## 0. 目的

legacy の `develop` は 1 つの goal から spec、計画、ステップの実行までを 1 つの処理で行う。next では次の 2 つに分ける。

- **計画:** mission spec の列。人が書いてもよく、3b-2 では planner(LLM)が書く。
- **実行:** 計画のステップを、1 本のブランチの上で順に走らせる。

各ステップは、Phase 4 の mission spec(入口)、証拠つき報告(出口)、引き継ぎ資料をそのまま使う。新しく作るのは、ステップの間のつなぎだけである。

## 1. mission spec の `kind`

| フィールド | 必須 | 意味 | 既定 |
|---|---|---|---|
| `kind` | | `"fix"`: 失敗テストを緑にする(guided)。`"tdd"`: テストを書いてから実装する(authoring-policy の `:tdd`) | `"fix"` |
| `source_file` | tdd では ○ | 実装するファイル(project からの相対) | — |
| `test_file` | tdd では ○ | テストを書くファイル(相対) | — |
| `test_package` | tdd では ○ | テストファイルのパッケージ | — |

### tdd のステップの組み立て

- **dial:** `authoring-policy :mode :tdd`。
- **著者:** `make-judge-fn` に `+test-author-system-prompt+` を付けたもの。
- **審査:** review-oracle(`:tests-review`、strict)。
- **内側の fix dial:** guided。fix のステップと同じ view と probe を使う。
- **テストの保護:**
  - 著者の段階はテストファイルに書き込む。そのため `protected` のうち、テストファイルを含む項目は外す。
  - fix の段階では、guided 自身の veto がテストファイルを守る。authoring の設計 §3.2 の「段階の分離」による凍結である。
- **I3:** 完了は、guided の clean gate(と受入)が緑になることで判定する。fix のステップと同じ。

## 2. 計画のファイル

```json
{
  "id": "lru-cache",
  "goal": "Add an LRU cache with eviction statistics.",
  "project": "/home/me/src/my-app",
  "system": "my-app", "test_system": "my-app/tests",
  "protected": ["tests/"],
  "budget": {"actions": 80, "minutes": 30, "usd": 10},
  "steps": [
    {"id": "cache-put-get", "kind": "tdd", "goal": "...",
     "source_file": "src/cache.lisp", "test_file": "tests/cache-test.lisp",
     "test_package": "my-app/tests/cache-test"},
    {"id": "evict-oldest", "goal": "...",
     "acceptance": {"tests": ["my-app/tests/cache-test::evicts-the-oldest-entry"]}}
  ]
}
```

- **共有の欄:** `project`、`system`、`test_system`、`protected`、`keep_api`、`budget`。
  - 各ステップに引き継がれる。ステップに同じ欄があれば、ステップのほうが勝つ。
  - 引き継いだ表を `parse-mission-spec` に通すので、検証は 1 つの mission と同じになる。
- **ステップ:**
  - `id` は計画の中で一意。
  - `budget` はステップごとの上限になる。
- **計画の欄:**
  - `goal` は計画全体の目的で、報告に使う。
  - 未知のキーはエラーにする。

## 3. 実行(`run-mission-plan`)

1. **予算の確認:** 全ステップの予算を、始める前に確かめる(`check-mission-budget`)。
2. **作業ツリー:** 計画に 1 つ、git worktree を作る。ブランチは `cl-harness/<plan-id>-<stamp>`。project の作業ツリーには書かない(I4)。
3. **各ステップの実行:**
   - 同じ worktree で、順に mission として走らせる。前のステップの変更の上に、次のステップが乗る。
   - 置き場は `<plan-dir>/<step-id>/`。event log と報告はステップごとに分かれる。
   - ステップが終わるたびに `cl-harness: <plan-id>/<step-id> [status]` で commit する。
4. **止める条件:** 完了しなかったステップで止める。後のステップは「走らせていない」と報告する。そのステップの報告が引き継ぎ資料になる。
5. **計画の報告:** `plan.json` と `plan.md`。ステップごとに次を書く。
   - id、kind、結果、理由
   - commit
   - 費用
   - 報告のパス

## 4. CLI

- `tools/mission-run.lisp` は、JSON に `steps` があれば計画として、無ければ 1 つの mission として走らせる。
- 終了コード:
  - 0: 全ステップが完了
  - 1: 途中で止まった
  - 2: spec か準備の誤り

## 5. 3b-2(後続)

- **planner:** goal と project の目録から、この形の計画を書く。
- **計画の審査:** review-oracle を使う。
- **計測:** エンドポイントが空いてから行う。legacy の `develop` の bench と比べる。
