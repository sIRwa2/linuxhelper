#!/usr/bin/env python3
"""aliastui — a fast, dependency-free TUI for editing your shell aliases.

Works with zsh (macOS default) and bash (common on Linux). Manages a dedicated
alias file that your shell sources. Uses only the Python standard library
(curses), so it runs on a stock macOS or Linux with no extra packages.
"""

import curses
import os
import re
import shutil
import sys
from dataclasses import dataclass

__version__ = "0.4.0"

MARK_BEGIN = "# --- aliastui ---"
MARK_END = "# --- end aliastui ---"

# Bumped whenever the generated rc block changes behaviour, so an rc still
# carrying an older block is reported as stale and gets rewritten rather than
# silently keeping the old semantics. v2 added the unalias-what-you-deleted step.
BLOCK_VERSION = 2
BLOCK_MARK = f"# aliastui shell block v{BLOCK_VERSION}"

# A terminfo entry for $TERM has to exist on the machine curses runs on, and
# terminals that ship their own (kitty's xterm-kitty, ghostty's xterm-ghostty)
# usually aren't in a server's database — so an SSH session from one arrives
# with a $TERM ncurses can't resolve. Retrying with a generic entry costs
# nothing: this editor only needs boxes, colour and arrow keys.
FALLBACK_TERMS = ("xterm-256color", "xterm", "vt100", "ansi")


class NoTerminal(Exception):
    """curses can't run here — no usable terminfo entry."""


def set_cursor(visible):
    """curses.curs_set, but not fatal on terminals that can't hide a cursor."""
    try:
        curses.curs_set(1 if visible else 0)
    except curses.error:
        pass


def restore_terminal(screen):
    """Undo the terminal modes, ignoring failures. A raising cleanup step would
    mask whatever actually went wrong (nocbreak() hiding a cbreak() error)."""
    for undo in (lambda: screen.keypad(False), curses.echo, curses.nocbreak,
                 curses.endwin):
        try:
            undo()
        except Exception:
            pass


def start_curses(run):
    """curses.wrapper, but with the setup phase separated from the run phase:
    a terminal that can't be set up raises NoTerminal, while an error from
    run() is a real bug and propagates."""
    original = os.environ.get("TERM", "")
    screen = None
    for term in [original] + [t for t in FALLBACK_TERMS if t != original]:
        os.environ["TERM"] = term
        try:
            screen = curses.initscr()
            curses.noecho()
            curses.cbreak()
            screen.keypad(True)
        except curses.error:
            if screen is not None:
                restore_terminal(screen)
                screen = None
            continue  # unusable with this $TERM — try a generic entry
        if not curses.tigetstr("cup"):
            # This terminal can't address the cursor (TERM=dumb), so a
            # full-screen UI would draw nothing and look like a hang. A generic
            # entry can't help — the capability is genuinely absent, not just
            # undescribed — so stop rather than emitting escapes it can't use.
            restore_terminal(screen)
            break
        try:
            return run(screen)
        finally:
            restore_terminal(screen)
    os.environ["TERM"] = original
    raise NoTerminal(original)


# Fraction of the terminal the UI occupies (centered). Override with env vars.
WIDTH_FRAC = float(os.environ.get("ALIASTUI_WIDTH", "0.5"))
HEIGHT_FRAC = float(os.environ.get("ALIASTUI_HEIGHT", "0.5"))
MIN_W, MIN_H = 48, 12

# alias name=value   (value may be single/double quoted or bare)
ALIAS_RE = re.compile(r"""^\s*alias\s+([^=\s]+)=(.*)$""")


def detect_shell():
    """Return ('zsh'|'bash'|'sh', shell_name) based on $SHELL."""
    name = os.path.basename(os.environ.get("SHELL", "")).lower()
    if "zsh" in name:
        return "zsh"
    if "bash" in name:
        return "bash"
    return name or "sh"


