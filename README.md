# linux.sh

Interactive setup script for fresh Linux machines (primarily Debian) and
macOS (Apple Silicon). One checkbox screen lists every install and config
task, you tick what you want, and it applies the lot in a single pass. On
Linux it installs from upstream releases; on macOS it installs via Homebrew.

```
╭─ linux setup ──────────────────────── 12 selected ─╮
│ debian · apt · bash                                │
│                                                    │
│  micro · editor                           missing  │
│    [×] install / update                            │
│    [×] colorscheme · clipboard            not set  │
│    [×] alias  m → micro                   not set  │
│                                                    │
│  zellij · multiplexer                     missing  │
│    [×] install / update                            │
│    [×] rebind Ctrl+q/s → Ctrl+Shift       not set  │
│    [×] zth · theme switcher               missing  │
│        auto-start:                                 │
│        (×) off                                     │
│        ( ) resume last session                     │
│        ( ) fresh session each shell                │
│                                                    ▾
│ space toggle · a all · n none · enter install · q  │
╰────────────────────────────────────────────────────╯
```

Two kinds of toggle, told apart by shape and colour: `[×]` checkboxes in
magenta are things to *do*, and `(×)` radios in cyan are a setting's current
*choice*. The green/yellow labels down the right are state, never actions —
so nothing on the row shares a colour with something it doesn't share a
meaning with.

The panel is centered and sized to 60% of the terminal (width exactly; height
is a floor, so a long list grows instead of scrolling needlessly). Override
with `LINUXHELPER_WIDTH` / `LINUXHELPER_HEIGHT`.

## Keys

| key | action |
| --- | --- |
| `↑` `↓` / `k` `j` | move (group headers are rows; radio headings are skipped) |
| `space` | tick the row — on a group header, that group's checkboxes |
| `a` / `n` | tick everything / nothing |
| `r` | back to the recommended set |
| `u` | check installed tools for updates, and tick the ones behind |
| `g` / `G`, `PgUp` / `PgDn` | jump to top / bottom, page |
| `enter` | apply the ticked tasks |
| `q` / `Esc` | quit without changing anything |

It opens with the recommended set pre-ticked: everything not already done.
Rows carry their current state (`installed` / `missing`, `configured` /
`not set`), so a machine that's fully set up opens with nothing ticked.

Two details worth knowing:

- **Auto-start rows are radio buttons**, not checkboxes — a shell can't both
  resume the last zellij session and start a fresh one. They sit indented under
  their setting's name, open on the machine's current choice, and only do
  anything if you move them. Same for aliastui's shell wiring. `space` on a
  group header ticks that group's checkboxes and leaves its radios alone.
- **Ticking a config row pulls in its install** when the tool is missing (you
  can't set micro's colorscheme without micro), but not when it's already
  installed — so it won't trigger a pointless re-download.

### Checking for updates (`u`)

`u` asks each installed tool whether it's behind and ticks the ones that are,
so `u` then `enter` updates everything out of date:

```
╭─ linux setup ──────────────────────────── 6 selected ─╮
│ 3 update(s) available — ticked for install            │
│                                                       │
│  micro · editor                            installed  │
│    [×] install / update                     → 2.0.15  │
│    [ ] colorscheme · clipboard            configured  │
│                                                       │
│  zellij · multiplexer                      installed  │
│    [×] install / update                     → 0.44.3  │
```

Rows show `→ <version>` when a newer release exists, `up to date`, or
`not checked` if the lookup failed. The lookups run concurrently and each is
capped at 8 seconds, so a slow mirror can't stall the panel; any key stops the
check early. Tools that aren't installed yet are skipped — they're already
ticked as missing.

Where it looks, per tool:

- **micro / zellij / yazi** — the GitHub `releases/latest` redirect, compared
  against the installed version. No API token, and nothing to rate-limit.
  On macOS, `brew outdated` instead.
- **aliastui / zth** — these are vendored single files, so "newer" means the
  copy this run would install differs from the one you have. From a clone
  that's the file next to `setup.sh`; otherwise the one at `GITEA_BASE`.

`setup.sh --checks` prints the recipe table the picker runs. The table lives in
`setup.sh` so the picker holds no knowledge of where upstream is, and the
installed versions are resolved there too — before curses starts, because
`yazi --version` writes terminal queries straight to `/dev/tty` and would
otherwise scribble over the panel.

## Options

The tasks on offer:

