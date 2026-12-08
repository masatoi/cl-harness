# サンドボックス — cl-mcp を docker の専用イメージに閉じ込める design(Phase 5、U4 = B)

日付: 2026-11-30
状態: 実装済み(§5 に実地の確認)。方式はユーザーの判断で B(docker の専用イメージ)に決まった(2026-11-30)。
上位文書: `2026-11-30-isolation-findings.md`(この host での実測と選択肢)、
`2026-11-29-practical-readiness-roadmap-design.md` Phase 5。

## 0. 何を防ぐか

cl-mcp の worker は、モデルが書いたコードをそのまま実行する(`repl-eval`、ロード、テスト)。防ぎたいのは次のことである。

- **誤り:** 作業ツリーの外のファイルを消す、書く。ネットワークに出る。メモリやプロセスを使い尽くす。
- **近道:** `repl-eval` からテストのファイルを直接書き換える。action-space の保護(patch ツールを止める)は、Lisp からのファイル書き込みを止めない。

対象外:

- 故意に docker から抜け出そうとするモデル(カーネルの脆弱性など)。docker は VM ではない。
- ハーネス本体(LLM の呼び出し、event log、報告)。これは信頼する側で、コンテナの外で動く。

## 1. 実測(2026-11-30)

isolation-findings §1 に、次のことを足した。

- ホストの SBCL(roswell の sbcl-bin 2.5.0、ASDF は同梱の 3.3.1)は `ubuntu:24.04` で動く。
- 次の設定で確かめた。`--read-only --network none --cap-drop ALL --security-opt no-new-privileges --user <uid>:<gid>`。
  - `/etc` と `/opt` には書けない。
  - 同じ絶対パスにマウントした作業ツリーには書ける。ファイルの所有者はホストの利用者になる。
  - loopback の TCP は使える。cl-mcp の worker は localhost で接続するので、これが要る。外への接続は `NETWORK-UNREACHABLE`。
  - stdin と stdout の受け渡しは通る。起動は 0.3 秒。
- roswell がないと、cl-mcp は worker を素の `sbcl` で起動する(`%build-sbcl-args`)。
  - source registry は `:inherit-configuration` に cl-mcp の `(:tree …)` を足したもの。
  - worker の bootstrap は、FASL が読み取り専用なら、ロックを `$XDG_CACHE_HOME` に置く。

## 2. 形

### 2.1 イメージ(`tools/sandbox/`)

ビルドの文脈は、ホストから組み立てる(`build.sh`)。

- **SBCL:** ホストの sbcl-bin 2.5.0 のディレクトリを `/opt/sbcl/` に置く。
- **依存のソース:** `collect.lisp` で決める。
  - ホストの image で、焼き込む system を読み込む。`CLH_SANDBOX_SYSTEMS` で足せる。既定は次のとおり。
    - cl-mcp(server と `cl-mcp/src/worker/main`)
    - cl-spec の一式(`cl-spec`、`check-it`、`instrument`、`tests`)
    - rove と、その reporter(`none`、`dot`、`spec`)
    - `clhs` と、その tool group の提供元 `cl-mcp/ext/clhs`
      - cl-mcp #497(128b84c)から、`clhs-lookup` は選んで有効にするツールの群になった。
      - mission は常に `MCP_ENABLE_TOOL_GROUPS` に `clhs` を入れる。#497 より前の cl-mcp は、このツールを常に持ち、知らない群の名前を無視する。
      - 名前の後ろの `?` は、その system が見つかるときだけ焼くという意味である。#497 より前の cl-mcp には `cl-mcp/ext/clhs` がない。
  - 後で読み込まれる system も、焼き込みの一覧に入れる。動いているイメージは `/opt/clh/` の下に何もコンパイルできないからである。
    - rove は、テストを走らせるときに初めて reporter を読み込む。
    - cl-mcp は、`clhs-lookup` が呼ばれたときに初めて `clhs` を読み込む。
    - 最初のビルドでは、この 2 つが無かったため run-tests が `Read-only file system` で落ちた(§5)。
  - 読み込んだ system の依存を `system-depends-on` でたどって閉包を取る。package-inferred の子 system は、読み込んだ後なら依存が分かる。
  - 閉包の各 system のソースのディレクトリを `/opt/clh/lib/` に写す。`.git` と FASL は除く。
  - SBCL の contrib(`sb-posix` など)と ASDF/UIOP は SBCL に同梱なので写さない。
