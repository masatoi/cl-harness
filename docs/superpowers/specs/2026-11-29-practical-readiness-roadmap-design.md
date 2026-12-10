# cl-harness 実用化ロードマップ — design

日付: 2026-11-29
状態: 採用(Phase 1 から順に実装中)。Phase 3 以降の優先順位は 2026-11-30 のチェックポイントで確定した
(§2「チェックポイント」)。

## 0. 「実用」の定義と、崩さない性質

**実用** = 実プロジェクトで「どこを直すかわからない課題」を渡して放置でき、
レビューできるブランチと証拠が返ってくること。課題の種類ごとに成功率・時間・費用が
わかっていて、失敗しても作業ツリーを壊さず、何を試して何が残ったかを読めること。

研究基盤として既に持っている性質は、実用版でも**不変条件**として守る:

- I1 測定には対照がある(paired、n≥4、逐次実行、manifest で全条件を固定)。
- I2 過程はすべて event log(JSONL)で追える。
- I3 DONE は必ず clean gate(kill → fresh load → test)を通る。偽の完了を出さない。
- I4 (追加) ユーザーの作業ツリーを直接書き換えない。成果は mission 専用ブランチにだけ出す。

## 1. 2026-11-29 時点の事実(調査結果)

| 項目 | 事実 |
|---|---|
| cl-harness | 最終コミット 2026-07-18 `e4ab6ff`。CI なし。 |
| ユニットテスト | 現行 cl-mcp 上で `cl-harness/tests` 850/0(+pending 3)、`cl-harness-next/tests` 84/0。ただし develop-bench 系 6 件がテスト側の `*default-pathname-defaults*` 依存で偽失敗していた(現行 cl-mcp の worker は dpd をプロジェクトルートにしない)→ 修正済み。 |
| cl-mcp | 3.3.0。origin/main `e22cf9e`(11/29)。7/18 時点は `db9f5fa`。手元のチェックアウトを 11/29 に `e22cf9e` へ fast-forward(稼働中のサーバーは再起動まで旧コード)。 |
| cl-spec | 1.0.0。手元を 11/29 に `358141c` へ fast-forward。cl-mcp `e22cf9e` × cl-spec `358141c` で cl-mcp の実 cl-spec 統合スイート 4 本(spec-integration 14、check-routing 6、spec-inspection 6、spec-responses 2)が緑。cl-mcp CI の cl-spec 固定は `2538477`(9/27、320 コミット前)のまま。 |
| 応答形式の差分(実測) | 7/18 版と現行版に同一シナリオ 30 本を流して比較(§1.1)。 |
| LLM | ローカル endpoint のモデルが `nvidia/Qwen3.6-35B-A3B-NVFP4` → **`/models/Qwen3.8-27B-NVFP4`** に変わった(dense 27B、1 生成あたり約 4 倍遅い)。7 月の数値とは直接比較できない。 |
| 計測基盤 | 7 月の sweep スクリプト(`/tmp/clh-bench/*.sh`、scratchpad の `sweep-next.sh` / `legacy-bench.lisp`)と全 event log が消失。リポジトリに残るのは `tools/run-next-experiment.lisp` 等の単発ランナーのみ。**再現手順がリポジトリにない**。 |
| 10/23 設計 | cl-mcp `docs/superpowers/specs/2026-10-23-autonomous-development-benchmark-design.md`。設計のみで未実装。隔離・採点・停止理由・指標・結果レイアウトはここから流用する。 |

### 1.1 cl-mcp 7/18 → 11/29 の応答差分のうち cl-harness に効くもの