- **micro** — install the [micro](https://micro-editor.github.io/) editor
- **micro theme** — set colorscheme to `simple` and clipboard to `terminal`
- **zellij** — install the [zellij](https://zellij.dev/) terminal multiplexer
- **zellij keybinds** — move `Ctrl+q`/`Ctrl+s` to `Ctrl+Shift`
- **zellij auto-start** — launch zellij on interactive shell start
- **zth** — zellij theme switcher with live previews
- **yazi** — install the [yazi](https://yazi-rs.github.io/) file manager
- **yazi editor** — set yazi's `edit` opener to `$EDITOR` (falls back to micro)
- **yazi alias** — `y` wrapper that cd's to yazi's last directory on quit
- **aliastui** — install the aliastui shell-alias TUI editor
- **rerun alias** — `lh` re-runs this setup and reloads your aliases on exit
- **aliastui shell** — wire the `aliases` command into your shell rc

Each tool's **install / update** row does both: it installs when missing, and
fetches the latest release when already present (`brew upgrade` on macOS).

All shorthand aliases (`m`, `y`, …) live in one shared alias file
(`~/.bash_aliases` / `~/.zsh_aliases`) that the helper sources from your rc —
so they work whether or not you install aliastui. If you do install aliastui,
it edits that same file.

## Run it


```sh
bash <(curl -fsSL https://raw.githubusercontent.com/sIRwa2/linuxhelper/main/setup.sh)
```

### Without the TUI

```sh
./setup.sh --list-tasks          # the task ids
./setup.sh --state               # each id with 'done' or 'todo'
./setup.sh --checks              # the update-check recipes behind the 'u' key
./setup.sh --run micro.install micro.alias
./setup.sh --all                 # everything except the auto-start radios
```

`--run` exits non-zero if any task fails, so it's safe to drive from a script.

The picker needs `python3` (curses is stdlib — no pip packages) and a terminal;
without either, `setup.sh` falls back to a plain numbered list on its own. It
also falls back rather than failing when the terminal can't run curses at all.

One case worth knowing about: curses needs a terminfo entry for `$TERM` on the
machine it runs on, and terminals that ship their own (kitty's `xterm-kitty`,
ghostty's `xterm-ghostty`) usually aren't in a server's terminfo database — so
SSHing in from one used to be enough to break it. Both TUIs here (the picker and
`aliastui`) now retry with a generic entry — `xterm-256color`, `xterm`, `vt100`,
`ansi` — before giving up, and a terminal that genuinely can't do full-screen
output (`TERM=dumb`) gets a one-line explanation instead of a blank screen.

If you'd rather fix it properly at the source, either install the entry on the
server or copy yours over:

```sh
apt-get install -y ncurses-term          # on the server
infocmp -x | ssh server 'tic -x -'       # or push your own entry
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
bash <(curl -fsSL https://raw.githubusercontent.com/sIRwa2/linuxhelper/main/setup.sh)
```

Alpine isn't Debian-like, so the script prints a "non-debian system" warning
and asks you to confirm before showing the task list — answer `y`. Everything
else (`jq`, `python3`, `unzip`) is installed on demand via `apk`.

## What it does

On run it:

1. Detects the OS and package manager (Homebrew on macOS; apt / dnf / pacman /
   zypper / apk on Linux).
2. Warns if not Debian-like (Linux) or not Apple Silicon (macOS).
3. Probes what's already installed/configured, opens the checkbox panel, then
   runs whatever you ticked — in dependency order, installs before configs.
   A failed task warns and the rest still run; the tally is printed at the end
   and you land back on the panel with the states refreshed.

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
  `~/.zshrc` that launches zellij on interactive shell start, either resuming
  your most recent session or starting a fresh one. Switching between the two
  rewrites the block rather than stacking a second one; the "off" position
  strips it. Export `ZELLIJ_AUTOSTART_MODE=new|reconnect` to override
  per-shell, or `ZELLIJ_AUTO_EXIT=true` to exit the shell on detach.
- **zellij keybinds** — moves `Ctrl+q` (quit) and `Ctrl+s` (scroll mode, which
  many terminals swallow as XOFF) to `Ctrl+Shift`, editing the existing
  `keybinds` block in place since zellij honours only the first one. Backs up
  the old config to `config.kdl.linuxsh.bak`.
- **yazi** — installs the [yazi](https://yazi-rs.github.io/) file manager
  and its `ya` plugin CLI to `/usr/local/bin/` from the latest GitHub
  release (x86_64 and aarch64). Installs `unzip` if missing.
- **yazi editor** — writes a minimal `~/.config/yazi/yazi.toml` whose
  `[opener] edit` entry uses `${EDITOR:-micro} %s`, so opening a file
  with `e` in yazi launches micro (or `$EDITOR` if set). Also adds an
  `[open] prepend_rules` entry so folders use the built-in `open` (cd)
  opener instead of being passed to `$EDITOR`. Skipped if a
  hand-written `yazi.toml` already exists.

  When it skips, it checks that config anyway — by running `yazi --debug`, so
  yazi itself is the judge — and if yazi rejects it, prints the real error with
  its line number. A rejected config isn't obvious otherwise: yazi just falls
  back to preset settings on every start. Where the cause is the renamed
  `[open]` rule keys (`name` → `url`, and `run` → `use`, which names an entry
  under `[opener]`), it prints the corrected form too. It only ever reports —
  your config is still yours to edit.
- **yazi alias** — gives you `y`, which opens yazi and, on quit, leaves your
  shell in the last directory you browsed. Type it like any other alias:

  ```sh
  y            # opens yazi here
  y /var/log   # opens yazi there; quitting leaves you in /var/log
  ```

  The picker calls this an alias because that's how it behaves, but it is
  **not** stored as one, and the difference is visible in one place: `y` does
  not appear in aliastui's list, while `m` and `a` do (`lh` is the same kind of
  thing, for the same reasons). Why:

  - It's a `y()` shell function in a guarded block in your login rc
    (`~/.bashrc` / `~/.zshrc`), the same mechanism as the zellij auto-start
    block — not a line in `~/.bash_aliases`.
  - A plain alias can't do the `cd`: yazi reports its final directory via
    `--cwd-file`, and reading that file and `cd`-ing needs a function body.
  - It couldn't live in the shared alias file anyway — aliastui rewrites that
    file on save and strips anything that isn't an `alias` line, so the
    function would disappear the first time you edited your aliases.
  - Any existing `alias y=yazi` is therefore removed by this task. Bash expands
    aliases before it looks up functions, so an alias named `y` would shadow the
    function and silently cost you the `cd`.

  To see or change it, edit the `# linux.sh: yazi alias` block in your rc.
- **aliastui** — installs the single-file aliastui Python/curses TUI to
  `/usr/local/bin/aliastui`. The script (`aliastui.py`) is vendored in this
  repo and fetched from the helper's own raw URL. Installs `python3` if
  missing (curses is part of the stdlib); no Homebrew formula, so macOS
  installs the same way.
- **aliastui alias** — adds `alias a='aliastui'` to the shared alias file
  (same mechanism as the micro alias).
- **rerun alias** — adds an `lh()` wrapper to your login rc so `lh` re-opens
  this checkbox screen:

  ```sh
  lh() {
      LINUXHELPER_WRAPPED=1 bash <(curl -fsSL "$GITEA_BASE/setup.sh") "$@"
      [ -f ~/.bash_aliases ] && . ~/.bash_aliases
  }
  ```

  **It re-sources your alias file on the way out**, so an alias the run just
  added — `m`, `a` — works in that same shell instead of only the next one. That
  has to happen in the *calling* shell: `setup.sh` is a child process and can't
  reach into its parent's environment, which is why the wrapper does it and not
  the installer. It's the same trick as aliastui's `aliases` command. Your rc is
  deliberately *not* re-sourced — that would re-run the zellij auto-start block
  and drop you into a new session mid-work — so rc-level additions (`y`,
  `aliases`) still need a new shell.

  A function and not an alias, for the reason above plus one more: an alias
  appends trailing arguments to its **last** command, so `lh --all` would hand
  `--all` to `source` instead of the installer. Being a function, it also doesn't
  show up in aliastui's list — see the note on `y` above.

  The *resolved* `GITEA_BASE` is baked in, not the hardcoded default — run the
  helper from a clone of your own fork and `lh` re-runs your copy, not upstream's.
  It is process substitution rather than `curl | bash` on purpose: that leaves
  stdin on the terminal, which the checkbox TUI needs to read the keyboard.

  Two things worth knowing. It fetches and runs the current `setup.sh` every
  time, pinned to no revision — the same trust model as the install line above,
  just on a keystroke. And the name is `lh`, not the shorter `l`, because `l` is
  a popular alias for `ls -CF` (Debian's skeleton `.bashrc` suggests it) and a
  mistyped `ls` should not start an installer. An alias of that name that you
  already have is never overwritten: the task says so and leaves it alone, since
  a shell alias would shadow the function anyway. Pick a different name with
  `SETUP_ALIAS_NAME=setup`, or untick the row.
- **aliastui shell** — runs `aliastui install`, which adds an idempotent
  block to `~/.bashrc` / `~/.zshrc` defining the `aliases` command: it opens
  the editor, unaliases anything you deleted, then re-sources your alias file.
  If the helper already added its own `# linux.sh: source aliases` block,
  aliastui detects it and skips the duplicate startup `source` line, keeping
  only the `aliases` launcher. Moving the row to "off" runs
  `aliastui uninstall` to strip that block.

  **Use `aliases`, not `aliastui`, to edit them.** A child process can't change
  its parent shell, so the `aliases` function is what applies your edits to the
  shell you're sitting in. Sourcing the file — which is all `aliases` used to do
  — adds and updates aliases but *cannot* remove one you deleted: the old
  definition stays live until you open a new shell. So the function now asks
  aliastui which names disappeared and unaliases those first.

  The generated block carries a version marker (`# aliastui shell block v2`).
  If yours predates this, `aliastui doctor` reports it as `OUTDATED` and the
  picker shows the wiring as unset, so re-running the task rewrites it.
- **zth** — installs `zth`, a Zellij theme switcher with live color previews,
  to `/usr/local/bin/zth` (listed under zellij). Vendored in this repo like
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

A task is a bash function in `setup.sh` plus a row in the picker's manifest.
`setup.sh` owns *what a task does* and *whether it's already done*;
`setup_tui.py` owns *how it's presented*. They're joined by the task id.

1. Write an idempotent function in `setup.sh`:

   ```sh
   install_git() {
     command -v git >/dev/null && { ok "git present"; return; }
     pkg_install git
   }
   ```

2. Register the id in the three places in `setup.sh` — the `TASK_IDS` array
   (run order: installs before the configs that need them), `task_done` (the
   predicate behind the `installed`/`configured` tag), and `task_run`:

   ```sh
   TASK_IDS=( ... git.install )
   # in task_done:  git.install) command -v git >/dev/null 2>&1 ;;
   # in task_run:   git.install) install_git ;;
   ```

3. Add the row to `manifest()` in `setup_tui.py`:

   ```python
   Item("git.install", "git", "install / update", default=True, tag="install"),
   # plus a Group("git", "git", "version control", probe="git.install")
   ```

4. Optionally give it an update recipe in `emit_checks` so `u` covers it:

   ```sh
   printf 'git.install\tgithub\tgit/git\t%s\n' "$(_tool_version git)"
   ```

Then check the two sides agree:

```sh
./setup.sh --check-tasks       # ok task lists agree (17 tasks)
./setup.sh --run git.install   # try it without the TUI
```

`Item` fields: `default` pre-ticks it when the task isn't done yet; `requires`
names the install it depends on; `radio` makes it one of a set of mutually
exclusive states (add the set's heading to `RADIO_TITLES` and label the members
with just the choice); `tag` picks the right-hand label (`install`, `config`, or
`none`).

Helpers available:

- `pkg_install pkg...` — installs via the detected manager (calls
  `pkg_update` once per run automatically).
- `pkg_update` — refresh package index (idempotent within a run).
- `prompt_yn "question" [y|n]` — yes/no prompt; second arg is the default.
- `info` / `ok` / `warn` / `err` / `step` — coloured output helpers.
- `$SUDO` — `sudo` when not root, empty when root.
- `tool_install name fn` — install `name` via `fn`, or update it if present.
- `vendored_install name fn` — same, for the single-file helpers in this repo.
- `obtain_raw file dest` — resolve a vendored file to `$RAW_PATH`, preferring
  the local copy and downloading from `GITEA_BASE` only when there isn't one.

## Updating

Edit `setup.sh`, commit, push — `main` is what `curl` sees.

```sh
git add setup.sh
git commit -m "add <task>"
git push
```

Three files are vendored here (this repo is their source of truth) and fetched
from its raw URL when there's no local clone to read them from:

- `setup_tui.py` — the checkbox picker `setup.sh` runs
- `aliastui.py` — installed as `aliastui`
- `zth` — installed as `zth`

To change any of them, edit, commit, and push.