- **source registry:** `.asd` のあるディレクトリごとに `(:directory …)` を並べる。
  - `(:tree …)` にしないのは、試験用の fixture の `.asd` などが紛れ込まないようにするためである。
  - この一覧を `CL_SOURCE_REGISTRY` の `(:include …)` で読ませる。
- **output translations:** `ASDF_OUTPUT_TRANSLATIONS` で `/opt/clh/lib/` を `/opt/clh/fasl/` に移す。焼き込んだ依存の FASL はビルドの時にそこへ作る(`bake.lisp`)。
- **それ以外の FASL:** 作業ツリーのものなどは、利用者のキャッシュ(`$XDG_CACHE_HOME`)に出る。実行の時はそこを `/tmp/cache`(tmpfs)にする。
- **入口:** `/opt/clh/bin/cl-mcp-stdio`。素の sbcl で cl-mcp を読み込み、`(cl-mcp:run :transport :stdio)` を呼ぶ。
  - 読み込み中に出る文字は `*error-output*` に回す。stdout は JSON-RPC 専用である。
- **ラベル:** `cl-harness.sandbox=1`、`cl-harness.cl-mcp`(sha と dirty)、`cl-harness.cl-spec`、`cl-harness.systems`、`cl-harness.sbcl`。
- **タグ:** `cl-harness-sandbox:latest` と `cl-harness-sandbox:<cl-mcp の sha 12 桁>`。

**quicklisp を Dockerfile で取らない理由:**

- ネットワークが要らない。要るのは基底イメージの pull だけである。
- ホストと同じ版のライブラリになる。sandbox で走らせた結果を、ホストでの計測と比べられる。
- 依存はホストで解決済みである。
- CI などホストの roswell がない場所向けには、quicklisp で同じ形の文脈を作る道を後で足せる。Dockerfile は、文脈の作り方を問わない。

### 2.2 起動(`src/agent/sandbox.lisp`)

```
docker run -i --rm --init --name clh-<mission>-<乱数> --label cl-harness.sandbox=1 \
  --network none --read-only --tmpfs /tmp:rw,noexec,nosuid,nodev,size=1g \
  --memory 4g --memory-swap 4g --cpus 4 --pids-limit 512 \
  --cap-drop ALL --security-opt no-new-privileges --user <uid>:<gid> --log-driver none \
  -e MCP_PROJECT_ROOT -e MCP_ENABLE_TOOL_GROUPS -e MCP_LOG_LEVEL \
  --mount type=bind,src=<wt>,dst=<wt> \
  --mount type=bind,src=<wt>/.git,dst=<wt>/.git,readonly \
  --mount type=bind,src=<wt>/<保護>,dst=<wt>/<保護>,readonly … \
  -w <wt> <image> /opt/clh/bin/cl-mcp-stdio
```

- **作業ツリーのパス:** ホストと同じ絶対パスにマウントする。ツールの引数と結果のパスを読み替えずに済む。
- **環境変数:** `-e NAME` は値を書かずに渡す。docker のクライアントが自分の環境から値を写す。
  - 今のコマンドは、`env NAME=value …` を前に付けて組み立てている(`%cl-mcp-environment` の `MCP_PROJECT_ROOT`、`%spawn-command` の `MCP_ENABLE_TOOL_GROUPS`)。この形のまま、値がコンテナに届く。
  - `CL_SOURCE_REGISTRY` は渡さない。ホストのパスはコンテナにない。
- **保護したパスと `.git`:** 読み取り専用で重ねてマウントする。
  - テストの保護が OS の層で効くので、`repl-eval` からの書き込みでも破れない。ただし tdd の mission では、テストファイルがあるディレクトリに後から作るファイルは守られない(§3)。
  - gitdir を指す `.git` のファイルも書き換えられない(§2.5)。
  - マウント元がないと docker は root の空ディレクトリを作ってしまうので、`--mount` を使い、あるものだけを渡す。
