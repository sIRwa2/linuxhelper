#!/usr/bin/env python3
"""setup-tui — the checkbox picker for the Linux install helper.

Every install/config task is shown in one centered panel; you tick what you
want and hit enter, and setup.sh runs the lot in one pass. This file only
*chooses* — it never installs anything, so it needs no privileges and can be
killed at any point without leaving half-configured state behind.

usage: setup_tui.py STATE_FILE OUT_FILE [CHECKS_FILE]
  STATE_FILE  written by `setup.sh --state`: a leading '# subtitle' line
              followed by "task_id<TAB>done|todo" rows
  OUT_FILE    receives the selected task ids, one per line, in manifest order
              (which is dependency order — installs before their configs)
  CHECKS_FILE optional, from `setup.sh --checks`: the recipes the 'u' key runs
              to see which installed tools are behind

exit 0 = run what's in OUT_FILE (possibly nothing), 1 = user quit,
     2 = bad arguments, 3 = this terminal can't run curses (use a plain list)

Stdlib only (curses), so it runs on a stock python3 with no pip install.
"""

import curses
import locale
import os
import re
import subprocess
import sys
import threading
import time
from dataclasses import dataclass, field

__version__ = "1.0.0"

# Fraction of the terminal the panel occupies, centered. Width is exact; height
# is a floor — a list that needs more room grows toward the full terminal rather
# than making you scroll a nearly-empty screen. Override with env vars.
WIDTH_FRAC = float(os.environ.get("LINUXHELPER_WIDTH", "0.6"))
HEIGHT_FRAC = float(os.environ.get("LINUXHELPER_HEIGHT", "0.6"))
MIN_W, MIN_H = 54, 14

PAD = 2  # horizontal padding inside the border
RADIO_INDENT = 7  # radio sets and their heading sit deeper than checkboxes

# Labels are written with typographic characters; on a terminal that can't do
# UTF-8 they'd be dropped and leave holes ("alias  m   micro"), so fold them.
ASCII_FOLD = {"→": "->", "·": "-", "×": "x", "▴": "^", "▾": "v", "—": "-"}


def fold_ascii(text):
    return "".join(ASCII_FOLD.get(c, c if ord(c) < 128 else "?") for c in text)


@dataclass
class Item:
    """One selectable task. `ident` must match a case in setup.sh's task_run."""

    ident: str
    group: str
    label: str
    # Pre-ticked when the task hasn't been done yet. Radio items ignore this:
    # they always start on whatever the machine's current state is.
    default: bool = False
    # Ticking this item also ticks its dependency (you can't configure micro's
    # colorscheme on a box without micro).
    requires: str = ""
    # Items sharing a radio name are mutually exclusive — one shell can't both
    # reconnect to the last zellij session and start a fresh one.
    radio: str = ""
    # Which right-hand state tag to render: installed/missing, configured/not
    # set, or none (radio items show their state by which one is ticked).
    tag: str = "config"

    state: str = "todo"  # filled in from STATE_FILE
    on: bool = False
    # Result of the 'u' update check: "" (not checked), "checking", "latest",
    # "unknown", or the newer version / "update" when one is available.
    update: str = ""


@dataclass
class Group:
    ident: str
    label: str
    note: str = ""
    probe: str = ""  # task id whose state decides the group's installed tag
    items: list = field(default_factory=list)


# Heading shown above each radio set, so the members can be labelled with just
# the choice ("off", "resume last session") instead of repeating the setting.
RADIO_TITLES = {"zj": "auto-start", "at": "shell wiring"}


# A terminfo entry for $TERM has to exist locally or curses won't start at all.
# Terminals like kitty and ghostty ship their own entry that servers usually
# don't have, so an SSH session from one lands here with a $TERM ncurses can't
# resolve. Retrying with a generic entry costs nothing and beats refusing to
# draw — we only need boxes, colour and arrow keys.
FALLBACK_TERMS = ("xterm-256color", "xterm", "vt100", "ansi")


