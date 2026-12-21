# markdown-style.nvim

treesitter の markdown の構文の上で、markdown を見たままに近い形で編集するための nvim のプラグイン。今あるのは、見出しと、表と、mermaid のシーケンス図、フローチャート、状態遷移図と、区切り線と、リストの記号と、タスクのリストのチェックボックスと、リンクのアイコンと、画像である。

- 見出しを、GitHub の markdown と同じ倍率で大きく描く。大きさを変えるのは、[neovim-gui](https://github.com/gitusp/neovim-gui) のように、文字の大きさを変えて描く約束の版 2 に従う GUI の上だけである。
- 見出しの `#` と、見出しの中の `**` などの記号を隠す。カーソルのある行では、すべてを見せ、拡大した見出しも 1 倍で描く。
- どの行も、カーソルが出入りしても、同じ数の画面の行を使う。隠した形と見せた形のうち、短いほうの後ろに空の行を足す。そのため、カーソルが出入りしても、下の行は動かない。
- プラグインが足す画面の行 (見出しの下の空き、罫線、描いた表と図、画像) は、どれも、その行を折り返した行である。nvim は、その行を普通の折り返した行と同じに送るので、プラグインは窓の view を書かない。
- カーソルが外にあるパイプの表を、ソースの代わりに、罫線で囲んで描く。列は窓の幅に収め、入らないセルはセルの中で折り返す。どの列も最も広い文字の幅まで狭めても入らない表は、窓の右の端で切る。表が急にソースに戻るより、端で切れるほうが読みやすいからである。切る表では、列を 6 セルより狭くしない。切る表は狭めても窓に収まらず、文字が 1 行に 1 文字ずつ並んで読めなくなるだけだからである。本文の行の間には線を引かない。表の上の線は、表のすぐ上の空行に描く。すぐ上に空行がなければ、上の線は描かない。セルの画像は、セルの中の、セルの文字の下に描く。画像は列の幅に収め、列の幅には画像の幅も数える。カーソルが表に入れば、その窓では表の全体を、描いたときと同じ行にソースで見せ、セルの画像はソースの行の下に横に並べる。見出しの行のソースは、描いた見出しと同じ画面の行に見える。insert モードでは、表のすぐ下の行のカーソルも、表に入ったものとする。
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
- 見出しを大きく描くには、`neovim_gui_scale` を `"2"` で知らせる GUI が要る。neovim-gui は、コミット 7b41553 (feat/scale-contract-v2) から `"2"` を知らせる。`"1"` を知らせる前の neovim-gui では、このプラグインは飾りだけを付ける。拡大した文字の下半分を描く予約行を、版 1 は文字の上に、版 2 は文字の下に置くからである。
- nvim 0.13 が要る。窓ごとの namespace に `nvim__ns_set` を使う。
- 画像を描くには、image-preview.nvim の `setup` も呼ぶ。どちらの `setup` を先に呼んでもよい。ただし、image-preview.nvim の `setup` は、markdown を窓に出す前に呼ぶ。このプラグインは、image-preview.nvim を読み込まない。読み込みを遅らせる設定では、画像が出ないことがある。markdown の画像を置くのは、このプラグインである。image-preview.nvim は、画像のファイルを開いたバッファに画像を置き、GUI との画像のやりとりを受け持つ。API のない前の版の image-preview.nvim と組むと、このプラグインは画像を置かず、image-preview.nvim が置く。`cell_size` のない前の版と組むと、`<img>` の `width` と `height` の画素の値は使わない。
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

`setup` の `opts` が持つ項目は、`keymaps` だけである。

| 項目 | 既定 | 意味 |
|---|---|---|
| `keymaps` | `true` | markdown のバッファの normal、Visual、Operator-pending のモードに、`gj` と `gk` を割り当てる。nvim の `gj` は、見出しの下の空きや罫線のような、文字のない画面の行の手前で止まる。割り当てた `gj` と `gk` は、その行を越えて、次の画面の行か次の行に動く。`false` なら、割り当てない |

```lua
require("markdown_style").setup({ keymaps = false })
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

## 既知の制限

- 'smoothscroll' の窓で、拡大した見出しのすぐ下の行が長いと、`<C-e>` と `<C-y>` が見出しで止まることがある。見出しの下の空きの行に文字がなく、nvim はそこにカーソルを置かないからである。止まる窓は、`tests/stallband.lua` が数える。
- 窓の下の端で切れた見出しは、文字の上の半分だけが見える。
- 'showbreak' か 'breakindent' の字下げのある窓では、拡大した見出しに `j` や `k` で入ったカーソルが、その幅だけ違う文字に来ることがある。
- 隠すものがあり、窓の幅の近くで折り返す行の下に、空の行が見える。カーソルが出入りしても、下の行を動かさないためである。
- nvim 0.13 の treesitter は、編集の後に、木の一部を parse し直さないことがある。その行の `**` などは隠れない。
- 300 行の表の中で打つと、前の版より 4 ms から 10 ms ほど遅い。大きな mermaid の図を 2 つ目の窓が描いているときに、図のソースを打つと、前の版より 3 ms から 8 ms ほど遅い。どちらも、差は 1 フレームより短い。

ほかの制限は、[設計の草案の既知の制限](docs/design.md#既知の制限) にある。

## テスト

nvim と python3 があれば、次のコマンドで全部のシナリオを動かせる。

```sh
python3 tests/run.py
```

シナリオの名前を渡すと、そのシナリオだけを動かす。`--show` を付けると、各手順の後の画面を表示する。テストは nvim を `--clean -n -i NONE` で起動し、終われば止める。

テストの nvim は、image-preview.nvim も読み込む。初めて動かすときに、`tests/deps` に固定したコミットを clone する。git とネットワークが要る。環境変数 `IMAGE_PREVIEW_NVIM` に image-preview.nvim のチェックアウトのパスを渡すと、clone せずに、そのチェックアウトを読み込む。

テストの偽の GUI は、約束の版 2 に従う。

`python3 tests/bakeoff.py` は、使う人に見えるものだけで、プラグインを確かめる。送る、歩く、編集する、文字の幅を変えるの各場面で、画面を監査し、新しく開いた nvim と比べる。`--docs` を付けると、この README と設計の草案を送って歩く。

`python3 tests/screenfuzz.py` は、無作為な行と窓の設定で、プラグインが数える折り返しを、nvim の画面と比べる。

`python3 tests/measure.py` は、nvim がカーソルの行を測るその時の行の高さが、落ち着いた後の高さと同じかを確かめる。

`python3 tests/scrollsweep.py` は、'smoothscroll' の 48 の窓で、1 行目の見出しを `<C-e>` で送り、`<C-y>` で戻す。`tests/stallband.lua` の帯に入る窓の止まりは、失敗としない。

`python3 tests/bench.py` は、大きいファイルで、文字を打ってから描かれるまでの時間を、プラグインのある nvim とない nvim で測る。リストのある 5000 行のファイルと、300 行の表のファイルを使う。

`python3 tests/splitfuzz.py` は、同じバッファを幅の違う 2 つの窓に出して無作為な編集を打つ。編集のたびに、もう 1 つの窓の印が、同じ大きさで開いた新しい浮いた窓と同じかを確かめる。

`python3 tests/updates.py --base /path/to/checkout` は、5,000 行の文書を縦に分割したときと、300 行の表で 100 回使う画像を GUI が読み終えたときの最初の描画を比べる。各版を交互に 5 回動かし、画面と画像の配置が一致するかも確かめる。`--base` を省くと作業中の版だけを測る。

`python3 tests/fuzz.py` は、見出しとリストとリンクのあるバッファに無作為な編集を打つ。編集のたびに、プラグインの印とリンクのアイコンが、同じ文字を新しいバッファで開いたときと同じかを確かめる。

`nvim -l tests/mermaid.lua [--width N] [--time] FILE...` は、`.mmd` のファイルの図と、`.md` のファイルの mermaid のブロックの図を、プラグインと同じ描くモジュールで、文字で表示する。`--width` を付けると、プラグインと同じく、図を N セルに入れて描く。図の幅と行の数も表示する。front matter の `title` は表示しない。描けない図は `(source)` と、分かれば理由を表示する。`--time` は、最初の描画と、その後の描画の時間を表示する。

`nvim -l tests/graphfuzz.lua` は、無作為なフローチャートと状態遷移図を描き、描いた図を文字から辺に読み直して、ソースの辺と同じかを確かめる。`--limit N` を付けると、ラベルを N セルで折り返して描く。

## 文書

- [設計の草案](docs/design.md): 何を作るのか、GUI との約束、判断と測定。

## ライセンス

MIT。[LICENSE](LICENSE) を参照する。
