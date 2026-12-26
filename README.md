# dotfiles

My Neovim (LazyVim), tmux and Ghostty configs for macOS and Linux, plus two Claude Code hooks that put Claude's edits
in front of you in Neovim before they land.

## Install

Move your current configs aside first; nothing that exists is replaced:

```sh
for name in nvim tmux ghostty; do
  [ -e ~/.config/$name ] && mv ~/.config/$name ~/.config/$name.bak
done
```

Clone, then run the target for your system. It installs the programs and links the configs:

```sh
git clone https://github.com/kareempaes/dotfiles ~/development/dotfiles
cd ~/development/dotfiles
make macos    # or: make linux
```

**`make macos`** needs [Homebrew](https://brew.sh) and Apple's command line tools (`xcode-select --install`). It
installs Neovim, tmux, ripgrep, fd and Ghostty with `brew`.

**`make linux`** is for Linux Mint and Ubuntu on X11, and needs `sudo apt install git make` first. It asks for your
password and installs tmux, ripgrep, fd, xclip, a C compiler and a sound player with `apt`, then Neovim's own build
into `/opt` (linked as `/usr/local/bin/nvim`), because the one in `apt` is too old. Ghostty is installed only where
`apt` has it (Ubuntu 26.04 and later); otherwise see [its install page](https://ghostty.org/docs/install/binary), or
use tmux and Neovim in the terminal you have. This target is new and has not been run on a real machine yet.

Both end with `./install.sh macos` or `./install.sh linux`, which you can run alone when the programs are already
there. It symlinks `nvim`, `tmux` and `ghostty` into `~/.config` and the two hooks into `~/.claude/hooks`, and links
that system's own files as `tmux/os.conf` and `ghostty/os`:

| | macOS | Linux |
| --- | --- | --- |
| `tmux/macos.conf`, `tmux/linux.conf` | `y` yanks to `pbcopy` | `y` yanks to `xclip` |
| `ghostty/macos`, `ghostty/linux` | Option sends Alt; `Cmd+,` opens the config | `Ctrl+,` opens the config |

Everything else is shared. The first `nvim` start installs the plugins at the commits pinned in
`nvim/lazy-lock.json`; if you used Neovim before, moving `~/.local/share/nvim` aside as well gives them a clean start.

Also needed:

- Claude Code, logged in, for the edit review. `<leader>ak` and the review side chat run it too (`claude -p`), on
  that login.
- Optional: Neovim downloads its language servers and formatters by itself on first start, and many of them need Node
  or Go to install; `<leader>gg` opens `lazygit`. The editor works without all three (`brew install node go lazygit`
  on macOS).

On macOS, Ghostty also reads `~/Library/Application Support/com.mitchellh.ghostty/config.ghostty` after this config;
leave that file empty.

## Neovim on a server

`nssh` opens Neovim on a server with this config. It needs Ubuntu, Debian or Linux Mint and internet access there:

```sh
nssh user@server            # or a name from ~/.ssh/config
nssh user@server notes.md   # paths start at your home folder there
```

The first time, it installs the packages Neovim needs with `apt` (it asks, and may want your password there), then
Neovim and the plugins in your own folders, about 750 MB with the language tools. A Neovim setup that is already
there is left alone. Every run sends your config as it is here. Language tools that need Node, Go or Python are left
out until the server has them. What you yank there also lands in your own clipboard. `install.sh` links the command
into `~/.local/bin`, which has to be on your `PATH`.

To remove it, on the server:

```sh
rm -rf ~/.local/nssh ~/.config/nssh ~/.local/share/nssh ~/.local/state/nssh ~/.cache/nssh
```

## Update and remove

The symlinks point into the clone, so `git pull` there updates everything: restart Neovim and Ghostty, and reload
tmux with `C-a r`.

To remove it, delete the links (the clone is untouched) and move your `.bak` configs back:

```sh
rm ~/.config/nvim ~/.config/tmux ~/.config/ghostty ~/.claude/hooks/review.py ~/.claude/hooks/typein.sh ~/.local/bin/nssh
```

If you set up the edit review, also take its two entries out of `~/.claude/settings.json`.

## Reviewing Claude Code's edits in Neovim

1. Merge `claude/settings.example.json` into `~/.claude/settings.json`.
2. Append `claude/instructions.md` to `~/.claude/CLAUDE.md`, so Claude knows what a rejection means.
3. Start Neovim in the project directory and Claude Code in another tmux pane.

Each Edit or Write then waits, drawn inline in the buffer, until you decide:

| Key | Action |
| --- | --- |
| `]c` / `[c` | next / previous hunk |
| `<leader>ay` / `<leader>an` | accept / reject the hunk in focus |
| `<leader>au` | undo that decision |
| `ga` | accept everything still undecided |
| `gr` | reject the whole edit, with an optional reason |
| `<leader>ai` | show Claude's reason for the edit |
| `<leader>ae` | side chat that revises the proposal |
| `<leader>aA` | toggle auto-accept ("review: auto" in the statusline) |

A Bash command cannot be previewed, so its changes are reviewed right after it ran, with the same keys: each file it
added, changed or deleted in the git repository is drawn against its state before the command, and Claude waits.
Accepting keeps what is on disk; rejecting, whole or per hunk, writes the old text back and tells Claude. Commands
that commit, check out or pull are not reviewed, nor are binary files; after a command that touched many files,
`<leader>aA` then `ga` lets the rest through. For this review alone, register only the `Bash` matchers.

With no Neovim open on the file's directory, edits go through Claude Code's normal flow. `<leader>ak` asks Claude to
change the selected lines and shows the result through the same review.

## Keys

tmux (prefix `C-a`): `|` and `-` split in the current directory, `h` `j` `k` `l` move between panes, `H` `J` `K` `L`
resize, `r` reloads the config; copy mode uses vi keys (`v` selects, `y` yanks to the clipboard).

Ghostty: `Cmd+,` (macOS) or `Ctrl+,` (Linux) opens its config in Neovim.

Neovim, on top of LazyVim's defaults (`nvim/lua/config/keymaps.lua`); Option is Alt on Linux:

| Key | Action |
| --- | --- |
| Option+Left / Right | word back / forward |
| Option+Up / Down | previous / next statement |
| Option+Shift+arrows | select by word or line |
| Option+A / Option+; | start / end of the line, with Shift they select |
| Option+Shift+[ / ] | previous / next buffer |
| Option+1..9 | go to buffer N |
| Option+P, Option+E, Option+O | find files, explorer, LSP symbols |
| Option+Shift+F, Option+Shift+H | grep, search and replace |
| Option+S, Option+W | save, close buffer |
| Option+/, Option+. | toggle comment, code action |
| Option+` | terminal |
