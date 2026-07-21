# linux.sh

Interactive setup script for fresh Linux machines (primarily Debian) and
macOS (Apple Silicon). A menu lets you install/configure each tool, so you
only set up what you want on a given box. On Linux it installs from upstream
releases; on macOS it installs via Homebrew.

## Options

The script currently prompts for:

- **micro** — install the [micro](https://micro-editor.github.io/) editor
- **micro theme** — set colorscheme to `simple` and clipboard to `terminal`
- **zellij** — install the [zellij](https://zellij.dev/) terminal multiplexer
- **zellij auto-start** — launch zellij on interactive shell start
- **yazi** — install the [yazi](https://yazi-rs.github.io/) file manager
- **yazi editor** — set yazi's `edit` opener to `$EDITOR` (falls back to micro)
- **aliastui** — install the aliastui shell-alias TUI editor (also adds
  `alias a='aliastui'`)
- **aliastui shell** — wire the `aliases` command into your shell rc

All shorthand aliases (`m`, `y`, …) live in one shared alias file
(`~/.bash_aliases` / `~/.zsh_aliases`) that the helper sources from your rc —
so they work whether or not you install aliastui. If you do install aliastui,
it edits that same file.

## Run it


```sh
bash <(curl -fsSL https://raw.githubusercontent.com/sIRwa2/Linux_Install_helper/main/setup.sh)
```

### Hosting it elsewhere

The `aliastui` and `zth` installs fetch their vendored scripts from a base URL,
`GITEA_BASE`, resolved in this order:

1. **From a clone** — copy this repo to another Gitea, clone it there, and run
   `./setup.sh`. The `aliastui`/`zth` installs use the copies vendored in the
   clone directly, so they need no network and work even if the origin host is
   unreachable. (The base URL is still auto-detected from `origin` as a
   fallback.)

   ```sh
   git clone http://<host>:<port>/<owner>/Linux_Install_helper
   cd Linux_Install_helper && ./setup.sh
   ```

2. **`curl | bash`** — a piped run can't detect its own source host, so pass it
   once via `GITEA_BASE` (reused for the vendored downloads):

   ```sh
   GITEA_BASE="http://<host>:<port>/<owner>/Linux_Install_helper/raw/branch/main"
   bash <(curl -fsSL "$GITEA_BASE/setup.sh")
   ```

3. **The built-in default**, if neither applies.

GitHub `origin` remotes are mapped to `raw.githubusercontent.com` automatically.
setup.sh prints which base it resolved on startup. If a download still fails
mid-run (host unreachable), it prints the failing URL and prompts for an
alternate base to retry from, rather than skipping the task silently.

## Run it on Alpine

Alpine works — `apk` is a supported package manager and the zellij / yazi
downloads already pull the musl builds — but a stock Alpine is missing two
things the script needs, and it won't install them for you:

- **bash** — the script (and `zth`) are bash, not POSIX `ash`. Alpine's
  default shell is BusyBox `ash`, so bash must be present.
- **curl** — every download task (micro, zellij, yazi, aliastui, zth) shells
  out to `curl`, which isn't installed by default.

Install both first, then run under bash:

```sh
apk add bash curl
bash <(curl -fsSL https://raw.githubusercontent.com/sIRwa2/Linux_Install_helper/main/setup.sh)
```

Alpine isn't Debian-like, so the script prints a "non-debian system" warning
and asks you to confirm before showing the menu — answer `y`. Everything else
(`jq`, `python3`, `unzip`) is installed on demand via `apk`.

## What it does

On run it:

1. Detects the OS and package manager (Homebrew on macOS; apt / dnf / pacman /
   zypper / apk on Linux).
2. Warns if not Debian-like (Linux) or not Apple Silicon (macOS).
3. Shows a menu — pick a tool, then install/configure it.

On macOS, micro / zellij / yazi are installed with `brew install` (no sudo);
shell additions go to `~/.zshrc` (the default macOS login shell) instead of
`~/.bashrc`.

Current tasks:

- **micro** — installs the [micro](https://micro-editor.github.io/) editor
  to `/usr/local/bin/micro` via the upstream installer (newer than Debian's
  apt package).
- **micro alias** — adds `alias m='micro'` to the shared alias file
  (`~/.bash_aliases` / `~/.zsh_aliases`) and ensures your rc sources that file.
  Idempotency keys on the `alias m=` line, not a comment, so it survives an
  aliastui save (which rewrites the file and strips comments). Migrates the
  old inline `# linux.sh: micro alias` rc block if present.
- **micro theme** — sets `colorscheme` to `simple` (built-in) and
  `clipboard` to `terminal` (so paste works over SSH/inside zellij) in
  `~/.config/micro/settings.json` without overwriting other keys. Installs
  `jq` if missing.
- **zellij** — installs the [zellij](https://zellij.dev/) terminal
  multiplexer to `/usr/local/bin/zellij` from the latest GitHub release
  (x86_64 and aarch64).
- **zellij auto-start** — appends a guarded block to `~/.bashrc` or
  `~/.zshrc` that launches zellij on interactive shell start. Set
  `ZELLIJ_AUTO_ATTACH=true` to reuse an existing session, or
  `ZELLIJ_AUTO_EXIT=true` to exit the shell when zellij detaches.
- **yazi** — installs the [yazi](https://yazi-rs.github.io/) file manager
  and its `ya` plugin CLI to `/usr/local/bin/` from the latest GitHub
  release (x86_64 and aarch64). Installs `unzip` if missing.
- **yazi editor** — writes a minimal `~/.config/yazi/yazi.toml` whose
  `[opener] edit` entry uses `${EDITOR:-micro} %s`, so opening a file
  with `e` in yazi launches micro (or `$EDITOR` if set). Also adds an
  `[open] prepend_rules` entry so folders use the built-in `open` (cd)
  opener instead of being passed to `$EDITOR`. Skipped if a
  hand-written `yazi.toml` already exists.
- **yazi alias** — adds a `y()` shell wrapper (a guarded block in the login
  rc, same mechanism as the zellij auto-start block). It runs yazi with
  `--cwd-file` and, on quit, `cd`s the parent shell into the last directory
  browsed. It must be a function rather than a plain alias for the `cd` to
  take effect, so it can't live in the shared alias file (aliastui strips
  non-alias lines); any old `alias y=yazi` there is removed so it can't
  shadow the function.
- **aliastui** — installs the single-file aliastui Python/curses TUI to
  `/usr/local/bin/aliastui`. The script (`aliastui.py`) is vendored in this
  repo and fetched from the helper's own raw URL. Installs `python3` if
  missing (curses is part of the stdlib); no Homebrew formula, so macOS
  installs the same way. On install it also adds `alias a='aliastui'` to the
  shared alias file (same mechanism as the micro alias); available as a
  standalone menu action too.
- **aliastui shell** — runs `aliastui install`, which adds an idempotent
  block to `~/.bashrc` / `~/.zshrc` defining the `aliases` command (opens
  the editor, then re-sources your alias file). If the helper already added
  its own `# linux.sh: source aliases` block, aliastui detects it and skips
  the duplicate startup `source` line, keeping only the `aliases` launcher.
  "Remove shell wiring" runs `aliastui uninstall` to strip that block.
- **zth** — installs `zth`, a Zellij theme switcher with live color previews,
  to `/usr/local/bin/zth` (from the zellij menu). Vendored in this repo like
  aliastui. See [Using zth](#using-zth).

## Using zth

`zth` switches your [zellij](https://zellij.dev/) theme, writing the `theme`
line in `~/.config/zellij/config.kdl` and live-reloading any running zellij so
the change is instant. It ships ~30 built-in themes, each shown with a preview
of its actual colors.

It needs an existing `~/.config/zellij/config.kdl` (install zellij first); it
exits with an error if none is found.

```sh
zth       # interactive picker
zth 12    # non-interactive: apply theme number 12 directly
```

In the interactive picker:

- **↑/↓** or **j/k** — scroll through themes (each previewed as large color
  blocks labelled bg / fg / accents)
- **Enter** — apply the highlighted theme live and keep the picker open, so you
  can keep browsing with it applied
- **q** / **Esc** — done

When output isn't an interactive terminal (piped), `NO_COLOR` is set, or the
terminal can't do the full-screen preview, `zth` falls back to a numbered list
with inline color swatches and prompts for a theme number.

## Adding a task

In `setup.sh`, write an idempotent function and call it from `main`:

```sh
install_git() {
  command -v git >/dev/null && { ok "git present"; return; }
  pkg_install git
}

# in main:
prompt_yn "install git?" y && install_git
```

Helpers available:

- `pkg_install pkg...` — installs via the detected manager (calls
  `pkg_update` once per run automatically).
- `pkg_update` — refresh package index (idempotent within a run).
- `prompt_yn "question" [y|n]` — yes/no prompt; second arg is the default.
- `info` / `ok` / `warn` / `err` / `step` — coloured output helpers.
- `$SUDO` — `sudo` when not root, empty when root.

## Updating

Edit `setup.sh`, commit, push — `main` is what `curl` sees.

```sh
git add setup.sh
git commit -m "add <task>"
git push
```

The aliastui TUI itself is vendored here as `aliastui.py` (this repo is its
source of truth). To change aliastui, edit `aliastui.py`, commit, and push —
the `install aliastui` task fetches it from this repo's raw URL.