def shell_paths(shell=None):
    """Return (alias_file, rc_file) for the given shell, honoring ALIASTUI_FILE."""
    shell = shell or detect_shell()
    home = os.path.expanduser("~")
    if shell == "bash":
        alias_file = os.path.join(home, ".bash_aliases")
        rc_file = os.path.join(home, ".bashrc")
    else:  # zsh and everything else
        alias_file = os.path.join(home, ".zsh_aliases")
        rc_file = os.path.join(home, ".zshrc")
    alias_file = os.environ.get("ALIASTUI_FILE", alias_file)
    return alias_file, rc_file


def header_for(alias_file):
    return (
        "# Managed by aliastui — rewritten on save.\n"
        f"# Your shell sources this file; edit with: aliastui  (file: {alias_file})\n"
    )


@dataclass
class Alias:
    name: str
    command: str


def unquote(value: str) -> str:
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
        inner = value[1:-1]
        if value[0] == "'":
            # zsh single-quote escaping: '\'' -> '
            return inner.replace("'\\''", "'")
        return inner.replace('\\"', '"').replace("\\\\", "\\")
    return value


def quote(command: str) -> str:
    # Single-quote and escape embedded single quotes the POSIX way.
    escaped = command.replace("'", "'\\''")
    return f"'{escaped}'"


def load(path: str):
    aliases = []
    if not os.path.exists(path):
        return aliases
    with open(path, "r", encoding="utf-8") as fh:
        for line in fh:
            m = ALIAS_RE.match(line.rstrip("\n"))
            if m:
                aliases.append(Alias(m.group(1), unquote(m.group(2))))
    return aliases


def save(path: str, aliases, backup=True):
    if backup and os.path.exists(path):
        shutil.copy2(path, path + ".bak")
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(header_for(path))
        for a in sorted(aliases, key=lambda x: x.name.lower()):
            fh.write(f"alias {a.name}={quote(a.command)}\n")


