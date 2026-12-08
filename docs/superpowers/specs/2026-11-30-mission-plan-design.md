# Phase 3b develop 相当 — mission の計画(ステップの列)と TDD のステップ design

日付: 2026-11-30
状態: 3b-1(計画の実行と TDD のステップ)を実装。3b-2(計画を書く planner)は §5 で実装、計測は後続。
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
  - 著者の段階はテストファイルに書き込む。そのため、保護から外すのはそのテストファイルだけにする。同じディレクトリのほかのファイル(前のステップの受入テストなど)は、patch ツールのガードが守ったままである。
  - sandbox では、そのディレクトリを丸ごとは読み取り専用にできない。始めにあるほかのファイルを一つずつ読み取り専用でマウントする。後からコンテナの中のコードが作ったファイルは守られない(sandbox の設計 §3)。
  - fix の段階では、guided 自身の veto がテストファイルを守る。authoring の設計 §3.2 の「段階の分離」による凍結である。
- **I3:** 完了は、guided の clean gate(と受入)が緑になることで判定する。fix のステップと同じ。
- **受入テスト:** tdd のステップには `acceptance.tests` を書けない。著者のテストは harness が名前を決める 1 つの deftest になるので、名指しできるテストがない(書くと spec の誤り)。契約(`acceptance.contracts`)と `keep_api` は fix と同じく使える。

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

## 5. 3b-2: 計画を書く planner

**状態:** 実装済み(2026-11-30)。テストは返答を決めておいたモデルで行った。CLI は、決めておいた返答(`CLH_PLAN_DRY_RUN`)で、head から計画のファイルまでを確かめた。その計画のファイルは `tools/mission-run.lisp` が受け付けた。ただし dry run の CLI は、tdd のステップをモデルなしでは走らせない(テストの作成と審査がモデルの呼び出しである)。計測はエンドポイントが空いてからにする。

### 5.1 何をするか

- **入力:** goal と、project の目録(`project-inventory`)。
- **出力:** §2 の形の計画(`plan-mission`、`src/agent/mission-planner.lisp`)。
- **人の確認:** 計画はファイルに書いて人が確かめ、それから `tools/mission-run.lisp` で走らせる。
  - planner が計画を書き(`tools/mission-plan.lisp`)、人が読む。直してもよい。
  - 計画を書いてすぐに走らせることはしない。

### 5.2 モデルに書かせるものと、書かせないもの

- **書かせる:** ステップの列。各ステップは次の欄を持つ。
  - `id`
  - `goal`(1 段落で、それだけで分かる文)
  - `kind`(`tdd`、または既存の赤いテストを直す `fix`)
  - `source_file` / `test_file` / `test_package`
- **書かせない:** 計画の `id`・`goal`・`project`・`system`・`test_system`・`budget`・`isolation`。呼ぶ側が決める。
  - モデルの返事にこれらがあっても捨てる。
  - ステップの欄も、上の欄の他は捨てる。`scope` や `protected` を、モデルが緩められないようにするためである。
- **計画を書けないとき:** goal が曖昧か大きすぎるなら、モデルは `{"gap": "…"}` を返す。planner は `planner-gap` を signal し、作り直さない。

### 5.3 目録(`project-inventory`)

- `git ls-files` の `.asd` と `.lisp` を並べる。
- 各ファイルには、最初の `defpackage` の名前と、export する記号(先頭の 12 個)を添える。
- 読むのはホストの project の木で、mission の前の、利用者自身のコードである。
  - 読み込みには reader を使う(`*read-eval*` は nil、使い捨てのパッケージの中で読む)。
  - 読めないファイルは、名前だけを載せる。
- 上限は 80 ファイル。それを越えたぶんは件数だけを書く。

### 5.4 検証と作り直し

- **検証:** モデルの返事に、呼ぶ側の欄を足して `parse-mission-plan` に通す(§2 の検証をそのまま使う)。
- **作り直し:** 通らなければ、その誤り("step put-get: test_file is required" など)を返して、計画全体を書き直させる。
- **審査(任意):** `review-fn` を渡すと、通った計画を review-oracle(`:plan-review`、strict)が審査する。
  - 見るのは、goal を覆っているか、順番、ステップの大きさ、各 goal がそれだけで分かるか。
  - 却下の理由も、同じように返して書き直させる。
- **回数:** 作り直しと審査を合わせて、既定で 3 回まで。尽きたら `planner-failed` を、最後の理由とともに signal する。

### 5.5 計測(後で)

- エンドポイントが空いたら、計画を書かせて走らせる。
- 比べる相手は、legacy の `develop` の bench(同じ goal、同じ予算)。
