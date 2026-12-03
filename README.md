# markdown-style.nvim

treesitter の markdown の構文の上で、markdown を見たままに近い形で編集するための nvim のプラグイン。まだ実装はない。

- 見出しを、GitHub の markdown と同じ倍率で大きく描く。大きさを変えるのは、[neovim-gui](https://github.com/gitusp/neovim-gui) のように、文字の大きさを変えて描く約束に従う GUI の上だけである。
- TUI と、約束に従わない GUI では、大きさを変えず、飾りだけを付ける。
- render-markdown.nvim を置き換える。

## 文書

- [設計の草案](docs/design.md): 何を作るのか、GUI との約束、判断と測定。

## ライセンス

MIT。[LICENSE](LICENSE) を参照する。