class App:
    def __init__(self, stdscr, path):
        self.stdscr = stdscr
        self.path = path
        self.aliases = load(path)
        self.dirty = False
        self.autosave = True
        self._backed_up = False  # back up the pre-session file only once
        self.cursor = 0
        self.top = 0
        self.filter = ""
        # What the shell has already sourced. Anything that's gone by the time
        # we exit has to be unaliased explicitly — see write_removed().
        self.initial_names = {a.name for a in self.aliases}
        self.status = f"Loaded {len(self.aliases)} aliases from {path}"
        self.setup_colors()

    def setup_colors(self):
        # Monochrome terminals (a vt100 fallback, say) fail here. That's not
        # fatal: color_pair() stays usable afterwards, it just renders in the
        # default colours, so the editor still draws.
        try:
            curses.start_color()
            curses.use_default_colors()
            curses.init_pair(1, curses.COLOR_CYAN, -1)     # title / accent
            curses.init_pair(2, curses.COLOR_BLACK, curses.COLOR_CYAN)  # selection
            curses.init_pair(3, curses.COLOR_YELLOW, -1)   # name
            curses.init_pair(4, curses.COLOR_GREEN, -1)    # status ok
            curses.init_pair(5, curses.COLOR_RED, -1)      # warn
            curses.init_pair(6, curses.COLOR_WHITE, -1)    # dim help
        except curses.error:
            pass

    # --- view helpers -----------------------------------------------------
    def visible(self):
        if not self.filter:
            return list(enumerate(self.aliases))
        f = self.filter.lower()
        return [
            (i, a)
            for i, a in enumerate(self.aliases)
            if f in a.name.lower() or f in a.command.lower()
        ]

    def draw_box(self, y0, x0, y1, x1, label="", right=""):
        """Draw a single-line border rectangle with optional title labels."""
        s = self.stdscr
        s.attron(curses.color_pair(1))
        s.hline(y0, x0 + 1, curses.ACS_HLINE, x1 - x0 - 1)
        s.hline(y1, x0 + 1, curses.ACS_HLINE, x1 - x0 - 1)
        s.vline(y0 + 1, x0, curses.ACS_VLINE, y1 - y0 - 1)
        s.vline(y0 + 1, x1, curses.ACS_VLINE, y1 - y0 - 1)
        s.addch(y0, x0, curses.ACS_ULCORNER)
        s.addch(y0, x1, curses.ACS_URCORNER)
        s.addch(y1, x0, curses.ACS_LLCORNER)
        try:
            s.addch(y1, x1, curses.ACS_LRCORNER)
        except curses.error:
            pass  # bottom-right cell of the screen can raise; harmless
        s.attroff(curses.color_pair(1))
        if label:
            s.attron(curses.color_pair(1) | curses.A_BOLD)
            s.addnstr(y0, x0 + 2, f" {label} ", max(0, x1 - x0 - 3))
            s.attroff(curses.color_pair(1) | curses.A_BOLD)
        if right:
            txt = f" {right} "
            s.attron(curses.color_pair(3))
            s.addnstr(y0, max(x0 + 2, x1 - len(txt) - 1), txt, len(txt))
            s.attroff(curses.color_pair(3))

    def viewport(self):
        """Centered sub-region the UI draws into: (oy, ox, vh, vw)."""
        H, W = self.stdscr.getmaxyx()
        vw = min(W, max(MIN_W, int(W * WIDTH_FRAC)))
        vh = min(H, max(MIN_H, int(H * HEIGHT_FRAC)))
        oy = (H - vh) // 2
        ox = (W - vw) // 2
        return oy, ox, vh, vw

    def draw(self):
        s = self.stdscr
        s.erase()
        oy, ox, vh, vw = self.viewport()
        self._vp = (oy, ox, vh, vw)  # remembered for prompt()

        title = " aliastui "
        subtitle = "  autosave on" if self.autosave else "  autosave off"
        if self.dirty:
            subtitle += "  •  unsaved *"
        s.attron(curses.color_pair(1) | curses.A_BOLD)
        s.addnstr(oy, ox, title, vw - 1)
        s.attroff(curses.A_BOLD)
        s.addnstr(oy, ox + len(title), subtitle, max(0, vw - 1 - len(title)))
        s.attroff(curses.color_pair(1))

        rows = self.visible()

        # framed list panel, inside the viewport
        box_top, box_bottom = oy + 1, oy + vh - 3
        box_left, box_right_x = ox, ox + vw - 1
        box_label = f"aliases ({len(self.aliases)})"
        box_right = f"/{self.filter}" if self.filter else ""
        self.draw_box(box_top, box_left, box_bottom, box_right_x, box_label, box_right)

        header_y = box_top + 1
        list_top = box_top + 2
        list_h = box_bottom - list_top  # rows that fit inside the border
        inner_x = box_left + 1
        inner_w = vw - 2

        if self.cursor >= len(rows):
            self.cursor = max(0, len(rows) - 1)
        if self.cursor < self.top:
            self.top = self.cursor
        if self.cursor >= self.top + list_h:
            self.top = self.cursor - list_h + 1

        name_w = max(8, min(22, max((len(a.name) for _, a in rows), default=8) + 1))

        # column headers (inside the box)
        s.attron(curses.color_pair(6) | curses.A_DIM)
        s.addnstr(header_y, inner_x + 1, "ALIAS".ljust(name_w), name_w)
        s.addnstr(header_y, inner_x + 1 + name_w + 1, "COMMAND (what it runs)",
                  max(0, inner_w - name_w - 2))
        s.attroff(curses.color_pair(6) | curses.A_DIM)

        if not rows:
            msg = "No aliases yet — press [a] to add one." if not self.filter else "No matches."
            s.attron(curses.color_pair(6))
            s.addnstr(list_top, inner_x + 1, msg, inner_w - 1)
            s.attroff(curses.color_pair(6))
        else:
            for idx in range(self.top, min(len(rows), self.top + list_h)):
                _, a = rows[idx]
                y = list_top + (idx - self.top)
                selected = idx == self.cursor
                if selected:
                    line = f" {a.name.ljust(name_w)} {a.command}"
                    s.attron(curses.color_pair(2))
                    s.addnstr(y, inner_x, line.ljust(inner_w), inner_w)
                    s.attroff(curses.color_pair(2))
                else:
                    s.attron(curses.color_pair(3))
                    s.addnstr(y, inner_x + 1, a.name.ljust(name_w), name_w)
                    s.attroff(curses.color_pair(3))
                    s.addnstr(y, inner_x + 1 + name_w + 1, a.command,
                              max(0, inner_w - name_w - 2))

        # status line
        s.attron(curses.color_pair(4))
        s.addnstr(oy + vh - 2, ox, self.status[: vw - 1], vw - 1)
        s.attroff(curses.color_pair(4))

        helps = [
            "[a]dd [e]dit [d]el [/]find [r]eload [t]oggle-autosave  ↑↓/jk move  [q]uit",
            "a:add e:edit d:del /:find t:auto r:reload q:quit",
            "a add  e edit  d del  q quit",
        ]
        help_text = next((t for t in helps if len(t) <= vw - 1), helps[-1])
        s.attron(curses.color_pair(6) | curses.A_DIM)
        s.addnstr(oy + vh - 1, ox, help_text[: vw - 1], vw - 1)
        s.attroff(curses.color_pair(6) | curses.A_DIM)
        s.refresh()

    # --- input prompt -----------------------------------------------------
    def prompt(self, label, initial=""):
        s = self.stdscr
        oy, ox, vh, vw = self.viewport()
        py = oy + vh - 2  # the viewport's status line
        avail = vw - 1
        buf = list(initial)
        pos = len(buf)
        set_cursor(True)
        while True:
            s.move(py, ox)
            s.clrtoeol()
            s.attron(curses.color_pair(1))
            s.addnstr(py, ox, label, avail)
            s.attroff(curses.color_pair(1))
            text = "".join(buf)
            s.addnstr(py, ox + len(label), text, max(0, avail - len(label)))
            s.move(py, ox + min(len(label) + pos, avail))
            s.refresh()
            c = s.get_wch()
            if isinstance(c, str):
                if c in ("\n", "\r"):
                    set_cursor(False)
                    return "".join(buf)
                if c == "\x1b":  # ESC
                    set_cursor(False)
                    return None
                if c in ("\x7f", "\b"):
                    if pos > 0:
                        del buf[pos - 1]
                        pos -= 1
                    continue
                if c == "\x15":  # Ctrl-U clear
                    buf, pos = [], 0
                    continue
                if c.isprintable():
                    buf.insert(pos, c)
                    pos += 1
            else:
                if c == curses.KEY_BACKSPACE:
                    if pos > 0:
                        del buf[pos - 1]
                        pos -= 1
                elif c == curses.KEY_LEFT:
                    pos = max(0, pos - 1)
                elif c == curses.KEY_RIGHT:
                    pos = min(len(buf), pos + 1)
                elif c == curses.KEY_HOME:
                    pos = 0
                elif c == curses.KEY_END:
                    pos = len(buf)

    # --- actions ----------------------------------------------------------
    def current(self):
        rows = self.visible()
        if rows and 0 <= self.cursor < len(rows):
            return rows[self.cursor][0]
        return None

    def add(self):
        name = self.prompt("shortcut you'll type (e.g. y): ")
        if not name:
            self.status = "Add cancelled."
            return
        name = name.strip()
        if not re.match(r"^[A-Za-z0-9_.\-]+$", name):
            self.status = f"Invalid shortcut: {name!r}"
            return
        if any(a.name == name for a in self.aliases):
            self.status = f"Shortcut {name!r} already exists — edit it instead."
            return
        command = self.prompt(f"command '{name}' runs (e.g. yazi): ")
        if command is None:
            self.status = "Add cancelled."
            return
        self.aliases.append(Alias(name, command))
        self.filter = ""
        self.changed(f"Added {name}")

    def edit(self):
        idx = self.current()
        if idx is None:
            return
        a = self.aliases[idx]
        command = self.prompt(f"command '{a.name}' runs: ", a.command)
        if command is None:
            self.status = "Edit cancelled."
            return
        if command != a.command:
            a.command = command
            self.changed(f"Edited {a.name}")

    def delete(self):
        idx = self.current()
        if idx is None:
            return
        name = self.aliases[idx].name
        confirm = self.prompt(f"Delete {name}? [y/N] ")
        if confirm and confirm.strip().lower() == "y":
            del self.aliases[idx]
            self.changed(f"Deleted {name}")
        else:
            self.status = "Delete cancelled."

    def do_save(self, manual=True):
        save(self.path, self.aliases, backup=not self._backed_up)
        self._backed_up = True
        self.dirty = False
        if manual:
            self.status = f"Saved {len(self.aliases)} aliases → {self.path}"

    def changed(self, msg):
        """Record a mutation and autosave (if enabled)."""
        self.dirty = True
        if self.autosave:
            self.do_save(manual=False)
            self.status = f"{msg}  (autosaved)"
        else:
            self.status = f"{msg}  — [s] to save"

    def reload(self):
        self.aliases = load(self.path)
        self.dirty = False
        self.cursor = self.top = 0
        self.status = f"Reloaded {len(self.aliases)} aliases."

    def find(self):
        f = self.prompt("/", self.filter)
        self.filter = (f or "").strip()
        self.cursor = self.top = 0

    # --- main loop --------------------------------------------------------
    def run(self):
        set_cursor(False)
        while True:
            self.draw()
            try:
                c = self.stdscr.get_wch()
            except curses.error:
                continue
            rows = self.visible()
            if c in ("q", "Q"):
                if self.dirty:
                    ans = self.prompt("Unsaved changes — save before quit? [y/N/c] ")
                    if ans and ans.strip().lower() == "y":
                        self.do_save()
                    elif ans and ans.strip().lower() == "c":
                        continue
                return
            elif c in ("j", curses.KEY_DOWN):
                self.cursor = min(self.cursor + 1, max(0, len(rows) - 1))
            elif c in ("k", curses.KEY_UP):
                self.cursor = max(self.cursor - 1, 0)
            elif c == curses.KEY_NPAGE:
                self.cursor = min(self.cursor + 10, max(0, len(rows) - 1))
            elif c == curses.KEY_PPAGE:
                self.cursor = max(self.cursor - 10, 0)
            elif c in ("g", curses.KEY_HOME):
                self.cursor = 0
            elif c in ("G", curses.KEY_END):
                self.cursor = max(0, len(rows) - 1)
            elif c in ("a", "A"):
                self.add()
            elif c in ("e", "E", "\n", "\r", curses.KEY_ENTER):
                self.edit()
            elif c in ("d", "D"):
                self.delete()
            elif c == "/":
                self.find()
            elif c == "\x1b":  # ESC clears filter
                self.filter = ""
            elif c in ("s", "S"):
                self.do_save()
            elif c in ("t", "T"):
                self.autosave = not self.autosave
                if self.autosave and self.dirty:
                    self.do_save(manual=False)
                self.status = f"Autosave {'on' if self.autosave else 'off'}."
            elif c in ("r", "R"):
                self.reload()


