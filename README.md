# markdown-style.nvim

treesitter の markdown の構文の上で、markdown を見たままに近い形で編集するための nvim のプラグイン。今あるのは、見出しと、表と、mermaid のシーケンス図、フローチャート、状態遷移図と、区切り線と、リストの記号と、タスクのリストのチェックボックスと、リンクのアイコンと、画像である。

- 見出しを、GitHub の markdown と同じ倍率で大きく描く。大きさを変えるのは、[neovim-gui](https://github.com/gitusp/neovim-gui) のように、文字の大きさを変えて描く約束に従う GUI の上だけである。
- 見出しの `#` と、見出しの中の `**` などの記号を隠す。カーソルのある行では、すべてを見せ、拡大した見出しも 1 倍で描く。隠したときと同じ画面の行を空けておくので、カーソルが出入りしても、下の行は動かない。
- カーソルが外にあるパイプの表を、ソースの代わりに、罫線で囲んで描く。列は窓の幅に収め、入らないセルはセルの中で折り返す。どの列も最も広い文字の幅まで狭めても入らない表は、窓の右の端で切る。表が急にソースに戻るより、端で切れるほうが読みやすいからである。切る表では、列を 6 セルより狭くしない。切る表は狭めても窓に収まらず、文字が 1 行に 1 文字ずつ並んで読めなくなるだけだからである。セルの画像は、セルの中の、セルの文字の下に描く。画像は列の幅に収め、列の幅には画像の幅も数える。カーソルが表に入れば、その窓では表の全体をソースで見せる。insert モードでは、表のすぐ下の行のカーソルも、表に入ったものとする。
- カーソルが外にある mermaid のブロックの `sequenceDiagram`、`flowchart` と `graph`、`stateDiagram` と `stateDiagram-v2` を、ソースの代わりに、罫線の文字で描く。フローチャートと状態遷移図は、どの線も、どの辺がどの端をつなぐかが読めるように描き、長いラベルは語の境で折り返す。front matter の `title` は図の上に描く。カーソルがブロックに入れば、その窓ではブロックの全体をソースで見せる。描けない種類の図、プラグインが描かない構文、閉じていないブロックは、ソースのまま見せる。窓より広い図は、テキストを折り返して窓に入れる。図の全体が見えるからである。6 セルで折り返しても入らない図だけを、6 セルで折り返して描き、窓の右の端で切る。急にソースに戻るより、切れた図のほうが読みやすいからである。front matter の `title` も、窓の幅で折り返す。
- カーソルが外にある `---`、`***`、`___` などの区切り線を、ソースの代わりに、H1 と H2 の下と同じ `─` の罫線で、窓の右の端まで描く。引用の中の区切り線は `> ` を、リストの項目の中の区切り線は字下げを残し、その後ろから描く。カーソルがその行に入れば、その窓ではソースで見せる。setext の見出しの下線と、ファイルの先頭の front matter は描かない。
- `-` と `*` のリストの記号を、GitHub と同じく、深さで変わる点 (`•`、`◦`、`▪`) で描く。カーソルのある行の記号は、そのまま見せる。
- タスクのリストの `[ ]` と `[x]` を、チェックボックスのアイコンで描く。`-`、`+`、`*` の記号も隠し、番号は残す。アイコンを描くには、Nerd Font が要る。
- 段落、リストの項目、引用、見出しと、描いた表のセルのリンクの前に、render-markdown.nvim の既定と同じアイコンを描く。`http` で始まる行き先、メールの autolink、ほかのリンクで、アイコンが違う。見出しのアイコンは、見出しの文字と同じ大きさで描く。`<https://...>` のような autolink は、`<` と `>` を隠す。カーソルのある行と、カーソルのある表では、アイコンを描かずにソースを見せる。`[x]` だけの参照のリンクには、描かない。アイコンを描くには、Nerd Font が要る。
- 折り返したリストの項目の続きの行を、記号の後ろの、項目の文字の列から始める。
- 折り返した引用の行の続きの行を、引用の文字の列から始め、字下げに `>` を描く。
- `![](...)` と HTML の `<img>` の画像を、その行の下に描く。リストの項目と引用の中の画像は、項目と引用の文字の下から描き、引用の画像の左には `>` も描く。描いた表のセルの画像は、セルの中に描く。画像は、窓の幅と高さに収める。`<img>` の画像は、`width` と `height` の大きさにも収める。1 画素を 1 ポイントとし、`%` の `width` は、画像を置ける幅の割合とする。`require("markdown_style").show_image()` は、カーソルの下の画像を、自然な大きさで float に描く。プラグインは、これにキーを割り当てない。画像を描くには、neovim-gui のように画像の約束に従う GUI と、[image-preview.nvim](https://github.com/gitusp/image-preview.nvim) が要る。
- TUI と、約束に従わない GUI では、大きさを変えず、飾りだけを付ける。
- render-markdown.nvim を置き換える。

nvim 0.13 で動かす。markdown と markdown_inline の treesitter の parser を使う。どちらも nvim に入っている。

## 使い方

init.lua で `setup` を呼ぶ。lazy.nvim なら、次のように書く。

```lua
{
	"gitusp/markdown-style.nvim",
	main = "markdown_style",
	opts = {},
}
```

lazy.nvim を使わなければ、リポジトリを 'runtimepath' に入れて、次を呼ぶ。

```lua
require("markdown_style").setup()
```

- `setup` は、そのときに attach している UI から、約束に従う GUI があるかを確かめる。init.lua の中で呼べば、neovim-gui の属性を読める。読み込みを遅らせる設定は、まだ確かめていない。
- 画像を描くには、image-preview.nvim の `setup` も呼ぶ。どちらの `setup` を先に呼んでもよい。markdown の画像を置くのは、このプラグインである。image-preview.nvim は、画像のファイルを開いたバッファに画像を置き、GUI との画像のやりとりを受け持つ。API のない前の版の image-preview.nvim と組むと、このプラグインは画像を置かず、image-preview.nvim が置く。`cell_size` のない前の版と組むと、`<img>` の `width` と `height` の画素の値は使わない。
- 画像を描ける環境では、通常の Markdown バッファを窓に出すと、本文の HTTP と HTTPS の画像を自動で取得する。挿入中に入力した新しい URL は、normal モードに戻ってから取得する。'buftype' を `nofile` などに変えると画像を外し、空に戻すと現在の本文から読み直す。
- テストで使う [image-preview.nvim の取得処理](https://github.com/gitusp/image-preview.nvim/blob/abd06ea/lua/image_preview/remote.lua#L40-L65) は、curl の最初の引数に [`--disable`](https://curl.se/docs/manpage.html#-q) を渡し、既定の設定ファイルを読ませない。URL 自体は curl にそのまま渡る。パスワードやトークンを含む URL は本文に書かない。環境変数で指定したプロキシは使われることがある。
- 相対パスは Markdown ファイルのあるディレクトリを基準にする。無名のバッファでは、それを表示する窓の作業ディレクトリが基準になる。同じ無名のバッファを複数の窓に出したときは、現在の窓で選んだ参照先を共有する。本文と `show_image()` は同じ画像を使う。
- プラグインは、markdown の窓の 'conceallevel' を 2 にする。'concealcursor' は変えない。'conceallevel' を 2 より小さくした窓では、表と、mermaid の図と、区切り線をソースで見せる。
- 'breakindent' も入れ、'breakindentopt' に `list:-1` を足す。折り返したリストの項目の続きの行が、項目の文字の下から始まるようにするためである。'breakindentopt' にすでに `list` の項目があれば、足さない。
- バッファの 'formatlistpat' が `> x` の行に合わなければ、`>` で始まる引用の行の項目を、後ろに足す。折り返した引用の行の続きの行が、引用の文字の下から始まるようにするためである。試した 23 の形の行のうち、`gq` の整形が変わったのは、リストの項目の 1 行目から始まる引用 (`- > x`) だけである ([設計の草案](docs/design.md#折り返した引用))。
- バッファが markdown でなくなれば、そのときにバッファを出している窓と、バッファの、これらの値を、プラグインが変える前の値に戻す。プラグインが変えた後に使う人が変えた値は、そのまま残す。
- `show_image()` は、カーソルの下の画像を、自然な大きさで、エディタの中央の float に描く。`<img>` の `width` や狭い窓で小さく見える画像の、元の大きさを見るためである。カーソルが動くと閉じる。カーソルが画像の上にあれば真を、なければ偽を返す。GUI がまだ画像を持たなければ、float を開かずに理由を知らせ、真を返す。
- プラグインは、`show_image()` にキーを割り当てない。好きなキーに割り当てる。たとえば、markdown のバッファの `K` に割り当てる。画像の外では、hover のできる LSP の client があれば hover を、なければ組み込みの `K` を動かす。

```lua
vim.api.nvim_create_autocmd("FileType", {
	pattern = "markdown",
	callback = function(args)
		vim.keymap.set("n", "K", function()
			if require("markdown_style").show_image() then
				return
			elseif vim.lsp.get_clients({ bufnr = 0, method = "textDocument/hover" })[1] then
				vim.lsp.buf.hover()
			else
				vim.cmd("normal! K")
			end
		end, { buffer = args.buf })
	end,
})
```

見出しの飾り、表と図と区切り線の線、リストの点、チェックボックスとリンクのアイコンの色は、次のハイライトのグループで変えられる。

| グループ | 既定 |
|---|---|
| `MarkdownStyleH1` から `MarkdownStyleH5` | bold |
| `MarkdownStyleH6` | bold と `Comment` の前景色 |
| `MarkdownStyleRule` | `WinSeparator` への link。H1 と H2 の下の罫線と、区切り線と、表の罫線 |
| `MarkdownStyleMermaidRule` | `Comment` への link。mermaid の図の線 |
| `MarkdownStyleBullet` | `@markup.list` への link。リストの点 |
| `MarkdownStyleUnchecked` | `@markup.list.unchecked` への link。`[ ]` のアイコン |
| `MarkdownStyleChecked` | `@markup.list.checked` への link。`[x]` のアイコン |
| `MarkdownStyleLink` | `@markup.link.label` への link。リンクの前のアイコン |

## テスト

nvim と python3 があれば、次のコマンドで全部のシナリオを動かせる。

```sh
python3 tests/run.py
```

シナリオの名前を渡すと、そのシナリオだけを動かす。`--show` を付けると、各手順の後の画面を表示する。テストは nvim を `--clean -n -i NONE` で起動し、終われば止める。

テストの nvim は、image-preview.nvim も読み込む。初めて動かすときに、`tests/deps` に固定したコミットを clone する。git とネットワークが要る。環境変数 `IMAGE_PREVIEW_NVIM` に image-preview.nvim のチェックアウトのパスを渡すと、clone せずに、そのチェックアウトを読み込む。

`python3 tests/bench.py` は、大きいファイルで、文字を打ってから描かれるまでの時間を、プラグインのある nvim とない nvim で測る。リストのある 5000 行のファイルと、300 行の表のファイルを使う。

`python3 tests/updates.py --base /path/to/checkout` は、5,000 行の文書を縦に分割したときと、300 行の表で 100 回使う画像を GUI が読み終えたときの最初の描画を比べる。各版を交互に 5 回動かし、画面と画像の配置が一致するかも確かめる。`--base` を省くと作業中の版だけを測る。

`nvim -l tests/documentfuzz.lua` は、見出し、リンク、複数行の画像、表、コードブロックを含む文書を編集する。1〜4 回の編集をまとめて反映するたびに、差分更新した索引を全文から作った索引と比べる。

`nvim -l tests/cache.lua` は、表と図のキャッシュの件数と容量の上限、図のラベルを編集した後の描画を確かめる。

`python3 tests/fuzz.py` は、見出しとリストとリンクのあるバッファに無作為な編集を打つ。編集のたびに、プラグインの印とリンクのアイコンが、同じ文字を新しいバッファで開いたときと同じかを確かめる。

`nvim -l tests/mermaid.lua [--width N] [--time] FILE...` は、`.mmd` のファイルの図と、`.md` のファイルの mermaid のブロックの図を、プラグインと同じ描くモジュールで、文字で表示する。`--width` を付けると、プラグインと同じく、図を N セルに入れて描く。図の幅と行の数も表示する。front matter の `title` は表示しない。描けない図は `(source)` と、分かれば理由を表示する。`--time` は、最初の描画と、その後の描画の時間を表示する。

`nvim -l tests/graphfuzz.lua` は、無作為なフローチャートと状態遷移図を描き、描いた図を文字から辺に読み直して、ソースの辺と同じかを確かめる。`--limit N` を付けると、ラベルを N セルで折り返して描く。

## 文書

- [設計の草案](docs/design.md): 何を作るのか、GUI との約束、判断と測定。

## ライセンス

MIT。[LICENSE](LICENSE) を参照する。
