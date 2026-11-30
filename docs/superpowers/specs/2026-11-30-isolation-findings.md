# Phase 5 隔離 — この host での実測と選択肢

日付: 2026-11-30
状態: 決定。ユーザーの判断(U4、2026-11-30)で **B(docker の専用イメージ)** になった。
実装と実地の確認は `2026-11-30-sandbox-design.md` にある。§2 の推奨 A と §3 の形は、判断の前の記録として残す。
上位文書: `2026-11-29-practical-readiness-roadmap-design.md` Phase 5。

## 0. 目的

worker は LLM が書いたコードをそのまま実行する(`repl-eval`、テスト、ロード)。放置して回すには、次が要る。

- 作業ツリー以外に書けない。
- ネットワークに出られない。
- 資源(メモリ、プロセス数)に上限がある。

作業ツリーは Phase 3c で mission ごとの git worktree になった(I4)。残りは、cl-mcp の stdio サーバー(と、その worker プール)を閉じ込めることである。

## 1. 実測(2026-11-30、Ubuntu 24.04、kernel 6.8、docker 29.1.3、bubblewrap 0.9.0)

**bwrap は使えない(この設定のまま):**

- `kernel.apparmor_restrict_unprivileged_userns = 1`。AppArmor のプロファイルを持たないプロセスの user namespace は制限される。bwrap(setuid ではない)のプロファイルは無い。
- `bwrap --ro-bind / / ... -- ros run ...` は `setting up uid map: Permission denied` で起動しない。
- `--unshare-net` を付けると `loopback: Failed RTM_NEWADDR: Operation not permitted` で失敗する。
- bwrap 0.9.0 には `--overlay-src` / `--tmp-overlay` が無い(0.10 で追加)。FASL キャッシュに捨てられる書き込み層を重ねられない。

**docker は動くが、ホストのツリーをそのまま使えない:**

- 利用者は docker グループにいる(他のプロジェクトのコンテナが稼働中。触らない)。
- ホストの `~/.roswell`(19 GB)と FASL キャッシュ(6.4 GB)を読み取り専用でマウントし、`--network none` で起動した。結果:
  - `ros`(linuxbrew のビルド)は Debian の基底イメージで segfault(exit 139)。
  - 素の SBCL(`~/.roswell/impls/.../sbcl-bin/2.5.0`)は動く。
  - roswell の quicklisp(`~/.roswell/lisp/quicklisp/setup.lisp`)は local-init が `ROSWELL` パッケージを要求するので、roswell の init なしには読めない。
  - roswell の init を読むと `:ros.init` が立つ。そうすると cl-mcp は worker を `ros` で起動しようとする(`%roswell-p`)。その `ros` がコンテナでは動かない。
- 結論: ホストの roswell 環境をコンテナで使い回すことはできない。docker で行くなら、専用のイメージ(SBCL・quicklisp・cl-mcp・プロジェクトの依存)を Dockerfile から作る必要がある。

## 2. 選択肢

| | A. bwrap + AppArmor プロファイル | B. docker の専用イメージ | C. 隔離なし(現状) |
|---|---|---|---|
| 必要な操作 | `/etc/apparmor.d/` に bwrap 用プロファイルを置き、`apparmor_parser -r` を一度実行する(sudo) | Dockerfile をビルドする(ビルド時にネットワークで quicklisp と依存を取得。数 GB) | なし |
| ファイル | `/` を読み取り専用、worktree・`/tmp`・mission 用の FASL 出力先だけ書き込み可 | コンテナの層は捨てられる。worktree だけを書き込み可でマウント | 利用者の権限で何でも書ける |
| ネットワーク | `--unshare-net`(loopback のみ。cl-mcp の worker 接続は localhost なので動く) | `--network none` | 出られる |
| 資源の上限 | `systemd-run --user --scope -p MemoryMax=… -p TasksMax=…` | `--memory --cpus --pids-limit` | なし |
| 依存 | ホストのものをそのまま使う(同じパス、コンパイル済みの FASL) | イメージに焼き込む。プロジェクトごとに依存が違うので、作り直しが要る | — |
| 起動の重さ | ほぼ今と同じ | イメージ作成が重い。起動は速い | — |

**推奨: A。**

- この host では、変更がプロファイル 1 つで済む。
- ホストの roswell 環境と FASL キャッシュをそのまま使える。読み取り専用で使えるので、キャッシュを汚さない。
- プロジェクトの FASL だけを、`ASDF_OUTPUT_TRANSLATIONS` で mission ごとの書き込み先に逃がせばよい。
- B は CI や他の host 向けに後で足せる。

## 3. A の形(判断が出たら実装する)

- **`sandboxed-stdio-command`:** cl-mcp の stdio コマンドを bwrap で包む。
  ```
  bwrap --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp \
        --bind <worktree> <worktree> --bind <fasl-dir> <fasl-dir> \
        --unshare-net --die-with-parent --new-session -- \
    env MCP_PROJECT_ROOT=<worktree> \
        ASDF_OUTPUT_TRANSLATIONS='(:output-translations ("<worktree>" "<fasl-dir>") :inherit-configuration)' \
        ros run -s cl-mcp -e '(cl-mcp:run :transport :stdio)'
  ```
- **事前チェック:** mission の前に `bwrap --unshare-net true` が通るか確かめる。通らなければ、隔離なしで走るか止まるかを spec(`isolation: "required" | "preferred" | "none"`)で選ぶ。報告には、実際の隔離の状態を書く。
- **書き込み先:** event log と報告は、ハーネスの側(サンドボックスの外)で書く。

## 4. 判断してほしいこと(U4 の見直し)

1. A のために、bwrap 用の AppArmor プロファイルを置いてよいか(sudo で一度だけ)。
2. それとも B(docker の専用イメージ)にするか。
3. それとも、隔離は当面 C(なし)のままで、Phase 6 などを先に進めるか。
