# Phase 3a 局所化の部品 — スペクトラム局所化 design

日付: 2026-11-30
状態: 実装済み(6e3b078、531b07b)。P3a(P2c と対の計測)は P2c の後に自動で始まる。
上位文書: `2026-11-29-practical-readiness-roadmap-design.md` §2 チェックポイント、Phase 3。

## 0. 何を解くか

Phase 2 のチェックポイント(`docs/benchmarks/results-2026-11-30-phase2-pilot.md` § Checkpoint):

- **予算切れ:** 失敗した guided 18 run のうち 8 run が 80 アクションの予算で終わった。その 80 アクションのうち 71〜79 が読み取りだった。
- **ファイルには届いている:** 対象ファイルには 20/20 run が届き、修正するフォームを名前で読んだ run も 13/20 あった。
- **足りないのはフォームの絞り込み:** どのフォームを直すかまでは絞れていない。

静的な手がかりは実課題では弱い。失敗テストが直接呼ぶ記号の定義をたどっても、修正フォームに届いたのは 10 課題中 3 課題だった。テストは公開関数を呼び、バグはそこから数段下にあるためだ。

## 1. 方式

runtime-native の観測でこれを解く。生きたイメージで、失敗テストが実際に実行した関数を記録する。

1. **プローブを送る:** guided は、ベースラインの赤を観測した後、エージェントの最初の手の前に、ハーネス自身が `repl-eval` を 1 回送る。中身は `src/agent/probes/spectrum.lisp` で、プロジェクトの worker で走る。
2. **関数を包む:** root 配下の非テストファイルで定義された全関数を `sb-int:encapsulate` で包む。`(setf x)` も含め、マクロは除く。
3. **テストを 1 件ずつ実行する:** まず各失敗テストを実行する。続いてプロジェクトの他の rove テスト(root 配下で定義されたもの)を、失敗テストと同じパッケージのものから順に、時間上限(既定 90 秒)まで実行する。
4. **順位を付ける:** 失敗テストが実行し、成功テストはほとんど実行しなかった関数ほど上に来る(Ochiai: `ef / sqrt(F × (ef + ep))`)。
5. **包みを外す:** 戻る前に必ず外す(`unwind-protect`)。
6. **足りない名前の補完:** 失敗理由が「定義がない」と言う名前(未定義関数、未束縛の変数・スロット、適用できるメソッドがない)については、その名前を本文に含むトップレベルフォームも報告する。pr25 の修正は defclass のスロットの `:reader` を `:accessor` にすることで、実行される関数がそもそも無い。
7. **出力:** stdout に JSON を 1 行だけ書く(`{"spectrum":1,...}`)。

## 2. オフライン評価(LLM なし)

**試作:** Phase 2 の 10 課題のコピーで、失敗テスト = 受入テストとして評価した。

| 成功テストの範囲 | 修正フォームが上位 5 位以内 | 上位 10 位以内 |
|---|---|---|
| 同じパッケージのテスト(各 40 件まで) | 3/10 | 3/10 |
| 全スイート(573〜1362 件) | **7/10** | **8/10** |
| 全スイート + 「アサーションが受け取った予期しないキーワード」を名指すフォームを前に出す | 6〜7/10 | 8/10 |

- **採用:** 全スイートの Ochiai のみ。キーワードで前に出す工夫は、全スイートの上では効かなかった。
- **圏外の 2 課題:**
  - pr25: defclass が修正対象で、関数として実行されない。§1 の手順 6(足りない名前の補完)で拾う。
  - pr182: 11 位。
- **かかった時間:** プローブ本体は課題あたり 1〜19 秒。

**コミット版の評価:** `tools/bench/localize-eval.py` で再現する。入力は、P2b の各 run の最初の赤い run-tests が報告した失敗テストと失敗理由。

```bash
python3 tools/bench/localize-eval.py --out ~/.local/share/cl-harness/localize/p3a-6e3b078 \
  cl-spec-pr25 cl-spec-pr54 cl-spec-pr110 cl-spec-pr153 cl-spec-pr164 \
  cl-spec-pr179 cl-spec-pr182 cl-spec-pr201 cl-spec-pr212 cl-spec-pr215
```

結果は §5 に記録する。

## 3. 組み込み