def launch_command():
    """How the shell function should re-invoke us: prefer an installed CLI."""
    on_path = shutil.which("aliastui")
    if on_path:
        return "aliastui"
    return f"python3 {os.path.abspath(__file__)}"


def write_removed(app):
    """Record which aliases the user deleted, for the aliases() shell function.

    Sourcing the file applies additions and edits, but it cannot remove an alias
    you deleted: the old definition simply stays defined in the running shell.
    So when the shell function hands us a path in ALIASTUI_REMOVED_FILE, we list
    the names that disappeared and it unaliases them before re-sourcing.
    """
    path = os.environ.get("ALIASTUI_REMOVED_FILE")
    if not path or app is None:
        return
    gone = sorted(app.initial_names - {a.name for a in app.aliases})
    try:
        with open(path, "w", encoding="utf-8") as fh:
            for name in gone:
                fh.write(name + "\n")
    except OSError:
        pass  # a missing hand-off file only costs us the unalias


def shell_block(alias_file, already_sourced=False):
    """The idempotent block we add to the user's rc file.

    When something outside our block already sources the alias file (e.g. the
    linux.sh install helper), pass already_sourced=True to drop our top-level
    source line and avoid sourcing it twice on shell start. The re-source inside
    aliases() stays — it's how edits take effect in the current shell.

    aliases() unaliases what you deleted before re-sourcing, because `source`
    alone can't: it has no way to know a name is gone. Bumping the behaviour of
    this block means bumping BLOCK_VERSION so an older block is detected as
    stale and rewritten.
    """
    cmd = launch_command()
    top_source = "" if already_sourced else f'[ -f "{alias_file}" ] && source "{alias_file}"\n'
    return (
        f"{MARK_BEGIN}\n"
        f"{BLOCK_MARK}\n"
        f"{top_source}"
        "aliases() {\n"
        f'  local __at_file="{alias_file}" __at_gone __at_name\n'
        '  __at_gone="$(mktemp -t "aliastui-removed.XXXXXX")"\n'
        f'  ALIASTUI_REMOVED_FILE="$__at_gone" {cmd} "$@"\n'
        "  # sourcing can add and update aliases but never remove one you\n"
        "  # deleted, so drop those by name first\n"
        '  if [ -s "$__at_gone" ]; then\n'
        '    while IFS= read -r __at_name; do\n'
        '      [ -n "$__at_name" ] && unalias "$__at_name" 2>/dev/null\n'
        '    done < "$__at_gone"\n'
        '  fi\n'
        '  [ -n "$__at_gone" ] && rm -f -- "$__at_gone"\n'
        '  [ -f "$__at_file" ] && source "$__at_file"\n'
        "}\n"
        f"{MARK_END}\n"
    )