class NoTerminal(Exception):
    """curses can't run here — no usable terminfo entry."""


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
    a terminal that can't be set up raises NoTerminal (the caller falls back to
    a plain list) while an error from run() is a real bug and propagates."""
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


def manifest():
    """The task table, in run order. Presentation lives here; setup.sh owns
    what each id actually does and whether it's already done."""
    items = [
        Item("micro.install", "micro", "install / update", default=True, tag="install"),
        Item("micro.theme", "micro", "colorscheme · clipboard", default=True,
             requires="micro.install"),
        Item("micro.alias", "micro", "alias  m → micro", default=True,
             requires="micro.install"),

        Item("zellij.install", "zellij", "install / update", default=True, tag="install"),
        Item("zellij.keybinds", "zellij", "rebind Ctrl+q/s → Ctrl+Shift", default=True,
             requires="zellij.install"),
        Item("zth.install", "zellij", "zth · theme switcher", default=True,
             requires="zellij.install", tag="install"),
        Item("zellij.autostart.off", "zellij", "off",
             radio="zj", requires="zellij.install", tag="none"),
        Item("zellij.autostart.reconnect", "zellij", "resume last session",
             radio="zj", requires="zellij.install", tag="none"),
        Item("zellij.autostart.new", "zellij", "fresh session each shell",
             radio="zj", requires="zellij.install", tag="none"),

        Item("yazi.install", "yazi", "install / update", default=True, tag="install"),
        Item("yazi.opener", "yazi", "open files in $EDITOR / micro", default=True,
             requires="yazi.install"),
        # Labelled as an alias because that's how it behaves when you type it.
        # It's really a shell function (a plain alias can't cd your shell, and
        # aliastui would strip a function from the alias file) — see the README.
        Item("yazi.alias", "yazi", "alias  y → yazi + cd", default=True,
             requires="yazi.install"),

        Item("aliastui.install", "aliastui", "install / update", default=True, tag="install"),
        Item("aliastui.alias", "aliastui", "alias  a → aliastui", default=True,
             requires="aliastui.install"),
        # No 'requires': the rerun wrapper targets this script, which is always
        # there, and it works without aliastui installed. Like 'y' it is really
        # an rc function, labelled by behaviour rather than by mechanism.
        Item("setup.alias", "aliastui",
             "alias  %s → rerun setup + reload aliases"
             % os.environ.get("SETUP_ALIAS_NAME", "lh"),
             default=True),
        Item("aliastui.shell.off", "aliastui", "off",
             radio="at", requires="aliastui.install", tag="none"),
        Item("aliastui.shell", "aliastui", "on — the 'aliases' command",
             radio="at", requires="aliastui.install", tag="none"),
    ]
    groups = [
        Group("micro", "micro", "editor", probe="micro.install"),
        Group("zellij", "zellij", "multiplexer", probe="zellij.install"),
        Group("yazi", "yazi", "file manager", probe="yazi.install"),
        Group("aliastui", "aliastui", "alias editor", probe="aliastui.install"),
    ]
    by_group = {g.ident: g for g in groups}
    for it in items:
        by_group[it.group].items.append(it)
    return groups, items


VERSION_RE = re.compile(r"\d+(?:\.\d+)+")
CHECK_TIMEOUT = 8  # per lookup, so an unreachable mirror can't hang the UI


def run_cmd(argv, timeout=CHECK_TIMEOUT):
    """Run a command and return (rc, stdout). Never raises — a failed check is
    reported as unknown, it must not take the picker down."""
    try:
        done = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              stdin=subprocess.DEVNULL, timeout=timeout)
        return done.returncode, done.stdout.decode("utf-8", "replace").strip()
    except (OSError, subprocess.SubprocessError):
        return 1, ""


def latest_github_tag(repo):
    """Latest release tag for owner/repo, read from where /releases/latest
    redirects to. No API token, and nothing to rate-limit."""
    rc, url = run_cmd(["curl", "-fsSLI", "-o", "/dev/null", "-w", "%{url_effective}",
                       "--max-time", str(CHECK_TIMEOUT),
                       f"https://github.com/{repo}/releases/latest"])
    if rc != 0 or "/tag/" not in url:
        return ""
    return url.rsplit("/", 1)[-1]