- **`src/agent/localization.lisp`(agent core):**
  - `spectrum-probe-code` / `spectrum-probe-arguments`: テンプレートの `@ROOT@` などを埋める。`timeout_seconds` は時間上限 + 120 秒。
  - `spectrum-probe-p`: 印の行 `;; cl-harness: spectrum probe v1` で、プローブの interaction を見分ける。
  - `parse-spectrum-output`: stdout の最後の `{"spectrum":` 行を読む。
  - `failure-mentions`: 「定義がない」と言う失敗理由から、パッケージ修飾された記号の名前を取り出す(CL と SB- は除く)。
- **`localization-ledger`(world model の `:localization`):**
  - プローブの interaction を畳み込む。event log の replay で復元できる(I2)。
  - 再開した mission では、台帳にプローブ済みの印(`ledger-probe-seq`)があるので二度は走らない。
- **view(context compiler):**
  - 「Active failures」の直後に「Suspects」節を置き、最大 8 件を `file:line (定義の 1 行目) — run by a/F failing, b/P passing` の形で並べる。
  - 足りない名前は「X is missing; file:line mentions it: …」の形で出す。
  - プローブが何も得られなかったときは、理由を 1 行だけ出す。
- **exploration ledger:** プローブを「Runtime probes」に載せない(コードが数 KB あるため)。
- **guided-policy:**
  - `:localize`(既定 t)と `%harness-step`(モデルの手番の前にハーネスが打つ手)を足した。
  - 必要なもの: environment の project root(`environment-project-root` を export した)と、失敗中のテスト名。
  - 新しい依存はない。worker 側は CL・UIOP・SB-INT・SB-INTROSPECT だけを使い、rove は名前で探す。

## 4. 不変条件と制約

- **I2:** プローブは通常の action / observation として event log に残る。
- **I3:** clean gate は変えない。kill → fresh load なので、包みの残りがあっても消える。
- **I4:** 書き込みはしない。
- **対応範囲:** SBCL と rove のテストだけに対応する。FiveAM は後続。
- **取りこぼし:** インライン展開された関数と、包む前に取り出された関数オブジェクト(`#'f` の保存)は記録できない。
- **generic function:** GF 単位でしか記録しない。どのメソッドが実行されたかは分からない。

## 5. 計測

- **P3a の条件:** harness 6e3b078 以降、guided、`--json-mode on`、Phase 2 の 10 課題で n=4。
- **比較:** P2c(d241cfd、同じ条件で probe なし)と対で比べ、符号検定をかける。
- **見る指標:**
  - 完遂数
  - 80 アクションで切れた run の数
  - 最初の編集までのアクション数
  - 修正フォームを編集したか
- **オフライン評価(コミット版):** 531b07b、スナップショット固定。報告は
  `~/.local/share/cl-harness/localize/p3a-531b07b/` に置いた。

  | 課題 | 修正フォーム | 失敗テストが実行した関数 / 包んだ関数 | 最初の修正フォームの順位 | 足りない名前の参照先 | プローブ時間 |
  |---|---|---|---|---|---|
  | #25 | 1 | 10 / 396 | — | **defclass を指す** | 1 s |
  | #54 | 7 | 238 / 841 | **1** | | 2 s |
  | #110 | 1 | 28 / 984 | **1** | | 3 s |
  | #153 | 49 | 165 / 1059 | **5** | | 4 s |
  | #164 | 1 | 250 / 1203 | **4** | | 7 s |
  | #179 | 7 | 147 / 1209 | **2** | | 15 s |
  | #182 | 7 | 166 / 1207 | 上位 10 の外 | | 15 s |
  | #201 | 1 | 260 / 1232 | **1** | | 19 s |
  | #212 | 2 | 132 / 1235 | **5** | | 19 s |
  | #215 | 4 | 34 / 1235 | **4** | | 19 s |

  - **結果:** 修正フォームが上位 5 位以内にあるか、足りない名前の参照先が修正フォームを指したのは **9/10**。
  - **評価の過程で直した不具合(531b07b):**
    - SBCL の定義位置の offset は文字数ではなくバイト数だった。日本語などを含むファイルで、定義の 1 行目がずれていた。
    - 足りない名前の参照先の枠(3 件)を、defpackage の export が使い切っていた。
