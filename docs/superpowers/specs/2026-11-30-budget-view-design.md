# 予算の見える化 — view に残りの手数と、編集のない連続を出す design

日付: 2026-11-30
状態: 実装。効果は未計測。P3a の後に、P3a と対にして計測する(P3c)。
上位文書: `docs/benchmarks/results-2026-11-30-phase2-pilot.md` のチェックポイント(予算切れ = 読み取り)。

## 0. 何を解くか

P2c(guided、JSON mode、n=4)の最初の 14 run を見た(2026-11-30 07:35):

- 返答の形式で止まった run は 0 になった。JSON mode が効いている。
- 9 run が 80 手の予算で止まった。そのうち 8 run は、一度も編集していない。
  - 例: pr54-r2 は 80 手のうち 67 手が読み取り(lisp-read-file 35、fs-read-file 32)、検索が 11、run-tests が 1。finding は 12 件あった。
  - pr201 は、修正すべきフォーム(`shrink`)の名前を出していながら、編集していない。
- view はモデルに予算を伝えていない。80 手のうち何手を使ったかを、モデルは知らない。

## 1. 最初の編集までの「静かな」連続

「静か」とは、編集でもテストでもない手のこと。最初の編集の前に何手続いたかを数えた(P2c、P2b、試走の guided)。

| run | 最初の編集の前の静かな連続 | 結果 |
|---|---|---|
| 完了した run | 6、9、12、25、27、46 | done |
| 編集した run(完了せず) | 3〜15 | — |
| 一度も編集しなかった run | 最長 74〜79(予算まで) | budget |

## 2. 形

- **governor:** `quiet-run` を足す。静かな連続の長さで、編集(patch ツール)か run-tests で 0 に戻る。interaction から畳み込むので、event log の replay で復元できる。
- **view の「Budget」節:** governor が world model にあり、`max-actions` を持つときに出す。
  - 常に出す行: `Actions: 63 of 80 used; 17 left.`
  - 静かな連続が 30 以上のときだけ、次の行を足す。
    `41 actions since the last edit or test run. More reading will not fix the failure: make the edit you believe fixes it (the Suspects and your findings say where), or give up with a summary of what blocks you.`
- **閾値 30 の理由:** 完了した run の大半(6〜27)を越える。46 の 1 run だけには、編集する前に注意が出る。

## 2.5 別の層(観察のみ、この変更では扱わない)

pr201-r1 の最後の 12 手の理由を読むと、編集しない理由のひとつは大きなフォームにある。

- **何が起きたか:** モデルは `shrink-native-arguments` の全体を見ようとして、「offset 8000 から先」「途中で切れた」と、何度も読み直していた。
- **仕組み:**
  - 読み取りの中身は、1 件 8000 文字までしか取り込まない(`+source-fact-content-limit+`)。
  - view は直近 5 件の読み取りを、新しい順に token 予算(8000)の内側で並べる。
  - そのため、8000 文字を越えるフォームは一度に見えない。後半を読むと、前半が古い fact として押し出される。
- **対策の候補:** フォームを丸ごと読んだときの上限を上げる。または、view の token 予算を上げる。
- **扱う時期:** endpoint の最大の文脈長を確かめてから。P3c の結果も見て決める。

## 3. 計測

- **P3c:** P3a と同じ条件(guided、`--json-mode on`、Phase 2 の 10 課題、n=4)で、この変更を足したスナップショットを走らせる。
- **比較:** P3a と対で比べ、符号検定をかける。
- **見る指標:**
  - 完遂数
  - 予算で切れた run の数
  - 一度も編集しなかった run の数
  - 誤った完了(I3)が増えていないこと
