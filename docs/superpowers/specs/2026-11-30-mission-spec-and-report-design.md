# Phase 4 入口・出口の形式 — mission spec / 証拠つき報告 / 引き継ぎ資料 design

日付: 2026-11-30
状態: 設計。実装は §6 の順に進める。
上位文書: `2026-11-29-practical-readiness-roadmap-design.md` Phase 4(チェックポイントで Phase 3a の次)。

## 0. 目的

「実用」の定義(ロードマップ §0):

> 実プロジェクトで「どこを直すかわからない課題」を渡して放置でき、レビューできるブランチと証拠が返ってくること。
> 失敗しても作業ツリーを壊さず、何を試して何が残ったかを読めること。

Phase 4 はこの定義の「渡す」と「返ってくる」の形を決める。

- **入口:** mission spec(ファイル)
- **出口:** 証拠つき報告(JSON と Markdown)
- **失敗時:** 引き継ぎ資料

ブランチと作業ツリーの扱い(I4)は、CLI の Phase 3c で入口と出口をつなぐときに決める。隔離は Phase 5 で扱う。

既存の部品をそのまま使い、新しい真実の源は作らない。

- **mission の層:** `mission`(goal・受入条件・event log)と `run-mission`
- **world model の台帳:** verification / change / spec / localization の各台帳
- **event log:** `oracle_result` イベント

報告は、mission の event log を replay すれば作れる純関数にする(I2)。

## 1. mission spec(入口)

JSON ファイル。例:

```json
{
  "id": "cache-eviction",
  "goal": "The LRU cache evicts the newest entry instead of the oldest. ...",
  "project": "/home/me/src/my-app",
  "system": "my-app",
  "test_system": "my-app/tests",
  "acceptance": {
    "tests": ["my-app/tests/cache-test::evicts-the-oldest-entry"],
    "contracts": null
  },
  "scope": ["src/cache.lisp", "src/lru/**"],
  "protected": ["tests/", "specs/"],
  "keep_api": ["my-app"],
  "budget": {"actions": 80, "minutes": 30}
}
```

| フィールド | 必須 | 意味 | 既定 |
|---|---|---|---|
| `id` | ○ | mission の名前。ブランチ名とログのディレクトリ名に使うので、`[a-z0-9][a-z0-9-]*` に限る | — |
| `goal` | ○ | 課題文。issue の本文をそのまま入れてよい | — |
| `project` | ○ | プロジェクトのディレクトリ(絶対パス) | — |
| `system` / `test_system` | ○ | ASDF のシステム名 | — |
| `acceptance.tests` | | 緑になるべきテスト(`pkg::name`)。clean image での全テストに加えて、このテストを名指しで確認する。fix の mission だけに書ける。tdd の著者のテストは harness が名前を決める 1 つの deftest になり、名指しできるテストがないので、tdd では spec の誤りとして拒否する | なし(全テストの緑だけ) |
| `acceptance.contracts` | | cl-spec の契約受入(Phase 1.5): `spec_system`(必須)、`functions` / `properties`(どちらかは必須)、`seed`、`trials` | なし |
| `scope` | | 編集してよいパス(project からの相対 glob、`*` は 1 段、`**` は何段でも)。これ以外への patch ツールは action-space で拒否する | 全体(`protected` を除く) |
| `protected` | | 編集してはいけないディレクトリ(既存の protected-paths) | `["tests/"]` |
| `keep_api` | | 公開 API を保つパッケージ。最終ゲートで、export された記号とその lambda list を mission 開始時と比べる | なし |
| `budget.actions` / `budget.minutes` | | governor の action 上限と、壁時計の上限 | 80 / 30 |
| `kind` / `source_file` / `test_file` / `test_package` | tdd では後の 3 つが ○ | `fix`(既定)か `tdd`。tdd はテストを書いてから実装する(`2026-11-30-mission-plan-design.md` §1) | `fix` |
| `budget.usd` | 料金の分かるモデルでは ○ | model 呼び出しの費用の上限(USD)。料金の分からないモデルに付けると拒否する(`2026-11-30-cost-budget-design.md` §3) | なし |
| `isolation` | | cl-mcp を docker のサンドボックスで走らせるか(`2026-11-30-sandbox-design.md` §2.3)。`required` はサンドボックスでなければ止まる。`preferred` はイメージがなければホストで走り、理由を報告に書く。`none` はホストで走る | `preferred` |

- **読み込み:** `read-mission-spec`(パス)と `parse-mission-spec`(ハッシュ表)で `mission-spec` 構造体にする。
- **不正な spec:** `mission-spec-error` を出す。メッセージにはフィールド名を入れる。
- **未知のキー:** 綴り間違いを黙って通さないよう、エラーにする。

