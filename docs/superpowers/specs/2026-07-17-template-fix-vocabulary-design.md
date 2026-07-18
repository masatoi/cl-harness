# template-fix 語彙拡張 + 診断ディスパッチ 設計 (2026-07-17)

## 1. 背景と目的

template-fix（`src/agent/template-policy.lisp`）は「1つの既存定義フォームの
body 差し替え」だけを守備範囲とする最小 agency ダイヤルであり、弱モデル
（ローカル Qwen3.6）でも in-domain 9/9 と最も堅いことが実証済みである
（docs/benchmarks/results-2026-07-12-legacy-vs-next-head-to-head.md ほか）。
キャンペーンの到達結論は「弱モデルの推論は十分、律速は tool-call 構築と
完了認識であり、両方をハーネスが肩代わりした層ほど成功率が高い」。

本設計はこの設計則を「穴の形の語彙」に一般化する。すなわち template-fix の
バリエーション（head / defpackage-clause / insert-definition）を増やし、
既知の out-of-model ケース（002 rename・004 specializer・003 import）と
「新規コード追加」を、tool-arg 露出ゼロのまま可能にする。

## 2. 決定事項（ブレインストーミング Q&A）

| 論点 | 決定 |
|---|---|
| 拡張の方向 | 修正の穴を塞ぐ + 新規コード追加の**両方を段階的に** |
| 利用文脈 | **ベンチ駆動**。まず benchmarks/ に新 fixture を足し測定基準とする。実利用はその後 |
| テンプレート選択の主体 | **診断 LLM**（1 回・構造化出力）。以降は決定論的 FSM |
| 新規追加の境界 | **既存ファイル内のみ**（:export 追加は含む。新ファイル・新システムは作らない） |
| 対象モデル | 引き続き弱モデル（Qwen3.6-35B, vLLM ローカル）を一級市民とする |
| アプローチ | 案A: **テンプレート・レジストリ + 診断ディスパッチ**（個別ポリシー増設・guided locate 強化は不採用） |

## 3. スコープ / 非スコープ

**スコープ**: edit-template プロトコル、テンプレート4種（body/head/
defpackage-clause/insert-definition）、診断ディスパッチ、新 fixture 6 件、
ベンチプロトコルと成功基準、authoring 連携 e2e（P5）。

**非スコープ**: 新ファイル/新システム作成、複数ファイル連鎖リファクタ、
guided/adaptive ダイヤルの変更、L5 自動テンプレート生成（将来接続点として
のみ言及）、legacy 側の変更。

## 4. アーキテクチャ

不変（実証済みの骨格）:

- FSM: baseline load+test → 生成 → 編集 → reload → **正の証拠**による
  per-target done 判定 → 必須 clean gate。
- ハーネスが tool-call 構築と完了認識を所有。LLM の出力は「穴の中身」のみ。
- 検証経路は load-system + run-tests のまま。

新規は直交する2軸:

```
                 ┌─ 診断ディスパッチ（LLM 1回）──────┐
  failing tests ─┤ 「どの穴か」= テンプレート種別 +   ├─→ edit-target 列
  + ソース       └─ ファイル + フォーム名 + 契約      ┘        │
                                                               ▼
                 ┌─ edit-template プロトコル（CLOS）────────────────┐
                 │ 種別ごとに generic 4点のみ実装:                  │
                 │  prompt 構築 / 応答の抽出・検証 /                │
                 │  ツールコール構築 / done 証拠の述語              │
                 ├──────────────────────────────────────────────────┤
                 │ body(現行) / head / defpackage-clause /          │
                 │ insert-definition(新規追加系, P5)                │
                 └──────────────────────────────────────────────────┘
                                  │
                                  ▼
                  既存 FSM がプロトコル経由で駆動（1系統のまま）
```

## 5. コンポーネント

### 5.1 モジュール構成（`src/agent/`、テストは `tests/agent/` にミラー）

| ファイル | 役割 |
|---|---|
| `template-protocol.lisp` | `edit-target` 一般化 + `edit-template` プロトコル |
| `template-body.lisp` | 現行 body 差し替えのプロトコル実装（template-policy.lisp から抽出） |
| `template-head.lisp` | head テンプレート |
| `template-clause.lisp` | defpackage-clause テンプレート |
| `template-insert.lisp` | insert-definition テンプレート |
| `template-dispatch.lisp` | 診断ディスパッチ（LLM 1回 → 検証済み edit-target 列） |
| `template-policy.lisp` | FSM は現状維持。生成/編集/判定をプロトコル呼び出しに置換 |

### 5.2 edit-target の一般化