def strip_block(text):
    """Remove a previously-installed aliastui block from rc text."""
    lines = text.splitlines(keepends=True)
    out, skipping = [], False
    for line in lines:
        if line.strip() == MARK_BEGIN:
            skipping = True
            continue
        if line.strip() == MARK_END:
            skipping = False
            continue
        if not skipping:
            out.append(line)
    return "".join(out)


def cmd_install(args):
    shell = detect_shell()
    alias_file, rc_file = shell_paths(shell)
    open(alias_file, "a").close()  # ensure it exists so sourcing never warns

    existing = ""
    if os.path.exists(rc_file):
        with open(rc_file, "r", encoding="utf-8") as fh:
            existing = fh.read()
    cleaned = strip_block(existing).rstrip("\n")
    # If the rc already sources the alias file outside our block (e.g. the
    # linux.sh helper's '# linux.sh: source aliases' block), don't add a second
    # source line — just contribute the aliases() launcher.
    already_sourced = "# linux.sh: source aliases" in cleaned or alias_file in cleaned
    block = shell_block(alias_file, already_sourced=already_sourced)
    new = (cleaned + "\n\n" if cleaned else "") + block
    with open(rc_file, "w", encoding="utf-8") as fh:
        fh.write(new)

    print(f"aliastui installed for {shell}.")
    print(f"  alias file : {alias_file}")
    print(f"  rc file    : {rc_file}")
    print(f"  launcher   : {launch_command()}")
    print(f"\nActivate now:  source {rc_file}")
    print("Then run:      aliases")
    return 0