- **`--init`:** 孤児になったプロセス(worker や、モデルのコードが起動したもの)を回収し、シグナルを渡す。
- **`--log-driver none`:** JSON-RPC のやりとりを、デーモンのログとしてディスクに残さない。
- **閉じる:** 環境を閉じると、transport を閉じたあと `docker rm -f <name>` を呼ぶ(`make-cl-mcp-environment :cleanup`)。
  - transport の close は docker のクライアントを SIGKILL するので、シグナルはコンテナに届かない。
  - `-i` のコンテナは、クライアントが切れると stdin が閉じ、cl-mcp は終わる。`rm -f` はその後始末の保険である。

### 2.3 mission spec の `isolation`

- `"isolation": "required" | "preferred" | "none"`。既定は `"preferred"`。
  - 計画では共有キーで、各ステップが受け継ぐ。
- 運用者の環境変数 `CL_HARNESS_ISOLATION` は、厳しくする向きにだけ効く(none < preferred < required で、厳しい方が勝つ)。放置して回すときは `required` にする。
- **事前チェック:** `docker image inspect <image>` が通るかを見る。デーモンに届き、イメージがあれば通る。結果からイメージの id とラベルを得る。
- **イメージと上限:**
  - イメージは `CL_HARNESS_SANDBOX_IMAGE`(既定 `cl-harness-sandbox:latest`)。
  - 上限は `CL_HARNESS_SANDBOX_MEMORY`(4g)、`CL_HARNESS_SANDBOX_CPUS`(4)、`CL_HARNESS_SANDBOX_PIDS`(512)。
- **使えないとき:**
  - `required` なら、作業ツリーを作る前に spec の誤りとして止める(CLI の終了コード 2)。
  - `preferred` なら隔離なしで走らせ、その理由を報告に書く。
- **呼び出し側が環境を差し替えたとき**(テストの `environment-factory`): 隔離は判定しない。差し替えた環境は cl-mcp を起動しないからである。

### 2.4 報告

- mission の最初に、`:note` event を 1 つ書く(I2: 報告は event log だけから作る)。中身は次のとおり。
  `{"kind":"isolation","requested","mode":"docker"|"none","image","image_id","cl_mcp","network":"none","memory","cpus","pids","read_only":[…],"reason"}`
- 報告の `mission.isolation` に、この中身を入れる。
- Markdown の行の例:
  - `- isolation: docker (cl-harness-sandbox:latest, cl-mcp ffb8a96; network none, memory 4g, 4 cpus, 512 pids)`
  - `- isolation: none (preferred) — docker image cl-harness-sandbox:latest not found`

### 2.5 ホストの git を作業ツリーから守る

作業ツリーはコンテナから書ける。その `.git` は、gitdir の場所を書いたファイルである。

- 書き換えて、細工した config(`core.fsmonitor`、`core.hooksPath` など)のディレクトリを指させると、どうなるか。ハーネスがホストで `git status` や `git commit` を走らせたときに、任意のコマンドが走る。
- 対策は 2 つ。
  1. `.git` を読み取り専用でマウントする(§2.2)。
  2. ハーネスは、`git worktree add` の直後(モデルが動く前)に、作業ツリーの gitdir を `rev-parse --absolute-git-dir` で控える。以後の git はすべて `--git-dir` と `--work-tree` を付けて走らせ、`.git` のファイルを読まない。
- 隔離しないときも、2 は同じように効く。

### 2.6 環境を閉じる(既存の不具合)

- `%run-in-worktree` は、作った環境を閉じていなかった。計画のステップや昇格の試行のたびに、cl-mcp のサーバー(と worker)が残っていた。CLI では、プロセスが終わるまで残る。
- これからは `unwind-protect` で閉じる。サンドボックスでは、コンテナも消える。
- 基底クラス `environment` に、何もしない `environment-close` を足す。

### 2.7 採点用の別コンテナ(independent check)

done になった mission の cl-mcp がサンドボックスで走っていたら、もう一度確かめる(`%independent-check`)。

- **何をするか:** 同じイメージの新しいコンテナで、system を読み込み、テストの system を走らせる。このコンテナは作業ツリー全体を読み取り専用で見る(`sandbox-stdio-command :writable nil`)。
- **なぜ別のコンテナか:** mission のコンテナには、モデルのコードが起動したプロセスが残っているかもしれない。それが最後の clean gate に手を出せる(tmpfs 上の FASL を差し替える、など)。新しいコンテナには、それが届かない。
- **記録:** 判定は oracle `independent-check` の結果として mission の log に書く(I2)。報告の Verification の節に `- independent-check: PASS — … in a fresh container, the worktree read-only` と出る。
  - 確認の中の呼び出しは、mission の action としては数えない(この環境は log を持たない)。