現行 `fix-target`（symbol / file / form-type / form-name / head / contract /
original-body）を共通部とし、テンプレート種別 + 種別固有ペイロード
（insert のアンカー等）を追加する。**park 時の復元は全種別統一**で
「編集前ファイル全文スナップショット → fs-write-file 復元」に変更する
（original-body 復元は body 専用で insert に一般化できない）。

### 5.3 edit-template プロトコル（generic 4点）

1. `template-prompt (kind target)` → system/user プロンプト（種別ごとの
   oracle 口調。現行 method-body oracle の流儀）。
2. `template-extract (kind raw target)` → 検証済み編集内容 or
   `(values nil reason)`。reason は再サンプル時に LLM へフィードバック
   （現行 %gen の ≤K 再サンプルループを流用）。
3. `template-edit-decision (kind target content)` → lisp-edit-form /
   lisp-patch-form の :act 決定。**ハーネスが引数を全構築**。
4. `template-resolved-p (kind target run-tests-result baseline)` →
   正の証拠述語（現行 %form-resolved-p / %overload-resolved-p は body
   実装へ移す）。

### 5.4 各テンプレートの契約

| 種別 | LLM に見せる | LLM が出す | 抽出検証 | ツールコール | done 証拠 |
|---|---|---|---|---|---|
| body | head + contract + class 文脈 | body の s 式のみ | read 可能・非 degenerate | edit-form replace（head 再ラップ） | 対象 symbol の失敗が正の証拠で消える |
| head | 現行定義全文 + 失敗テスト抜粋 | **新ヘッダ行のみ**（名前 + ラムダリスト/specializer） | read 可能・演算子が定義形。**body はハーネスが旧定義から保存** | edit-form replace（新 head + 旧 body 再構成） | rename は新旧 symbol 双方で判定（旧名の undefined 消滅 + green） |
| defpackage-clause | defpackage 全文 + パッケージ系エラー | 差し替える**節1つ**（:import-from / :export …） | 節 keyword が既知集合・`*read-eval*` nil で対象パッケージ文脈 read 可能 | patch-form（節 old→new。old テキストはハーネス保持） | パッケージエラー消滅 + green |
| insert-definition | 失敗テスト（未定義 symbol）+ 挿入先ファイル全文 + contract | **完全な新定義1フォーム** | read 可能・定義形・演算子名が診断 symbol と一致・非 degenerate | edit-form insert_after（アンカーはハーネス選定: 対象ファイル最終 top-level form） | 対象 symbol の undefined 消滅 + それを名指す失敗テストが green |

### 5.5 診断ディスパッチ

1. 入力 = baseline run-tests の failed_tests + ミッションのソースファイル群
   （環境経由で読取り）+ goal 文。fix ミッションではテストファイルを候補から
   **既定除外**（authoring の相分離と同思想）。
2. `make-judge-fn` で LLM 1回 → JSON
   `{template, file, form_type, form_name, symbol, contract, rationale}`
   （複数 target 可）。
3. **ハーネス側検証**: 指名フォームの実在（body/head/clause）、insert は
   symbol が実際に未定義であること、file がミッションスコープ内であること。
   不合格は理由付き ≤K re-prompt → 尽きたら park（fail-closed）。
4. 検証済み edit-target 列を既存 FSM へ。以降は完全決定論。

### 5.6 ターゲットの入口（3系統、mission 構成で選択・併用可）

1. 呼び出し側注入（現行 API 維持）
2. stub 自動発見（現行。body target を生成）
3. 診断ディスパッチ（新規。blind 実行の既定）

## 6. エラー処理とガバナンス

原則: fail-closed / 偽 DONE ゼロ（正の証拠 + 必須 clean gate）/ 暴走は
governor が止める。

- **診断層**: パース失敗・スキーマ不備・ハーネス検証不合格は理由付き ≤K
  re-prompt → park（reason: dispatch-exhausted）。診断が通るまで編集は
  始まらない。
- **生成層**: `template-extract` 不合格は ≤K 再サンプル + 理由フィードバック。
- **編集・検証層**: 編集ツールエラー・reload 失敗は再サンプル or 当該
  target を park。park 時はスナップショット復元（fs-write-file）し残り
  target は継続。patch-form の「構造破壊時は無変更」保証を利用。
- **種別固有ハザード**:
  - head（rename）: 他ファイルの呼び出し元破壊 → スイート全体 green +
    clean gate の二重底で担保。
  - insert: 重複定義 → 診断検証で undefined を必須化。degenerate 定義は
    抽出検証で拒否。
  - clause: read 時パッケージ問題 → 事前 read 検証。