def cmd_uninstall(args):
    _, rc_file = shell_paths()
    if not os.path.exists(rc_file):
        print(f"Nothing to do — {rc_file} not found.")
        return 0
    with open(rc_file, "r", encoding="utf-8") as fh:
        text = fh.read()
    stripped = strip_block(text)
    if stripped == text:
        print(f"No aliastui block found in {rc_file}.")
        return 0
    with open(rc_file, "w", encoding="utf-8") as fh:
        fh.write(stripped)
    print(f"Removed aliastui block from {rc_file}.")
    print("Your alias file was left untouched.")
    return 0


def cmd_doctor(args):
    shell = detect_shell()
    alias_file, rc_file = shell_paths(shell)
    n = len(load(alias_file)) if os.path.exists(alias_file) else 0
    installed = current = False
    if os.path.exists(rc_file):
        with open(rc_file, "r", encoding="utf-8") as fh:
            rc_text = fh.read()
        installed = MARK_BEGIN in rc_text
        current = BLOCK_MARK in rc_text
    if not installed:
        state = "not installed"
    elif current:
        state = f"installed (block v{BLOCK_VERSION})"
    else:
        # An older block's aliases() can't unalias what you delete.
        state = "installed but OUTDATED — re-run 'aliastui install'"
    print(f"shell        : {shell}  ($SHELL={os.environ.get('SHELL','?')})")
    print(f"alias file   : {alias_file}  ({n} aliases)")
    print(f"rc file      : {rc_file}  ({state})")
    print(f"launcher cmd : {launch_command()}")
    print(f"version      : {__version__}")
    return 0