- **赤のとき:** mission は done ではなく failed になる(`independent check failed: …`、止まった理由の分類は "independent check")。I3 の「done には緑の clean gate」を、mission のコードが届かない場所での緑に強めたものである。
- **テストの後に確かめるもの:** 契約(spec-check)と公開 API。mission の clean gate と同じ oracle を、mission の前に取ったベースラインのまま評価する(`with-acceptance`、mode は `:clean`)。
  - 契約のある mission では、確認用のコンテナでも cl-spec の群を有効にする。
  - 公開 API の比べ方は、偽の transport の単体テストと smoke の 3 部(`keep_api` あり)で確かめた。
  - 契約を実際のコンテナで確かめる道は、smoke の 4 部で走らせた(fixture 018 の契約、§5)。
- **サンドボックスでなかったとき:** 確認はしない。報告にも出ない。

## 3. 残るリスク(この形では防がない)

- **ディスク:** 作業ツリーのマウントには容量の上限がない。書き込みは、時間の予算の範囲に収まるだけである。
- **tdd のテストファイルがあるディレクトリ:** 著者の段階がテストファイルを書くので、そのディレクトリは丸ごとは読み取り専用にしない。始めにあるほかのファイルを一つずつ重ねてマウントする(`%read-only-paths`)。
  - 後からできたファイルは、どのマウントにも入らない。`repl-eval` やテストのコードが作れば書けてしまう。patch ツールはガードが拒否する。
  - 塞ぐ案は、ディレクトリを読み取り専用にし、テストファイルだけを書き込み可で重ねることである。ただし、ファイルを始める前に作っておく必要がある。また、一時ファイルと rename で書くツールは、ファイル 1 つのマウントの上では失敗する。確かめてから入れる。
- **同じコンテナの中での採点の改ざん:** テスト、契約、公開 API は、§2.7 で塞いだ。
  - mission の名前つきの受入テスト(`acceptance.tests`)は、テストの system の全テストの中で走る。
- **イメージの古さ:** 焼き込んだ cl-mcp は、ホストの cl-mcp より古いことがある。報告にイメージの cl-mcp の sha を書くので、気づける。
- **依存の不足:** 作業ツリーの版が新しい依存を足していると、コンテナでは読み込めない。モデルには `load-system` の誤りとして見える。
  - その system を `CLH_SANDBOX_SYSTEMS` に入れて、作り直す。
- **カーネル越しの脱出**(§0 の対象外)。

## 4. テストと確認

- **単体:** argv の組み立て(保護したパス、`.git`、環境変数の受け渡し、上限)、事前チェックの判定、isolation の解決(厳しい方が勝つ、required で使えなければ作業ツリーの前に止まる、preferred で使えなければ理由が残る)、event から報告への流れ、`--git-dir` でのコミット(`.git` を書き換えても、ハーネスの git は騙されない)、環境を閉じること。
- **実地(イメージがあるときだけ、`tools/sandbox/smoke.lisp`):** ハーネスの stdio client から、サンドボックスの cl-mcp に次を流す。
  - initialize と tools/list
  - `repl-eval`
  - 作業ツリーの外への書き込みが失敗すること
  - ネットワークが失敗すること
  - 保護したディレクトリへの書き込みが失敗すること
  - fixture の `load-system` と `run-tests`
  - `pool-kill-worker` の後に、新しい worker で `run-tests` が通ること
- **mission の dry run:** `CLH_MISSION_DRY_RUN=1` で、作業ツリー、サンドボックスの cl-mcp、ベースライン、報告まで通す。モデルは呼ばない。
- **台本どおりの mission(smoke の 3 部):** 返答を決めておいた mission を、`isolation: "required"` で走らせる。修正、clean gate、independent check、ブランチへのコミット、後始末までを、モデルなしで通す。
- **計測(sweep)は隔離しない:** P2c / P3a / P3c と比べられる条件を保つ。隔離して測るのは、別に入れる(opt-in)。

## 5. 実地の確認(2026-11-30)

**イメージ**(`tools/sandbox/build.sh`):