| # | シナリオ | 7/18 (`db9f5fa`) | 11/29 (`e22cf9e`) | cl-harness への影響 |
|---|---|---|---|---|
| D1 | run-tests に存在しないテスト名 | `failed_tests[0].test_name` = 要求名、`reason` = `"Test runner crashed: No test found for ..."` | `verdict:"unresolved"`、`test_name:"TEST-RESOLUTION"`、`reason` = `"... not found in the ROVE registry"` | **回帰**: 7/13 の修正 (c)(誤呼び出しの破棄)が旧文言を探しているため無効化。誤スコープの呼び出しが偽の赤として failure ledger に入る。 |
| D2 | コンパイルできない編集の後の load-system | (同一秒 FASL 問題で編集が見えず `loaded`) | `status:"error"` + `message` + `compiler_output`(`isError` なし) | verification-ledger / kernel / legacy verify は `isError` しか見ないので、**失敗ロードを成功ロードとして記録**(既存の穴。7 月に template/authoring だけ個別に修正済み)。 |
| D3 | 失敗アサーションの `description` | `Expect (= 5 (ADD 2 3)) ...` | `Expect (= 5 (SMOKE/SRC/ADD:ADD 2 3)) ...`(パッケージ修飾) | template の `default-symbol-resolved-p` は記号名の部分文字列一致なので、パッケージ名に記号名を含むと**別テストの失敗を自分の失敗と誤認**しうる(偽の unresolved)。 |
| D4 | run-tests にメインシステム名 | `PASS, 0/0` | `verdict:"result-unknown"`、`framework:"asdf"`、0/0 | 0/0 判定で破棄されるので現状維持で可。`verdict` で判定する方が正確。 |
| D5 | `passed`/`failed` の単位 | 全体実行はテスト数、スコープ実行はアサーション数(不一致) | 常にテスト数 | authoring の :coverage green-gate(`passed ≥ 著作数`)はテスト数でも成立。影響なし。 |
| D6 | 同一秒 FASL | ハーネス側 `:clear-fasls` で回避 | cl-mcp が `same_second_fasls_deleted` で自前対処 | 改善。`:clear-fasls` は残してよい。 |
| D7 | 固定(pin)の方法 | — | server に central-registry を足しても **pool の worker は local-projects の cl-mcp を読む**。`CL_SOURCE_REGISTRY` を環境変数で継承させると両方固定できる。 | ベンチ・CI で cl-mcp のバージョンを固定する手段が確定。 |
| D8 | 真偽値の引数に `null`(2026-11-30 に Phase 2 試走で発見) | null を「指定なし」と読む | 線上の literal を見て拒否(`collapsed must be boolean`、af1e611) | harness は JSON の `false`・`null`・`[]` を NIL に読み、NIL を `null` で書く。モデルの `false` がすべて拒否された(試走で legacy の 26%、S2/S3 の legacy でも 20/92・16/89 回)。F7 で修正(40b0bc0、互換 E16)。 |

## 2. フェーズと順序

ユーザー文書の順序(手をつける順)に従う。各フェーズの終わりに測定し、
**Phase 2 の結果で Phase 3〜6 の優先順位を確定する**(実課題で律速を測り直すまでは、
ほかの投資の順位は決められない)。

```
Phase 1  現行 cl-mcp での再現・互換テスト・CI            ← 着手
Phase 1.5 cl-spec の契約をオラクルにする(spec-oracle / spec-ledger / 最終ゲート / 凍結と digest)
Phase 2  実課題ベンチ(リポジトリ履歴由来、10/23 の隔離と採点)
  ── チェックポイント: 実課題で律速を再測定 → Phase 3-6 の順位確定 ──
Phase 3  legacy / next の一本化(blind parity → develop 相当 → next CLI)
Phase 4  入口・出口の形式(mission spec / 証拠つき報告 / 引き継ぎ資料)
Phase 5  隔離と安全(worktree + コンテナ + ネットワーク遮断 + 資源上限)
Phase 6  モデルと運用(複数 provider、モデル別 dial 既定値、費用・時間上限、
         昇格、warm start、並列実行)
```

依存関係の注記:
- Phase 3c(next CLI)は Phase 4 の mission spec を入口に使うので、実装は 4 → 3c の順になる。
- Phase 2 のランナーは Phase 5 の最小部分(run ごとの専用作業ツリー + 新しい cl-mcp)を先取りする。
  コンテナとネットワーク遮断は Phase 5 で入れる。

### Phase 1 — 現行 cl-mcp での再現・互換テスト・CI

目的: 「cl-mcp が変わったら cl-harness のどこが壊れるか」を自動で検出できる状態にし、
現行 cl-mcp + 現行モデルでの基準値を取り直す。

成果物:
1. **cl-mcp 固定ランチャー**: cl-mcp ツリー(スナップショット)を指定して stdio server を起動する。
   `env CL_SOURCE_REGISTRY=... ros run -s cl-mcp ...`(D7)。