- **テストファイル保護**: 診断候補から既定除外。003 型（テスト scaffold
  自体のバグ）は `:allow-test-targets t` の明示オプトインでのみ許可。
- **governor**: 変更なし。診断 K と再サンプル K は有界で、テンプレート
  経路に新たな無限ループ源はない。
- **K の既定値**: 再サンプル K は現行 %gen の上限値を流用。診断 re-prompt
  K も同値を既定とし、いずれも policy 初期化引数で上書き可能。

## 7. テスト戦略・ベンチ計画

### 7.1 ユニットテスト（TDD、canned LLM）

各新ファイルに rove テストをミラー。プロトコル4点は台本化した judge-fn で
LLM 無しに検証（現行 template/scripted テストの流儀）。既存 template-policy
テストは body 実装の回帰テストとして緑を維持。

### 7.2 新規 fixture（benchmarks/。各: 赤テスト + task.json。クリーン
イメージで「ロード可能かつ赤」を検証してから採用 — 2412b1f の流儀）

| ID | 種別 | 中身 |
|---|---|---|
| 012-rename-function | head | 002 型（定義名 typo、テストは正名を参照） |
| 013-method-specializer | head | 004 型（specializer 誤り） |
| 014-missing-import-src | clause | src 側 defpackage の :import-from 欠落 |
| 015-missing-export | clause | :export 欠落で他パッケージから不可視 |
| 016-new-function | insert | テストが未定義ヘルパーを参照 |
| 017-new-method | insert | 既存 generic への新 defmethod が必要 |

### 7.3 ベンチプロトコルと成功基準

blind template dial（診断ディスパッチ有効・target 注入なし・source hint
なし）で旧 000-011 + 新 012-017 を**逐次** sweep、n=4（vLLM は並列不可）。

- (a) 新 fixture 平均 ≥ 5/6
- (b) 旧 12 fixture 平均 ≥ 10/12。測定は**既定設定**（テストファイル除外、
  `:allow-test-targets` なし）で行い、003 が 0 でも分母に含める。オプトイン
  有効時の 003 は参考値として別記
- (c) body 領域（stub fixture）の回帰ゼロ
- (d) docs/benchmarks/ に results doc を書き、guided blind 7.75 /
  legacy 11–12 との比較表を更新

## 8. 段階分け（各フェーズ = 独立検証可能な単位。フェーズ毎に results doc）

| フェーズ | 内容 | 検証 |
|---|---|---|
| P1 | プロトコル抽出 + body 再実装（純リファクタ） | 回帰のみ（スイート緑 + 既存 template sweep 9/9 維持） |
| P2 | head テンプレート | 012/013 + ユニット |
| P3 | clause テンプレート | 014/015 + ユニット |
| P4 | 診断ディスパッチ | blind ベンチ初回統合測定（旧+新） |
| P5 | insert + authoring 連携 | 016/017 + goal→テスト著作→dispatch→insert→green の e2e |

補足: `tools/run-next-experiment.lisp` の template 経路は injected-target
前提のため、P4 で dispatch モードを追加する（sweep ハーネスは既存の流儀を
流用）。

## 9. リスクと将来接続

- **診断の質が上限になる**: scripted の実証（診断は弱モデルでも正答）に
  依拠するが、テンプレート語彙が増えると選択肢間の混同が増えうる。K 回
  re-prompt と検証で fail-closed に保ち、混同パターンは results doc に
  記録して語彙側（プロンプト/スキーマ）を改善する。
- **head/insert の破壊半径**: §6 のとおり clean gate が最終防壁。
- **L5 接続（将来）**: テンプレートがプロトコル4点に定式化されることで、
  miner が failure mode から新テンプレート候補を提案する道が開ける
  （本設計では実装しない）。
- **full-replacement gates との関係**: 本設計は blind guided パリティの
  代替経路（blind template dial）を作る。ゲート判定の比較表に blind
  template を並記する。

## 10. 実装完了（2026-07-18）

P1〜P5 実装完了。18 fixture（000-017）× n=4 の blind 統合測定・
authoring+dispatch e2e・見つかった実バグ2件の詳細は
`docs/benchmarks/results-2026-07-17-template-vocabulary.md` を参照。
§7.3 の受け入れ基準は未達（旧12平均 5.00/12 < 10/12）；insert-definition
自体は 016/017 で 4/4 と安定しており、残差は resolved-p のシンボル部分
一致ヒューリスティックと dispatcher の symbol 選択精度という構造的
未解決課題（B2/B3、同 results doc に記録）に起因する。