- 閉包は 11 system から 421 system、ソースのツリー 36 本、`.asd` のディレクトリ 35 個。
- 焼き込みは約 76 秒。点検(新しい image で計画を立て直す)では、コンパイルの残りは 0 だった。
- イメージは 371 MB。ラベルは cl-mcp ffb8a96、cl-spec b66e49d、SBCL 2.5.0.roswell。

**`tools/sandbox/smoke.lisp`:** 最初の版の 14 項目がすべて通った(下の表)。
後で次を足した。合わせて 30 項目がすべて通る(§5 の最後)。
- §2.7 の確認用のコンテナ(4 項目)
- 台本どおりの mission(7 項目)
- 契約を受け入れ条件にした mission(5 項目、4 部)

| 確かめたこと | 結果 |
|---|---|
| cl-mcp の応答 | initialize から 1.3 秒で応える |
| ツール | tools/list、repl-eval、`clhs-lookup` が動く |
| 作業ツリー | 書けて、作ったファイルの所有者はホストの利用者 |
| 書けないところ | root のファイルシステム、作業ツリーの外側(mission のディレクトリ)、保護した `tests/`、`.git` |
| ネットワーク | 外へ出られない |
| fixture | `load-system` が通り、`run-tests` が緑。`pool-kill-worker` の後の新しい worker でも緑(clean gate の経路) |
| 後始末 | 閉じたあと、コンテナは残らない |

最初のビルドでは、run-tests の 2 項目が落ちた。rove の reporter が焼き込まれておらず、読み取り専用の `/opt/clh/fasl` にコンパイルしようとしたためである。既定の一覧に足して直した(§2.1)。

**mission の dry run:**

- 条件は、`CL_HARNESS_ISOLATION=required` と `CLH_MISSION_DRY_RUN=1`。
- fixture は smoke の失敗テストで、`keep_api` がある。

結果:

- CLI は `;; isolation: docker (…)` と表示した。
- event log には、次のものが順に残った。
  1. 隔離の note(`read_only: [".git", "tests/"]`)
  2. サンドボックスの中での `load-system`
  3. 公開 API の取得(`repl-eval`)
  4. dry run の give-up
- 報告に `- isolation: docker (cl-harness-sandbox:latest, cl-mcp ffb8a96; network none, memory 4g, 4 cpus, 512 pids; read-only: .git, tests/)` の行がある。
- 終わったあと、`docker ps -a --filter label=cl-harness.sandbox=1` は空だった。

**smoke の 2 部と 3 部**(§2.7 を足した後):

- **確認用のコンテナ:** 作業ツリーには書けない。それでも、system は読み込め、テストは緑だった。
- **台本どおりの mission:** 赤のテスト、`lisp-patch-form`、緑のテスト、finish の順に返答を決めておいた。結果は次のとおり。
  - done になった。clean gate(テストと公開 API)が通り、新しいコンテナでの independent check も通った。
  - 修正は mission のブランチにコミットされた。project 自体の作業ツリーは変わらなかった。
  - コンテナは残らなかった。
  - 予算を 10 手にしたときは、緑の clean gate の後に予算切れで park になった。
    - ハーネス自身の手も予算に数えるからである。
    - `docs/improvement-backlog.md` の 2026-11-30 Phase 5 の節に記録した。P2c の 33 run では 0 件だった。
    - e7551a6 からは、governor が止める前に policy の stop gate(guided では clean gate)を通す。この形は done になる。単体テストで確かめたが、smoke では走らせていない。

**smoke の 4 部**(契約の道):

- **設定:** fixture 018(contract-clamp)の写しを git のプロジェクトにした。
  - 受け入れ条件は、テストと契約 `contract-clamp/src/main::clamp`(seed 42、200 試行)。
  - 範囲は `src/main.lisp`、保護は `tests/` と `specs/`、`isolation: "required"`。
- **結果:**
  - done になった。
  - clean gate の中に `clean-contracts: PASS` があった。契約は、サンドボックスの cl-mcp の cl-spec の群で走った。
  - 新しい読み取り専用のコンテナでの independent check の理由にも、`contracts: 1 verified` が出た。
  - 修正はブランチにコミットされ、コンテナは残らなかった。

**まだやっていないこと:**

- モデルを使った実走。endpoint は P2c / P3a / P3c の計測で埋まっている。
- 計測(sweep)の隔離。