2. **ゴールデン応答キャプチャ**: 固定シナリオ(§1.1 の 30 本)を実 cl-mcp に流し、生の JSON-RPC 応答を
   `tests/compat/golden/<cl-mcp-sha>/` に保存するツール(パスと object id は正規化)。
3. **オフライン互換テスト**(通常のユニットスイートに入る): ゴールデン応答を cl-harness の実際の
   投影(verification-ledger、template の resolved-p、authoring の red/green 判定、legacy verify)に通し、
   導出される状態(赤/緑、破棄、ロード失敗、clean 判定)を検証する。形だけでなく**意味**を検証する。
4. **ライブ互換テスト**(`cl-harness/compat` システム): 同じシナリオを実 cl-mcp 子プロセスで流し、
   同じ意味の検証をする。cl-harness の CI が cl-mcp main に対しても毎日流す(6)。
5. **互換修正**: D1〜D3(+ 重複していた status:error 判定の一本化)。
6. **CI**: cl-harness に GitHub Actions(ユニット 2 系統、コンパイル警告、mallet、ライブ互換)。
   cl-mcp による cl-harness の退行は cl-harness 側で検出する: ライブ互換を cl-mcp main と cl-spec main に
   対して毎日 1 回と手動で走らせる。cl-mcp の CI には入れない(2026-12-10 決定。cl-mcp の PR ごとに CI を
   増やさないため。cl-mcp#494 で入れた互換ジョブは同日リバート)。
7. **計測基盤のリポジトリ化**: fixture ランナー(legacy / scripted / guided / template)、逐次 sweep
   (endpoint 生存待ち)、manifest、集計(fixture × run 表、平均・標準偏差、対応のある比較と符号検定)。
   結果は 10/23 §11 のレイアウトで永続ディレクトリに置き、要約を `docs/benchmarks/` にコミット。
   cl-harness 自体も sha でスナップショットして走らせる(作業ツリーの編集が走行中の sweep に混ざらない)。
8. **再測定**: 新モデルで、(a) 7/18 スタック、(b) cl-mcp だけ現行、(c) 互換修正後、の 3 スタックを比較。
   主対象は legacy blind と guided blind、次点で scripted+hint と template dispatch。

受入条件:
- ゴールデン(7/18 版・現行版の両方)でオフライン互換テストが緑。互換修正前は D1〜D3 のテストが赤だったこと。
- ライブ互換テストが現行 cl-mcp で緑(standalone プロセスで実行)。
- cl-harness の CI 定義がローカルで同じコマンドとして通る(push は承認後)。
- 再測定の結果文書に、manifest(両 sha、モデル ID、設定)と fixture 別の表がある。
- 偽の DONE がゼロ(すべての DONE が clean gate の緑を event log に持つ)。

### Phase 1.5 — cl-spec の契約をオラクルにする

ユーザー指示(2026-11-29)で追加。詳細は `2026-11-29-cl-spec-oracle-design.md`。要点:
契約(`defspec-function` / `defproperty`)をテストと並ぶ**凍結されたオラクル**として最終ゲートに入れ
(テスト AND 契約を同じ fresh image で)、縮小済み反例と seed を world model と view に載せ、
`definition_digest` の照合で契約の弱体化を検出する。Phase 4 の受入条件と証拠つき報告は
この語彙(契約名、seed、verification_gaps)を使う。cl-harness は cl-mcp の spec ツールの JSON だけを
読むので、互換テストの対象は cl-mcp の応答(Phase 1 の互換シナリオに spec 系を追加する)。

### Phase 2 — 実課題ベンチ(リポジトリ履歴由来)

目的: 1 ファイル 1 バグの fixture ではなく、複数ファイル・実依存・遅いテストを含む課題で律速を測る。

方式: merge 済み PR から「修正を戻して回帰テストだけ残す」課題を作る。
- 課題の開始状態 = PR の merge コミットから、テスト以外の変更ファイルを PR 前の内容に戻したもの。
- 受入条件 = PR が追加・変更したテストが緑 + 既存テストの回帰なし。
- 課題文 = リンクされた issue の本文(PR 本文は解法を含むことが多いので、使う場合は解法を漏らさない部分のみ)。
- 登録前の校正(10/23 §5): 参照状態(merge コミット)で全採点が緑、開始状態で対象テストが赤、
  無関係なテストは緑、決定的であること、所要時間の上限が妥当なこと。
- 隔離と採点は 10/23 §6〜§8 をそのまま使う: run ごとに専用作業ツリーと新しい cl-mcp、停止理由の分類
  (finished / time_limit / cost_limit / agent_error / tool_setup_error / infrastructure_error)、
  開発終了後に**別プロセス**で保存済みソースを採点、予算内完遂率・一完遂あたり費用/時間。

**実測済み(2026-11-29): cl-mcp の履歴課題は cl-mcp 自身の worker と衝突する。** 現行 server の worker に
過去の cl-mcp(1 週間前・v3.2.0・9 月)をプロジェクトとしてロードすると、いずれも package variance の
full WARNING で `COMPILE-FILE-ERROR`。構造的な制約。代わりに **cl-spec の履歴**(merge 済み PR 103 件、
src+tests を触るもの 84 件)を主な課題元にするのを推奨(U2)。詳細と手順:
`docs/superpowers/plans/2026-11-29-phase2-real-task-bench.md`。

### チェックポイント(Phase 2 の後)

実課題での失敗を event log から分類し(局所化 / tool-call 構築 / 検証の呼び出し / 停止判断 / 予算 /
環境)、件数の多い層から Phase 3〜6 の順位を決め直す。

**結果(2026-11-30、`docs/benchmarks/results-2026-11-30-phase2-pilot.md`):**

失敗した guided 18 run を、止めた層で数えた。

- 予算: 8。80 アクションのうち 71〜79 が読み取りだった。対象ファイルには 20/20 run が到達していた。
- 返答形式: 4。散文の返答が 3 連続した。
- パッチの連続失敗: 3。
- 停止則: 3。harness の不具合が 1、複数箇所の修正が半分のまま 1、CL の知識 1。

legacy は 20 run で編集 0 回で、律速はループだった。

**順位:**
1. Phase 3a(局所化の部品)。
2. 出力の制約をモデル別プロファイルへ(Phase 6 から一部を前倒し)。
3. Phase 4。
4. Phase 3b/3c。
5. Phase 5。
6. Phase 6 の残り。

Phase 3 の関門 1 は「実課題で legacy に並ぶ」ではなくなった。fixture で legacy に並ぶことは回帰の基準として残し、
実課題では next の dial どうしを P2c(n=4)と対で比べる。

harness 側の不具合 F7・G1 と、返答形式の対策は Phase 2 の中で直した。

**モデルの切り替え(2026-11-30 12:37):**
- endpoint のモデルが、Qwen3.8 から `ornith-ai/Ornith-1.5-35B-A3B-NVFP4` に変わった。
- P2c・P3a・P3c は Ornith で測り直す(`docs/benchmarks/results-2026-11-30-phase3-ornith.md`)。
- Ornith の P2c は 2/40 だった。最大の層は存在しないパスで、全アクションの 24% を占めた。
  パッケージ名 `cl-spec/tests/…` を、そのままパスとして書いている。
- Qwen3.8 の P2c(33 run、8 完了)は、別の記録として残す。

### Phase 3 — legacy / next の一本化

移行の関門は三つ:
1. **blind での parity**(legacy 11〜12/12 に対して guided 平均 7.67)。残る 0/4 fixture
   (004 defmethod specializer、008 defmacro)は「パッチ対象の局所化」層。局所化の部品を足す:
   失敗テスト → 呼ばれている記号 → `code-find` で定義位置 → 正確な `form_type` / `form_name`
   (specializer 込み)を view にピン止め。あわせて resolved-p の再設計(B2/B3: 記号の部分一致をやめ、
   baseline 時点の失敗テスト名を対象ごとに追跡)。
   ※ 前回の会話で挙げた局所化の部品の一覧はこのセッションの文脈にないため、上記は記録
   (docs/improvement-backlog.md B2/B3、head-to-head 文書の Postscript)から再構成したもの。
2. **develop 相当**: goal → 計画 → サブ mission(各ステップは authoring-policy の TDD)を
   Phase 4 の mission spec の列として表現する。
   **2026-11-30 3b-1 実装済み**(`2026-11-30-mission-plan-design.md`): mission spec の `kind`
   (`fix` / `tdd`)と、計画(ステップの列)を 1 本のブランチで順に走らせる `run-mission-plan`。
   **2026-11-30 3b-2 実装済み**(同 §5): planner(`src/agent/mission-planner.lisp`、`tools/mission-plan.lisp`)。
   人が steps のない計画(head)を書き、モデルが goal と project の目録からステップを書く。
   計画の検証と審査に通らなければ、理由を返して書き直させる。計画はファイルに書き、人が読んでから走らせる。
   残り = legacy `develop` との比較計測(エンドポイントが空いてから)。
3. **next の CLI**: Phase 4 の mission spec を受け取る `cl-harness mission run <spec>`。
   legacy CLI は parity 確認後に非推奨化する。
   **2026-11-30 実装済み**: `CLH_MISSION_SPEC=<file> ros run --load tools/mission-run.lisp`
   (spec でも計画でもよい)。

### Phase 4 — 入口・出口の形式

- 入口(mission spec): 説明、受入条件(テスト名か契約名)、変更してよい範囲(パス glob)、
  保つべき公開 API(パッケージの export とシグネチャ)、予算(時間・費用・アクション数)。
  範囲外への編集は action-space で拒否、公開 API は最終ゲートで比較(clean image で introspection)。
- 出口: mission 専用ブランチ上のコミット + 証拠つき報告(実行した検証とその結果、spec-check の seed、
  検証の穴=実行しなかった検証)。
- 失敗時: 引き継ぎ資料(疑わしい箇所=局所化の結果、試したこと=change ledger、最後に緑だった状態、
  残っている失敗)。失敗した run にも「問題が絞れた」という価値を残す。

### Phase 5 — 隔離と安全

worker は LLM が書いたコードをそのまま実行する。自分のマシンで放置して回す前提にする:
- mission ごとに git worktree(I4)。
- cl-mcp stdio server をコンテナで起動(`docker run -i --rm --network none --memory --cpus --pids-limit`、
  作業ツリーだけを書き込み可でマウント、依存は焼き込み済みイメージ)。ハーネス本体(LLM 呼び出し)は
  コンテナの外。採点用コンテナは別。
- docker 29.1.3 と bwrap が手元にある。既定は docker、軽量代替として bwrap。
- **2026-11-30 実装済み**(U4 = B、`2026-11-30-sandbox-design.md`)。
  - **イメージ:** `tools/sandbox/build.sh` で作る。ホストの SBCL と、ホストで解決した依存のソースを焼き込む。quicklisp もネットワークも使わない。
  - **mission spec:** `isolation`(`required` / `preferred` / `none`、既定は `preferred`)で指定する。`CL_HARNESS_ISOLATION` は厳しくする向きにだけ効く。
  - **起動:** `docker run --network none --read-only` に、メモリ・CPU・プロセス数の上限を付ける。作業ツリーだけを書き込み可にし、保護したパスと `.git` は読み取り専用。
  - **ホストの git:** 作業ツリーの `.git` を読まない(`--git-dir`)。フックも走らせない。
  - **記録:** 報告に隔離の状態を書く。
  - **採点用の別コンテナ:** done の mission のテストを、作業ツリーを読み取り専用にした新しいコンテナで走らせ直す(independent check)。赤なら failed にする。
  - **残り:** 契約と公開 API を別のコンテナで確かめること、計測(sweep)の隔離(opt-in)、CI 向けに quicklisp で文脈を作る道。

### Phase 6 — モデルと運用

- provider: OpenAI 互換 Chat Completions に加え、他の API(例: Anthropic Messages)のアダプター。
  モデルごとのプロファイル(dial 既定値、max_tokens、thinking 設定、料金表)。
  **2026-11-30 実装済み:** Anthropic Messages アダプター(`2026-11-30-anthropic-adapter-design.md`、
  テストは偽 transport だけ)。プロファイルに api と effort を足した。
  時間の上限は Phase 4 で入れた(governor の `:max-seconds`)。
  **2026-11-30 実装済み:** 費用の上限(`2026-11-30-cost-budget-design.md`)。呼び出しごとの使用量を
  `:metric` event に残し、governor が畳み込む。呼び出しの前と手番の前に確保額で判定する。
  料金表は `*model-prices*`。料金の分かるモデルの mission は `budget.usd` が必須。
- 費用と時間の上限: 10/23 §7 の「呼び出し前に最大応答分を含む費用枠を確保」を governor に。
- 昇格: 弱いモデルで DONE に届かなかった mission だけ、引き継ぎ資料つきで強いモデルに上げる
  (adaptive は dial を下げる。モデルを上げる軸を足す)。
  **2026-11-30 実装済み**(`2026-11-30-escalation-design.md`): `run-mission-spec :escalate-to`、
  CLI では `CL_HARNESS_ESCALATE_MODEL`。試行ごとに元の HEAD から別ブランチ、goal に前の試行の
  handoff。
  **2026-11-30 計画のステップにも**: `run-mission-plan :escalate-to`。
  - 完了しなかったステップは、そのステップの前のコミットからやり直す。
  - 失敗した試行は、`<計画のブランチ>-<ステップ>-<k>` に残す。
  - 後続のステップは、最初のモデルで続ける。
- warm start: 約 8 秒の cl-mcp 起動を省く(起動済み server の再利用、または cl-mcp を焼き込んだ core)。
- 並列実行: endpoint ごとの同時実行上限つきスケジューラ(ローカル endpoint は 1、クラウドは N)。
  **2026-11-30 実装済み**(`2026-11-30-batch-design.md`)。
  - **上限:** 同時に飛ぶモデルの要求の数を、endpoint ごとに抑える(`call-model`、`src/agent/endpoint-limit.lisp`)。ローカルの endpoint は 1、`api.anthropic.com` は 8。
  - **一括実行:** `run-missions` で、mission と計画をスレッドで並べて走らせる。CLI は `CLH_MISSION_SPEC` に複数のファイルを書き、`CLH_MISSION_CONCURRENCY` で数を決める。
  - **warm start:** サンドボックスでは、FASL を焼き込んであるので、cl-mcp は約 1.2 秒で応答する。ホストの約 8 秒を省く、という目的は、サンドボックスで果たした。

## 3. ユーザーの判断が必要な点

| ID | 判断 | 既定(判断が出るまで) |
|---|---|---|
| U1 | リモートへの push と PR(cl-harness の CI、cl-mcp への互換ジョブ) | **決定 2026-11-29: PR 作成可。** masatoi/cl-harness#14、cl-ai-project/cl-mcp#494(draft。#14 のマージ後に)。 |
| U2 | Phase 2 の課題元(cl-mcp 自己衝突の実測結果を見て) | **決定 2026-11-29: 推奨どおり。** cl-spec の merge 済み PR を主な課題元に、cl-harness 自身の履歴を補助に。cl-mcp は別プロセス検証モードができるまで見送り。 |
| U3 | 有料 provider の利用と費用上限(Phase 6) | 有料呼び出しはしない。アダプターは偽 transport でテスト。 |
| U4 | コンテナ実行方式(Phase 5) | **2026-11-30 決定: B(docker の専用イメージ)**。この host では、bwrap が AppArmor で起動せず、ホストの roswell 環境も docker の中で動かない(`2026-11-30-isolation-findings.md`)。そこでイメージは、ホストの SBCL と依存のソースから作る(`2026-11-30-sandbox-design.md`)。 |
| U5 | legacy CLI の非推奨化の時期(Phase 3) | parity 確認まで据え置き。 |

## 4. 共通の計測プロトコル

- ローカル endpoint は逐次のみ(並列 3 本でサーバごと落ちた実績)。fixture ごとに生存待ち。
- n≥4、対応のある比較(同一 fixture・同一反復番号)、符号検定。単発 run はノイズ(stdev ≈1〜1.5)。
- manifest に固定するもの: cl-harness sha(スナップショット)、cl-mcp sha(スナップショット)、
  モデル ID(`/v1/models` の実値)、endpoint、dial と設定、fixture 集合、反復数、開始時刻、ホスト。
- 結果は永続ディレクトリ(既定 `~/.local/share/cl-harness/bench/<experiment-id>/`)に置く。
  `/tmp` と scratchpad は消えるので使わない(7 月の記録が消えた原因)。
