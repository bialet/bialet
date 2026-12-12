# Editor Support

The editor plugins live in the
[`bialet/bialet.vim`](https://github.com/bialet/bialet.vim) repository.

## VS Code

Install from the
[marketplace](https://marketplace.visualstudio.com/items?itemName=bialet.bialet-wren).

The extension is still basic (syntax highlighting only) — more features
(autocomplete, snippets, etc.) are planned.

![VS Code syntax highlighting](_static/vscode.png)

## Vim / Neovim

Install with [Plug](https://github.com/junegunn/vim-plug):

```vim
Plug 'bialet/bialet.vim'
```

![Neovim syntax highlighting](_static/neovim.png)

## Lite XL

From a clone of the repository, copy the plugin into your Lite XL plugins
directory:

```sh
cp lite-xl/language_bialet.lua ~/.config/lite-xl/plugins/
```

Restart Lite XL, or run `Core: Restart` from the command palette. The plugin
highlights `.wren` and `.bialet` files with the Bialet syntax and loads after
Lite XL's built-in Wren syntax, so it takes precedence for `.wren` files.

If you use the [Lite XL LSP plugin](https://github.com/lite-xl/lite-xl-lsp), also
copy `lite-xl/bialet_lsp.lua`. It registers `bialet-lsp` for both extensions and
does nothing when the LSP plugin is not installed:

```sh
cp lite-xl/bialet_lsp.lua ~/.config/lite-xl/plugins/
```

For how to run and configure the `bialet` binary, see
[Command Line Usage](usage.md).