def read_file_or_url(target):
    """Contents of a local path or an http(s) URL, or None if unreadable."""
    if target.startswith(("http://", "https://")):
        rc, body = run_cmd(["curl", "-fsSL", "--max-time", str(CHECK_TIMEOUT), target])
        return body if rc == 0 and body else None
    try:
        with open(target, encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError:
        return None


def version_of(text):
    match = VERSION_RE.search(text or "")
    return match.group(0) if match else ""


def read_checks(path):
    """Parse setup.sh's update recipes: id -> (kind, target, probe). See its
    emit_checks() for the format; we run recipes without interpreting where
    they point."""
    checks = {}
    if not path:
        return checks
    try:
        fh = open(path, encoding="utf-8", errors="replace")
    except OSError:
        return checks
    with fh:
        for line in fh:
            parts = line.rstrip("\n").split("\t")
            if len(parts) >= 3 and parts[0]:
                checks[parts[0]] = (parts[1], parts[2],
                                    parts[3] if len(parts) > 3 else "")
    return checks


def read_state(path):
    """Parse STATE_FILE into (subtitle, {task_id: 'done'|'todo'})."""
    subtitle, states = "", {}
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.rstrip("\n")
            if not line:
                continue
            if line.startswith("#"):
                subtitle = subtitle or line.lstrip("# ").strip()
                continue
            ident, _, state = line.partition("\t")
            states[ident.strip()] = state.strip() or "todo"
    return subtitle, states


class Picker:
    def __init__(self, screen, subtitle, groups, items, checks=None):
        self.s = screen
        self.subtitle = subtitle
        self.groups = groups
        self.items = items
        self.checks = checks or {}
        self.notice = ""  # transient message, shown in place of the subtitle
        self.by_id = {it.ident: it for it in items}
        self.cursor = 0
        self.scroll = 0
        # A group header already reports its tool's installed state, so the
        # tool's own install row leaves the tag column empty. Extra installables
        # inside a group (zth under zellij) still show theirs.
        self.probes = {g.probe for g in groups if g.probe}
        self.rows = []  # (kind, payload) — 'group' | 'item' | 'gap'
        self.build_rows()
        self.reset_selection()

        utf8 = "utf-8" in (locale.getpreferredencoding(False) or "").lower()
        self.box = "╭╮╰╯─│" if utf8 else "++++-|"
        self.mark = "×" if utf8 else "x"
        self.sep = "·" if utf8 else "-"
        self.up, self.down = ("▴", "▾") if utf8 else ("^", "v")
        self.utf8 = utf8
        self.arrow = "→" if utf8 else "->"
        self.ellipsis = "…" if utf8 else "..."
        if not utf8:
            self.subtitle = fold_ascii(self.subtitle)
            for g in self.groups:
                g.label, g.note = fold_ascii(g.label), fold_ascii(g.note)
            for it in self.items:
                it.label = fold_ascii(it.label)

        # Neither is essential; a terminal that can't hide its cursor or do
        # colour still gets a usable list.
        try:
            curses.curs_set(0)
        except curses.error:
            pass
        try:
            curses.start_color()
            curses.use_default_colors()
            curses.init_pair(1, curses.COLOR_CYAN, -1)     # border / accent
            curses.init_pair(2, curses.COLOR_GREEN, -1)    # state: done
            curses.init_pair(3, curses.COLOR_YELLOW, -1)   # state: pending
            # Toggles are actions, not state, so they get their own colour
            # rather than reusing the green/yellow of the right-hand tags.
            curses.init_pair(4, curses.COLOR_MAGENTA, -1)  # checkbox mark
        except curses.error:
            pass

    # ---------- model ----------

    def build_rows(self):
        """Flatten the manifest into display rows. Each radio set gets a heading
        row above it, so its members read as one setting's choices rather than a
        run of unrelated checkboxes."""
        for i, g in enumerate(self.groups):
            if i:
                self.rows.append(("gap", None))
            self.rows.append(("group", g))
            seen_radios = set()
            for it in g.items:
                if it.radio and it.radio not in seen_radios:
                    seen_radios.add(it.radio)
                    self.rows.append(("sub", RADIO_TITLES.get(it.radio, it.radio)))
                self.rows.append(("item", it))

    def reset_selection(self):
        """Tick the recommended set: anything not yet done. Radio items instead
        start on the machine's current position, so the panel reads as a
        picture of the system before you touch anything."""
        for it in self.items:
            if it.radio:
                it.on = it.state == "done"
            else:
                it.on = it.default and it.state != "done"

    def selected(self):
        """Ids to run, in manifest order. A radio already sitting on its
        current state is a no-op, so it's left out."""
        return [it.ident for it in self.items
                if it.on and not (it.radio and it.state == "done")]

    def set_on(self, item, on):
        item.on = on
        if not on:
            return
        if item.radio:
            for other in self.items:
                if other.radio == item.radio and other is not item:
                    other.on = False
        # Pull in the dependency only when it's actually missing — you can't
        # configure a tool that isn't there, but nor should ticking a config
        # row trigger a pointless re-download of an installed one.
        dep = self.by_id.get(item.requires)
        if dep and not dep.on and dep.state != "done":
            self.set_on(dep, True)

    def toggle_group(self, group):
        """Space on a group header ticks the whole group, or clears it if it's
        already fully ticked. Radio items keep their position either way."""
        plain = [it for it in group.items if not it.radio]
        target = not all(it.on for it in plain)
        for it in plain:
            self.set_on(it, target)

    def select_all(self, on):
        for it in self.items:
            if not it.radio:
                self.set_on(it, on)

    # ---------- update check ----------

    def run_check(self, recipe):
        """Run one recipe and return what to show: "latest", "unknown", or the
        newer version (or "update" when the kind has no version to report)."""
        kind, target, probe = recipe
        if kind == "github":
            latest = version_of(latest_github_tag(target))
            local = version_of(probe)  # resolved by setup.sh before curses began
            if not latest or not local:
                return "unknown"
            return "latest" if latest == local else latest
        if kind == "brew":
            rc, out = run_cmd(["brew", "outdated", "--formula", target])
            if rc != 0:
                return "unknown"
            return "update" if out else "latest"
        if kind == "raw":
            # A vendored single-file helper: it's current if the installed copy
            # matches the one this run would install.
            if not probe:
                return "unknown"
            theirs, ours = read_file_or_url(target), read_file_or_url(probe)
            if theirs is None or ours is None:
                return "unknown"
            return "latest" if theirs.strip() == ours.strip() else "update"
        return "unknown"

    def check_updates(self):
        """Ask each installed tool whether it's behind, and tick the ones that
        are. The lookups run concurrently, so one slow mirror can't add to the
        others, and only this thread ever touches curses."""
        todo = [it for it in self.items
                if it.ident in self.checks and it.state == "done"]
        if not todo:
            self.notice = ("nothing installed to check" if self.checks
                           else "update checks unavailable")
            return
        results = {}
        for it in todo:
            it.update = "checking"
        workers = [threading.Thread(target=self.check_worker, args=(it, results),
                                    daemon=True) for it in todo]
        for w in workers:
            w.start()

        cancelled = False
        while any(w.is_alive() for w in workers):
            for it in todo:
                it.update = results.get(it.ident, "checking")
            self.notice = (f"checking for updates{self.ellipsis} "
                           f"{len(results)}/{len(todo)} — any key to stop")
            self.draw()
            if self.key_waiting():
                cancelled = True
                break
            time.sleep(0.15)

        for it in todo:
            it.update = results.get(it.ident, "" if cancelled else "unknown")
            if it.update not in ("", "latest", "unknown"):
                self.set_on(it, True)
        # A lookup may have provoked terminal chatter; drop it rather than
        # letting it arrive as keystrokes.
        curses.flushinp()
        if cancelled:
            self.notice = "update check stopped"
            return
        behind = sum(1 for it in todo if it.update not in ("latest", "unknown"))
        unknown = sum(1 for it in todo if it.update == "unknown")
        if behind:
            self.notice = f"{behind} update(s) available — ticked for install"
        elif unknown == len(todo):
            # Don't report "up to date" when we never got an answer.
            self.notice = f"could not check for updates ({unknown} failed)"
        else:
            self.notice = "everything up to date"
        if unknown and unknown != len(todo):
            self.notice += f" ({unknown} not checked)"

    def check_worker(self, item, results):
        """Runs off the main thread: lookups only, never curses."""
        try:
            results[item.ident] = self.run_check(self.checks[item.ident])
        except Exception:
            results[item.ident] = "unknown"

    def key_waiting(self):
        """True if a keypress is pending, without blocking on one."""
        self.s.nodelay(True)
        try:
            return self.s.get_wch() is not None
        except curses.error:
            return False
        finally:
            self.s.nodelay(False)

    # ---------- geometry ----------

    def geometry(self):
        rows, cols = self.s.getmaxyx()
        needed = len(self.rows) + 6  # borders, title, subtitle, footer
        # The minimums keep a cramped panel readable, but the terminal wins:
        # a panel drawn past the edge loses its border to clipping.
        w = min(max(MIN_W, int(cols * WIDTH_FRAC)), cols)
        h = max(int(rows * HEIGHT_FRAC), min(needed, rows - 2))
        h = min(max(MIN_H, h), rows)
        return max(0, (rows - h) // 2), max(0, (cols - w) // 2), h, w

    def viewport(self, h):
        """Rows available for the list: panel minus border, subtitle, footer."""
        return max(1, h - 5)

    # ---------- drawing ----------

    def addstr(self, y, x, text, attr=0):
        rows, cols = self.s.getmaxyx()
        if not (0 <= y < rows) or x >= cols:
            return
        try:
            self.s.addstr(y, x, text[: cols - x], attr)
        except curses.error:
            pass  # bottom-right cell always raises

    def draw_border(self, y0, x0, h, w):
        tl, tr, bl, br, hz, vt = self.box
        a = curses.color_pair(1)
        inner = w - 2
        self.addstr(y0, x0, tl + hz * inner + tr, a)
        self.addstr(y0 + h - 1, x0, bl + hz * inner + br, a)
        for y in range(y0 + 1, y0 + h - 1):
            self.addstr(y, x0, vt, a)
            self.addstr(y, x0 + w - 1, vt, a)

        title = " linux setup "
        self.addstr(y0, x0 + 2, title, a | curses.A_BOLD)
        n = len(self.selected())
        count = f" {n} selected " if n else " nothing selected "
        self.addstr(y0, x0 + w - 2 - len(count), count,
                    curses.color_pair(2) if n else a | curses.A_DIM)

    def state_tag(self, item, header=False):
        """The right-hand label: the group's install state on a header row, what
        an update check found if one has run, otherwise the row's own state."""
        if header:
            if item.state == "done":
                return "installed", curses.color_pair(2) | curses.A_DIM
            return "missing", curses.color_pair(3) | curses.A_DIM
        if item.update:
            if item.update == "checking":
                return "checking" + self.ellipsis, curses.A_DIM
            if item.update == "latest":
                return "up to date", curses.color_pair(2) | curses.A_DIM
            if item.update == "unknown":
                return "not checked", curses.A_DIM
            if item.update == "update":
                return "update ready", curses.color_pair(3)
            return f"{self.arrow} {item.update}", curses.color_pair(3)
        if item.tag == "none" or item.ident in self.probes:
            return "", 0
        if item.tag == "install":
            if item.state == "done":
                return "installed", curses.color_pair(2) | curses.A_DIM
            return "missing", curses.color_pair(3) | curses.A_DIM
        if item.state == "done":
            return "configured", curses.color_pair(2) | curses.A_DIM
        return "not set", curses.A_DIM

    def draw_row(self, y, x, width, index, kind, payload):
        focus = index == self.cursor
        attr = curses.A_REVERSE if focus else 0

        if kind == "gap":
            return
        if kind == "sub":  # heading above a radio set
            self.addstr(y, x, " " * width, attr)
            self.addstr(y, x + RADIO_INDENT, f"{payload}:"[: width - RADIO_INDENT - 1],
                        attr | curses.A_DIM)
            return
        if kind == "group":
            text = payload.label
            if payload.note:
                text += f" {self.sep} {payload.note}"
            self.addstr(y, x, " " * width, attr)
            self.addstr(y, x + 1, text[: width - 2],
                        attr | curses.color_pair(1) | curses.A_BOLD)
            probe = self.by_id.get(payload.probe)
            if probe:
                tag, tattr = self.state_tag(probe, header=True)
                self.addstr(y, x + width - 1 - len(tag), tag, attr | tattr)
            return

        item = payload
        # A radio sits one level deeper, under its heading, and wears round
        # brackets so it reads as one-of-many rather than an independent tick.
        box_x = x + (RADIO_INDENT if item.radio else 3)
        left, right = ("(", ")") if item.radio else ("[", "]")
        mark_colour = curses.color_pair(1 if item.radio else 4) | curses.A_BOLD
        self.addstr(y, x, " " * width, attr)
        self.addstr(y, box_x, left, attr | curses.A_DIM)
        self.addstr(y, box_x + 1, self.mark if item.on else " ",
                    attr | (mark_colour if item.on else 0))
        self.addstr(y, box_x + 2, right, attr | curses.A_DIM)

        tag, tattr = self.state_tag(item)
        label_x = box_x + 4
        room = width - (label_x - x) - 1 - (len(tag) + 2 if tag else 0)
        self.addstr(y, label_x, item.label[:max(0, room)],
                    attr | (curses.A_BOLD if item.on else 0))
        if tag:
            self.addstr(y, x + width - 1 - len(tag), tag, attr | tattr)

    def footer(self, width):
        """Widest hint line that fits — the panel is only 60% of the terminal,
        so on a narrow one the keys still have to be discoverable."""
        s = self.sep
        for hint in (f"space toggle {s} a all {s} n none {s} r reset {s} "
                     f"u updates {s} enter install {s} q quit",
                     f"space toggle {s} a all {s} n none {s} u updates {s} "
                     f"enter install {s} q quit",
                     f"space {s} a all {s} n none {s} u updates {s} enter install {s} q quit",
                     f"space {s} a all {s} n none {s} u updates {s} enter {s} q",
                     f"space {s} a {s} n {s} u {s} enter {s} q"):
            if len(hint) <= width:
                return hint
        return f"⏎ install {s} q quit"[:width]

    def draw(self):
        self.s.erase()
        y0, x0, h, w = self.geometry()
        self.draw_border(y0, x0, h, w)

        x = x0 + PAD
        width = w - 2 * PAD
        head = self.notice or self.subtitle
        if head and not self.utf8:
            head = fold_ascii(head)  # notices are built at runtime, not at init
        if head:
            self.addstr(y0 + 1, x, head[:width],
                        curses.color_pair(1) if self.notice else curses.A_DIM)

        view = self.viewport(h)
        self.clamp_scroll(view)
        top = y0 + 3
        for i in range(self.scroll, min(self.scroll + view, len(self.rows))):
            kind, payload = self.rows[i]
            self.draw_row(top + (i - self.scroll), x, width, i, kind, payload)

        # Scroll hints replace the right border character at the first/last
        # visible row, so they never eat into a label.
        last = min(self.scroll + view, len(self.rows)) - self.scroll - 1
        if self.scroll:
            self.addstr(top, x0 + w - 1, self.up, curses.color_pair(1))
        if self.scroll + view < len(self.rows):
            self.addstr(top + last, x0 + w - 1, self.down, curses.color_pair(1))

        self.addstr(y0 + h - 2, x, self.footer(width), curses.A_DIM)
        self.s.refresh()

    # ---------- input ----------

    def clamp_scroll(self, view):
        if self.cursor < self.scroll:
            self.scroll = self.cursor
        elif self.cursor >= self.scroll + view:
            self.scroll = self.cursor - view + 1
        self.scroll = max(0, min(self.scroll, max(0, len(self.rows) - view)))

    def move(self, delta):
        n = len(self.rows)
        i = self.cursor
        for _ in range(n):
            i = (i + delta) % n
            if self.rows[i][0] not in ("gap", "sub"):
                self.cursor = i
                return

    def activate(self):
        kind, payload = self.rows[self.cursor]
        if kind == "group":
            self.toggle_group(payload)
        elif kind == "item":
            self.set_on(payload, not payload.on)

    def drain_escape(self):
        """Consume the tail of an unrecognised escape sequence. Returns True if
        there was one (so the escape wasn't a bare 'quit' keypress)."""
        found = False
        self.s.nodelay(True)
        try:
            while True:
                try:
                    if self.s.get_wch() is None:
                        break
                except curses.error:
                    break  # nothing pending
                found = True
        finally:
            self.s.nodelay(False)
        return found

    def run(self):
        while True:
            self.draw()
            try:
                key = self.s.get_wch()
            except (curses.error, KeyboardInterrupt):
                return False
            if key in ("q", "Q", "\x03"):
                return False
            if key == "\x1b":
                # A lone escape means quit, but an escape with more input behind
                # it is an unrecognised key sequence (a terminal sending
                # normal-mode arrows where ncurses expects application-mode
                # ones). Swallow those instead of quitting on an arrow key.
                if self.drain_escape():
                    continue
                return False
            if key in ("\n", "\r", curses.KEY_ENTER):
                return True
            if key in ("j", curses.KEY_DOWN):
                self.move(1)
            elif key in ("k", curses.KEY_UP):
                self.move(-1)
            elif key in (" ", "x", "X", curses.KEY_RIGHT):
                self.activate()
            elif key in ("a", "A"):
                self.select_all(True)
            elif key in ("n", "N"):
                self.select_all(False)
            elif key in ("r", "R"):
                self.reset_selection()
                self.notice = ""
            elif key in ("u", "U"):
                self.check_updates()
            elif key in ("g", curses.KEY_HOME):
                self.cursor = 0
                self.move(1)
                self.move(-1)
            elif key in ("G", curses.KEY_END):
                self.cursor = len(self.rows) - 1
                self.move(-1)
                self.move(1)
            elif key == curses.KEY_NPAGE:
                for _ in range(5):
                    self.move(1)
            elif key == curses.KEY_PPAGE:
                for _ in range(5):
                    self.move(-1)
            elif key == curses.KEY_RESIZE:
                self.scroll = 0


def main(argv):
    if "--list-tasks" in argv:
        # Lets `setup.sh --check-tasks` prove the two task tables agree.
        print("\n".join(it.ident for it in manifest()[1]))
        return 0
    if len(argv) not in (3, 4):
        sys.stderr.write(__doc__.split("\n\n")[2] + "\n")
        return 2

    state_file, out_file = argv[1], argv[2]
    checks = read_checks(argv[3] if len(argv) > 3 else "")
    subtitle, states = read_state(state_file)
    groups, items = manifest()
    unknown = [it.ident for it in items if it.ident not in states]
    if unknown:
        sys.stderr.write("setup_tui: no state for: %s\n" % ", ".join(unknown))
        return 2
    for it in items:
        it.state = states[it.ident]

    picker = [None]

    def run(screen):
        picker[0] = Picker(screen, subtitle, groups, items, checks)
        return picker[0].run()

    locale.setlocale(locale.LC_ALL, "")
    try:
        chose = start_curses(run)
    except NoTerminal as exc:
        # Exit 3 so setup.sh can drop to its plain list instead of reading this
        # as "the user quit" — and no traceback, it isn't a crash.
        sys.stderr.write(
            "setup_tui: cannot draw on TERM=%s (no terminfo entry, or no\n"
            "  cursor addressing); falling back\n" % (exc.args[0] or "unset"))
        return 3
    if not chose:
        return 1
    with open(out_file, "w", encoding="utf-8") as fh:
        for ident in picker[0].selected():
            fh.write(ident + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