def cmd_edit(args):
    alias_file, _ = shell_paths()
    if args.file:
        alias_file = args.file

    session = {}

    def _run(stdscr):
        session["app"] = App(stdscr, alias_file)
        session["app"].run()

    try:
        start_curses(_run)
    except NoTerminal as exc:
        # No fallback UI to offer for an editor — but the alias file is plain
        # text, so say where it is rather than just failing.
        sys.stderr.write(
            "aliastui: cannot open the editor on TERM=%s (no terminfo entry,\n"
            "  or no cursor addressing).\n"
            "  install one:  apt-get install ncurses-term\n"
            "  or copy yours: infocmp -x | ssh THIS_HOST 'tic -x -'\n"
            "  meanwhile, the alias file is plain text: %s\n"
            % (exc.args[0] or "unset", alias_file)
        )
        return 3
    write_removed(session.get("app"))
    print(f"aliastui: aliases stored in {alias_file}")
    if not os.environ.get("ALIASTUI_REMOVED_FILE"):
        # Launched directly, so nothing has updated the calling shell. Point at
        # `aliases` rather than `source`: sourcing can't remove what you deleted.
        print("To apply the changes to this shell:  aliases")
        print(f"  (a plain 'source {alias_file}' adds and updates aliases,")
        print("   but cannot remove ones you deleted — run 'aliastui install'")
        print("   if the 'aliases' command isn't set up yet)")
    return 0


def main(argv=None):
    import argparse

    parser = argparse.ArgumentParser(
        prog="aliastui",
        description="A fast TUI for editing your shell aliases (zsh + bash).",
    )
    parser.add_argument("--version", action="version", version=f"aliastui {__version__}")
    sub = parser.add_subparsers(dest="cmd")

    p_edit = sub.add_parser("edit", help="open the alias editor (default)")
    p_edit.add_argument("--file", help="alias file to edit (overrides shell default)")
    p_edit.set_defaults(func=cmd_edit)

    sub.add_parser("install", help="wire up your shell rc file").set_defaults(func=cmd_install)
    sub.add_parser("uninstall", help="remove aliastui from your shell rc").set_defaults(func=cmd_uninstall)
    sub.add_parser("doctor", help="show detected shell/files/status").set_defaults(func=cmd_doctor)

    args = parser.parse_args(argv)
    if not getattr(args, "func", None):
        # bare `aliastui` -> open the editor
        args = parser.parse_args(["edit"])
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