## 2. 強制

- **scope:**
  - `make-cl-mcp-environment :allowed-paths`(glob の列)を足す。
  - `%write-refusal` は、patch ツールの対象が `protected` の下にあるとき(既存)に加えて、どの glob にも一致しないときにも拒否する。
  - 拒否の理由文には scope を書く。そうすればモデルが範囲を知ることができる。
- **keep_api:**
  - mission 開始時(ベースライン後)に、ハーネスが `repl-eval` でスナップショットを取る。中身は、各パッケージの external symbol ごとに、種類(function / macro / generic / variable / class)と、関数なら lambda list。
  - 最終ゲート(clean image)で同じスナップショットを取って比べる `api-oracle` を、`with-acceptance` で clean gate に AND する。
  - 消えた記号、種類が変わった記号、lambda list が変わった記号を理由に書く。
  - 方式は Phase 1.5 の契約と同じで、定義を凍結して照合する。
- **ベースラインが取れないとき:** 最終ゲートは、ベースラインのない契約やパッケージで必ず不合格になる(fail-closed、`2026-11-29-cl-spec-oracle-design.md` §2.1)。そのため、開始時のスナップショットや契約の digest が取れないとき(system が読み込めない、digest が不完全、パッケージが見つからない)は、エージェントを走らせずに mission を `failed` で終える。理由(「the mission did not start: …」)を報告に書く。どのモデルでも変わらない理由なので、上位のモデルにも上げない。
- **budget:**
  - `actions` は governor の max-actions にする。
  - `minutes` は `run-mission` の壁時計の上限にする(新規)。超えたら park する。

## 3. 証拠つき報告(出口)

`build-mission-report`(event log のパス、spec、status、reason)は JSON にできるハッシュ表を返す。`render-mission-report` はそれを Markdown にする。どちらも event log から作れる。

```
{
  "mission": {"id", "goal_first_line", "status", "reason", "actions", "seconds"},
  "verification": {
    "clean_gate": {"pass", "reason"} | null,          // 最後の clean-verification の oracle_result
    "acceptance_tests": [{"name", "pass"}],            // acceptance.tests を clean image で
    "contracts": [{"name", "verified", "seed"}],       // spec-ledger
    "api": {"pass", "changes": [...]} | null
  },
  "gaps": ["acceptance test X was not run in a clean image", ...],
  "changes": [{"file", "form", "operation", "ok"}],    // change-ledger の patch
  "handoff": { ... } | null                            // §4、DONE 以外
}
```

**検証の穴(gaps):** 求められたのに実行されなかった検証を、そのまま書く。

- clean gate が一度も走っていない。
- 受入テストが clean image で走っていない。
- 契約が検証されていない(`verification_gaps` は cl-spec の語彙を使う)。
- API の比較をしていない。

偽の完了(I3)を報告の上でも隠さないためのもの。

**Markdown:** 1 画面で判断できる順に並べる。

1. 結果
2. 検証
3. 穴
4. 変更
5. 引き継ぎ

## 4. 引き継ぎ資料(DONE 以外)

失敗した run にも「問題が絞れた」という価値を残す(ロードマップ Phase 4)。

- **怪しい箇所:** localization ledger の Suspects(Phase 3a)と、足りない名前の参照先。
- **試したこと:** change ledger の patch を新しい順に並べる。成否と、失敗の理由を付ける。
- **残っている失敗:** active failures の名前と理由。
- **最後に緑だった状態:** 全テストが緑になった最後の seq。無ければ「なし」。
- **調べて分かったこと:** exploration ledger の findings。
- **止まった理由:** governor の介入、散文の返答、予算など。`analyze.py endings` と同じ分類を使う。

## 5. 不変条件

- **I2:** 報告は event log の replay から作る。報告が新しい真実の源にならない。
- **I3:** DONE は clean gate の緑を持つ。報告は clean gate の結果を自分で読み直す。mission の status を信じない。
- **I4:** Phase 3c で作業ツリーを使うときは、spec の `project` を直接書き換えない。

## 6. 実装の順

1. `mission-spec.lisp`: 読み込み、検証、既定値。
2. `mission-report.lisp`: `build-mission-report` と `render-mission-report`。§3 の検証の穴と §4 の引き継ぎ資料を含む。
3. environment の `:allowed-paths`(scope)。
4. `run-mission` の壁時計の上限。
5. `api-oracle`(keep_api)。
6. Phase 3c: `cl-harness mission run <spec>`。git worktree と mission ブランチに書き、報告を出す。

各段に単体テストを付ける。2 は bench の既存の run(P2c)の event log でも試す。
