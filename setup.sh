#!/usr/bin/env bash
set -euo pipefail

# ---------- output helpers ----------
c_reset=$'\033[0m'; c_bold=$'\033[1m'
c_blue=$'\033[34m'; c_green=$'\033[32m'; c_yellow=$'\033[33m'; c_red=$'\033[31m'

info() { printf '%s==>%s %s\n'  "$c_blue"   "$c_reset" "$*"; }
ok()   { printf '%s ok%s %s\n'  "$c_green"  "$c_reset" "$*"; }
warn() { printf '%swarn%s %s\n' "$c_yellow" "$c_reset" "$*" >&2; }
err()  { printf '%serr %s %s\n' "$c_red"    "$c_reset" "$*" >&2; }
step() { printf '\n%s%s%s\n' "$c_bold" "$*" "$c_reset"; }

# ---------- prompt ----------
# Read from /dev/tty so `curl ... | bash` still gets user input
# (the pipe holds stdin, so plain `read` would see EOF).
prompt_yn() {
  local question="$1" default="${2:-n}" answer prompt
  case "$default" in y|Y) prompt="[Y/n/q]" ;; *) prompt="[y/N/q]" ;; esac
  while :; do
    printf '%s %s ' "$question" "$prompt" >/dev/tty
    read -r answer </dev/tty || answer=""
    answer="${answer:-$default}"
    case "$answer" in
      y|Y|yes|YES) return 0 ;;
      n|N|no|NO)   return 1 ;;
      q|Q|quit|QUIT) printf 'aborted by user\n' >/dev/tty; exit 0 ;;
      *) printf 'please answer y, n, or q to quit\n' >/dev/tty ;;
    esac
  done
}

# ---------- environment ----------
OS="$(uname -s)"

# macOS installs via Homebrew, which must NOT run under sudo and lives in a
# user-writable prefix — so we never elevate there. Linux still needs root/sudo
# for its package manager and /usr/local/bin installs.
SUDO=""
if [[ "$OS" != "Darwin" && $EUID -ne 0 ]]; then
  if command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
  else
    err "needs root or sudo"; exit 1
  fi
fi

DISTRO_ID=""
DISTRO_LIKE=""
PKG_MGR=""
detect_distro() {
  if [[ "$OS" == "Darwin" ]]; then
    DISTRO_ID="macos"
    if [[ "$(uname -m)" != "arm64" ]]; then
      warn "Intel Macs are not supported — Apple Silicon only"
    fi
    if command -v brew >/dev/null 2>&1; then
      PKG_MGR="brew"
    fi
    info "distro: macos $(sw_vers -productVersion 2>/dev/null || true), pkg: ${PKG_MGR:-none (install Homebrew from https://brew.sh)}"
    return 0
  fi
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    DISTRO_ID="${ID:-}"
    DISTRO_LIKE="${ID_LIKE:-}"
  fi
  if   command -v apt-get >/dev/null 2>&1; then PKG_MGR="apt"
  elif command -v dnf     >/dev/null 2>&1; then PKG_MGR="dnf"
  elif command -v pacman  >/dev/null 2>&1; then PKG_MGR="pacman"
  elif command -v zypper  >/dev/null 2>&1; then PKG_MGR="zypper"
  elif command -v apk     >/dev/null 2>&1; then PKG_MGR="apk"
  fi
  info "distro: ${DISTRO_ID:-unknown}${DISTRO_LIKE:+ (like: $DISTRO_LIKE)}, pkg: ${PKG_MGR:-none}"
}

is_debian_like() {
  [[ "$DISTRO_ID" == "debian" || "$DISTRO_ID" == "ubuntu" || "$DISTRO_LIKE" == *debian* ]]
}

# Refresh package index (per manager). Tracked so we only do it once per run.
_pkg_updated=0
pkg_update() {
  [[ $_pkg_updated -eq 1 ]] && return 0
  case "$PKG_MGR" in
    brew)   brew update ;;
    apt)    $SUDO apt-get update -qq ;;
    dnf)    $SUDO dnf -q makecache ;;
    pacman) $SUDO pacman -Sy --noconfirm ;;
    zypper) $SUDO zypper --non-interactive refresh ;;
    apk)    $SUDO apk update ;;
    *) err "no supported package manager"; return 1 ;;
  esac
  _pkg_updated=1
}

# Install one or more packages via the detected manager.
pkg_install() {
  pkg_update
  case "$PKG_MGR" in
    brew)   brew install "$@" ;;
    apt)    $SUDO apt-get install -y --no-install-recommends "$@" ;;
    dnf)    $SUDO dnf install -y "$@" ;;
    pacman) $SUDO pacman -S --needed --noconfirm "$@" ;;
    zypper) $SUDO zypper --non-interactive install "$@" ;;
    apk)    $SUDO apk add "$@" ;;
    *) err "no supported package manager"; return 1 ;;
  esac
}

# Base URL the vendored files (aliastui.py, zth) are fetched from. Resolved by
# resolve_gitea_base() (called from main) with this precedence:
#   1. an explicit GITEA_BASE env var — highest, for curl|bash on a new host:
#        GITEA_BASE="http://host:3002/owner/Linux_Install_helper/raw/branch/main" \
#          bash <(curl -fsSL "$GITEA_BASE/setup.sh")
#   2. auto-detected from the git 'origin' remote, when run from a clone
#   3. the hardcoded default below
GITEA_BASE="${GITEA_BASE:-}"
_GITEA_BASE_DEFAULT="https://raw.githubusercontent.com/sIRwa2/Linux_Install_helper/main"

# Directory this script lives in. Under curl|bash there is no clone to detect
# from (this resolves to something like /dev/fd), which is fine — we fall back.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)" || SCRIPT_DIR="."

# Map a git remote URL (+branch) to a raw-file base URL. Handles GitHub and
# self-hosted Gitea/Forgejo over http(s); returns 1 for forms we can't map
# (e.g. non-GitHub ssh remotes) so the caller falls back.
git_remote_to_raw_base() {
  local url="${1%.git}" branch="${2:-main}"
  case "$url" in
    https://github.com/*) echo "https://raw.githubusercontent.com/${url#https://github.com/}/$branch" ;;
    git@github.com:*)     echo "https://raw.githubusercontent.com/${url#git@github.com:}/$branch" ;;
    http://*|https://*)   echo "$url/raw/branch/$branch" ;;
    *) return 1 ;;
  esac
}

# When run from a git working tree, derive the base URL from 'origin' so a copy
# of this repo on another Gitea needs no config. Returns 1 under curl|bash (no
# repo) or when the remote form isn't mappable.
detect_gitea_base() {
  command -v git >/dev/null 2>&1 || return 1
  local root url branch
  root="$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null)" || return 1
  url="$(git -C "$root" remote get-url origin 2>/dev/null)" || return 1
  [[ -n "$url" ]] || return 1
  branch="$(git -C "$root" rev-parse --abbrev-ref HEAD 2>/dev/null)"
  [[ -z "$branch" || "$branch" == "HEAD" ]] && branch="main"
  git_remote_to_raw_base "$url" "$branch"
}

# Resolve GITEA_BASE via the precedence above and report which source won.
resolve_gitea_base() {
  local detected
  if [[ -n "$GITEA_BASE" ]]; then
    info "download base: $GITEA_BASE (from GITEA_BASE)"
  elif detected="$(detect_gitea_base)"; then
    GITEA_BASE="$detected"
    info "download base: $GITEA_BASE (auto-detected from git origin)"
  else
    GITEA_BASE="$_GITEA_BASE_DEFAULT"
    info "download base: $GITEA_BASE (default)"
  fi
}

# Download a vendored file (by basename) from GITEA_BASE into $2. If the fetch
# fails — commonly because the repo was copied to a different Gitea and the old
# host is unreachable — prompt for an alternate base URL and retry, rather than
# failing silently. The chosen base persists for the rest of the run (so a fix
# during one install carries over to the next). Reads from /dev/tty so it still
# works under `curl ... | bash`.
fetch_raw() {
  local name="$1" dest="$2" newbase
  while :; do
    if curl -fsSL -o "$dest" "${GITEA_BASE%/}/$name"; then
      return 0
    fi
    err "could not download '$name' from ${GITEA_BASE%/}"
    warn "the host may be unreachable (e.g. this repo was copied to another Gitea)."
    if [[ ! -r /dev/tty ]]; then
      err "no terminal to prompt on; set GITEA_BASE to a reachable raw base URL and re-run"
      return 1
    fi
    printf 'enter the raw base URL to fetch from (blank to abort): ' >/dev/tty
    read -r newbase </dev/tty || newbase=""
    [[ -z "$newbase" ]] && { err "download aborted"; return 1; }
    GITEA_BASE="$newbase"
  done
}

# Resolve a vendored file ($1) to a local path, stored in RAW_PATH. Prefers the
# copy next to this script — present when run from a clone, so installs work
# with no network at all, even if the origin host is unreachable. Otherwise
# (curl|bash, where there is no local copy) downloads it into $2 via fetch_raw.
RAW_PATH=""
obtain_raw() {
  local name="$1" dest="$2"
  if [[ -f "$SCRIPT_DIR/$name" ]]; then
    info "using local $name from $SCRIPT_DIR (no download)"
    RAW_PATH="$SCRIPT_DIR/$name"
    return 0
  fi
  fetch_raw "$name" "$dest" || return 1
  RAW_PATH="$dest"
}

# ---------- tasks ----------
# Pass "force" to (re)install the latest version even when already present —
# this is how update_tool refreshes an existing install. On macOS that means
# `brew upgrade`; on Linux the download path always fetches latest and overwrites.
install_micro() {
  local force=0; [[ "${1:-}" == force ]] && force=1
  if [[ $force -eq 0 ]] && command -v micro >/dev/null 2>&1; then
    ok "micro already installed ($(micro -version 2>/dev/null | head -1))"
    return 0
  fi
  [[ $force -eq 1 ]] || step "installing micro"
  if [[ "$OS" == "Darwin" ]]; then
    if [[ $force -eq 1 ]]; then brew upgrade micro 2>/dev/null || pkg_install micro; else pkg_install micro; fi
    [[ $force -eq 1 ]] || ok "micro installed via brew"
    return 0
  fi
  local tmp
  tmp=$(mktemp -d)
  ( cd "$tmp" && curl -fsSL https://getmic.ro | bash )
  $SUDO install -m 0755 "$tmp/micro" /usr/local/bin/micro
  rm -rf "$tmp"
  [[ $force -eq 1 ]] || ok "micro installed to /usr/local/bin/micro"
}

# Set micro's colorscheme without clobbering other keys in settings.json.
# Defaults to 'simple' (a built-in scheme).
configure_micro_theme() {
  if ! command -v micro >/dev/null 2>&1; then
    warn "micro not installed; skipping theme config"
    return 0
  fi
  command -v jq >/dev/null 2>&1 || pkg_install jq

  local theme="${1:-simple}"
  local cfg="$HOME/.config/micro/settings.json"
  mkdir -p "$(dirname "$cfg")"
  [[ -s "$cfg" ]] || echo '{}' > "$cfg"

  local tmp
  tmp=$(mktemp)
  jq --arg theme "$theme" '.colorscheme = $theme | .clipboard = "terminal"' "$cfg" > "$tmp" && mv "$tmp" "$cfg"
  ok "set micro colorscheme to '$theme' and clipboard to 'terminal' in $cfg"
}

# Add 'alias m=micro' to the shared alias file (migrating any old inline block).
configure_micro_alias() {
  if ! command -v micro >/dev/null 2>&1; then
    warn "micro not installed; skipping alias"
    return 0
  fi
  local rc; rc="$(_login_rc)" || { warn "unsupported login shell for alias: $(basename "${SHELL:-/bin/bash}")"; return 0; }
  # Migrate: drop the pre-convergence inline rc block (aliases now live in the
  # shared file). Safe no-op if it was never there.
  remove_block "$rc" "# linux.sh: micro alias" "# end linux.sh: micro alias"
  add_alias m micro || return 0
  info "run 'source $rc' or open a new shell to use 'm'"
}

install_zellij() {
  local force=0; [[ "${1:-}" == force ]] && force=1
  if [[ $force -eq 0 ]] && command -v zellij >/dev/null 2>&1; then
    ok "zellij already installed ($(zellij --version))"
    return 0
  fi
  [[ $force -eq 1 ]] || step "installing zellij"
  if [[ "$OS" == "Darwin" ]]; then
    if [[ $force -eq 1 ]]; then brew upgrade zellij 2>/dev/null || pkg_install zellij; else pkg_install zellij; fi
    [[ $force -eq 1 ]] || ok "zellij installed via brew"
    return 0
  fi
  local arch asset tmp
  case "$(uname -m)" in
    x86_64)        arch="x86_64-unknown-linux-musl" ;;
    aarch64|arm64) arch="aarch64-unknown-linux-musl" ;;
    *) err "unsupported arch for zellij: $(uname -m)"; return 1 ;;
  esac
  asset="zellij-${arch}.tar.gz"
  tmp=$(mktemp -d)
  curl -fsSL -o "$tmp/zellij.tar.gz" \
    "https://github.com/zellij-org/zellij/releases/latest/download/${asset}"
  tar -xzf "$tmp/zellij.tar.gz" -C "$tmp"
  $SUDO install -m 0755 "$tmp/zellij" /usr/local/bin/zellij
  rm -rf "$tmp"
  [[ $force -eq 1 ]] || ok "zellij installed to /usr/local/bin/zellij"
}

install_yazi() {
  local force=0; [[ "${1:-}" == force ]] && force=1
  if [[ $force -eq 0 ]] && command -v yazi >/dev/null 2>&1; then
    ok "yazi already installed ($(yazi --version 2>/dev/null | head -1))"
    return 0
  fi
  [[ $force -eq 1 ]] || step "installing yazi"
  if [[ "$OS" == "Darwin" ]]; then
    if [[ $force -eq 1 ]]; then brew upgrade yazi 2>/dev/null || pkg_install yazi; else pkg_install yazi; fi
    [[ $force -eq 1 ]] || ok "yazi installed via brew"
    return 0
  fi
  command -v unzip >/dev/null 2>&1 || pkg_install unzip
  local arch asset tmp dir
  case "$(uname -m)" in
    x86_64)        arch="x86_64-unknown-linux-musl" ;;
    aarch64|arm64) arch="aarch64-unknown-linux-musl" ;;
    *) err "unsupported arch for yazi: $(uname -m)"; return 1 ;;
  esac
  asset="yazi-${arch}.zip"
  tmp=$(mktemp -d)
  curl -fsSL -o "$tmp/yazi.zip" \
    "https://github.com/sxyazi/yazi/releases/latest/download/${asset}"
  unzip -q "$tmp/yazi.zip" -d "$tmp"
  dir="$tmp/yazi-${arch}"
  $SUDO install -m 0755 "$dir/yazi" /usr/local/bin/yazi
  $SUDO install -m 0755 "$dir/ya"   /usr/local/bin/ya
  rm -rf "$tmp"
  [[ $force -eq 1 ]] || ok "yazi installed to /usr/local/bin/yazi"
}

# Write a minimal yazi.toml that overrides the 'edit' opener to use $EDITOR
# (falling back to micro). Only writes if no config exists or the existing
# one carries our marker — never clobbers a hand-written yazi.toml.
configure_yazi_editor() {
  if ! command -v yazi >/dev/null 2>&1; then
    warn "yazi not installed; skipping editor config"
    return 0
  fi
  local cfg="$HOME/.config/yazi/yazi.toml"
  mkdir -p "$(dirname "$cfg")"
  if [[ -f "$cfg" ]] && ! grep -qF "# linux.sh: yazi config" "$cfg"; then
    warn "$cfg exists and was not written by linux.sh; skipping"
    return 0
  fi
  cat > "$cfg" <<'EOF'
# linux.sh: yazi config
[mgr]
ratio = [ 2, 3, 5 ]

[opener]
edit = [
  { run = "${EDITOR:-micro} %s", desc = "$EDITOR", for = "unix", block = true },
]

# Folders should cd / reveal, not open in $EDITOR. prepend_rules wins over defaults.
[open]
prepend_rules = [
  { url = "*/", use = [ "open", "reveal" ] },
]
EOF
  ok "wrote yazi opener config to $cfg (\$EDITOR/micro for files, cd for folders)"
}

# Install the 'y' shell wrapper for yazi. It must be a function, not a plain
# alias: on quit yazi writes its last directory to a temp file and the wrapper
# cd's the parent shell there. A function can't live in the shared alias file
# (aliastui rewrites that file and strips anything that isn't an 'alias' line),
# so it goes in a guarded block in the login rc — same pattern as zellij's
# auto-start block. Any old 'alias y=yazi' is removed so it can't shadow it.
configure_yazi_alias() {
  if ! command -v yazi >/dev/null 2>&1; then
    warn "yazi not installed; skipping alias"
    return 0
  fi
  local rc; rc="$(_login_rc)" || { warn "unsupported login shell for alias: $(basename "${SHELL:-/bin/bash}")"; return 0; }
  # Drop any 'alias y=...' from the shared alias file: an alias would win over
  # the function during interactive expansion, defeating the cd-on-quit fix.
  local af; if af="$(_alias_file)" && [[ -f "$af" ]]; then
    local tmp; tmp=$(mktemp)
    grep -vE "^alias y=" "$af" > "$tmp" && mv "$tmp" "$af" || rm -f "$tmp"
  fi
  # (Re)write the wrapper block idempotently.
  remove_block "$rc" "# linux.sh: yazi alias" "# end linux.sh: yazi alias"
  cat >>"$rc" <<'EOF'

# linux.sh: yazi alias
y() {
    local tmp; tmp="$(mktemp -t "yazi-cwd.XXXXXX")"
    yazi "$@" --cwd-file="$tmp"
    if cwd="$(command cat -- "$tmp")" && [ -n "$cwd" ] && [ "$cwd" != "$PWD" ]; then
        builtin cd -- "$cwd"
    fi
    rm -f -- "$tmp"
}
# end linux.sh: yazi alias
EOF
  ok "added 'y' cd-on-quit wrapper to $rc"
  info "run 'source $rc' or open a new shell to use 'y'"
}

# aliastui — a dependency-free Python/curses TUI for editing shell aliases.
# The single-file script is vendored in THIS repo (alongside setup.sh), so it
# installs from the helper's own raw URL — no brew formula, no separate repo.
# Depends only on python3 (curses is stdlib). Fetched from GITEA_BASE.

install_aliastui() {
  if command -v aliastui >/dev/null 2>&1; then
    ok "aliastui already installed ($(aliastui --version 2>/dev/null))"
    return 0
  fi
  step "installing aliastui"
  command -v python3 >/dev/null 2>&1 || pkg_install python3
  # /usr/local/bin usually needs root on Linux ($SUDO) and on Apple Silicon
  # (where Homebrew lives elsewhere, so it isn't user-writable).
  local dest_dir="/usr/local/bin" sudo_cmd="$SUDO"
  [[ "$OS" == "Darwin" && ! -w "$dest_dir" ]] && sudo_cmd="sudo"
  local tmp
  tmp=$(mktemp)
  obtain_raw "aliastui.py" "$tmp" || { rm -f "$tmp"; return 1; }
  $sudo_cmd install -d "$dest_dir"
  $sudo_cmd install -m 0755 "$RAW_PATH" "$dest_dir/aliastui"
  rm -f "$tmp"
  ok "aliastui installed to $dest_dir/aliastui"
  configure_aliastui_alias
}

# Add 'alias a=aliastui' to the shared alias file (same mechanism as the
# micro/yazi aliases). Called automatically after install, and available as a
# standalone menu action.
configure_aliastui_alias() {
  if ! command -v aliastui >/dev/null 2>&1; then
    warn "aliastui not installed; skipping alias"
    return 0
  fi
  local rc; rc="$(_login_rc)" || { warn "unsupported login shell for alias: $(basename "${SHELL:-/bin/bash}")"; return 0; }
  add_alias a aliastui || return 0
  info "run 'source $rc' or open a new shell to use 'a'"
}

# Wire the 'aliases' shell function + alias-file sourcing into the login rc.
# aliastui manages its own idempotent block, so we just delegate to it.
configure_aliastui_shell() {
  if ! command -v aliastui >/dev/null 2>&1; then
    warn "aliastui not installed; skipping shell wiring"
    return 0
  fi
  aliastui install
  local rc; rc="$(_login_rc)" && info "run 'source $rc' or open a new shell to use 'aliases'"
}

# Remove aliastui's shell block (its own uninstall handles the rc edit).
remove_aliastui_shell() {
  if ! command -v aliastui >/dev/null 2>&1; then
    warn "aliastui not installed; nothing to remove"
    return 0
  fi
  aliastui uninstall
}

# Which rc file do our shell additions (aliases, zellij auto-start) live in?
# Based on the login shell — zsh on macOS, bash on most Linux.
_login_rc() {
  case "$(basename "${SHELL:-/bin/bash}")" in
    bash) printf '%s' "$HOME/.bashrc" ;;
    zsh)  printf '%s' "$HOME/.zshrc" ;;
    *) return 1 ;;
  esac
}

# The shared alias file — the single source of truth for all aliases. Matches
# aliastui's own defaults so the TUI (if installed) edits the same file. Honors
# ALIASTUI_FILE if the user overrode it.
_alias_file() {
  if [[ -n "${ALIASTUI_FILE:-}" ]]; then printf '%s' "$ALIASTUI_FILE"; return 0; fi
  case "$(basename "${SHELL:-/bin/bash}")" in
    bash) printf '%s' "$HOME/.bash_aliases" ;;
    zsh)  printf '%s' "$HOME/.zsh_aliases" ;;
    *) return 1 ;;
  esac
}

# Ensure the shared alias file exists and is sourced from the login rc. This is
# what makes aliases work even when aliastui is NOT installed — aliastui is then
# just an optional editor over the same file. Idempotent via a marker block.
ensure_alias_file_sourced() {
  local rc af
  rc="$(_login_rc)" || { warn "unsupported login shell for aliases: $(basename "${SHELL:-/bin/bash}")"; return 1; }
  af="$(_alias_file)" || return 1
  touch "$af"
  grep -qF "# linux.sh: source aliases" "$rc" 2>/dev/null && return 0
  cat >>"$rc" <<EOF

# linux.sh: source aliases
[ -f "$af" ] && . "$af"
# end linux.sh: source aliases
EOF
  ok "added alias-file sourcing to $rc ($af)"
}

# Add 'alias NAME=CMD' to the shared alias file (and ensure it's sourced).
# Idempotency keys on the alias LINE, not a comment — aliastui rewrites the file
# on save and strips comments, so a marker would not survive a TUI edit.
add_alias() {
  local name="$1" cmd="$2" af
  ensure_alias_file_sourced || return 1
  af="$(_alias_file)" || return 1
  if grep -qE "^alias ${name}=" "$af" 2>/dev/null; then
    ok "alias '$name' already defined in $af"
    return 0
  fi
  printf "alias %s='%s'\n" "$name" "$cmd" >>"$af"
  ok "added 'alias $name=$cmd' to $af"
}

# Strip a begin/end marked block (and a blank line before it) from a file.
remove_block() {
  local file="$1" begin="$2" end="$3" tmp
  [[ -f "$file" ]] || return 0
  tmp=$(mktemp)
  awk -v b="$begin" -v e="$end" '
    index($0,b){ if (prev!="") print prev; prev=""; skip=1; next }
    skip{ if (index($0,e)) skip=0; next }
    { if (prev!="") print prev; prev=$0 }
    END{ if (prev!="") print prev }
  ' "$file" > "$tmp" && mv "$tmp" "$file"
}

# Append a guarded auto-start block to the user's shell rc.
# mode 'reconnect' (default): attach to the most recent active session, create
# one if none. mode 'new': always start a fresh session. Mutually exclusive —
# the block is rewritten so switching modes replaces the old one.
configure_zellij_autostart() {
  if ! command -v zellij >/dev/null 2>&1; then
    warn "zellij not installed; skipping auto-start"
    return 0
  fi
  local mode="${1:-reconnect}" rc
  rc="$(_login_rc)" || { warn "unsupported login shell for auto-start: $(basename "${SHELL:-/bin/bash}")"; return 0; }

  remove_block "$rc" "# linux.sh: zellij auto-start" "# end linux.sh: zellij auto-start"
  # __MODE__ is substituted below; the rest is written literally.
  cat >>"$rc" <<EOF

# linux.sh: zellij auto-start
# mode: 'reconnect' resumes your most recent session; 'new' starts fresh.
# Override per-shell by exporting ZELLIJ_AUTOSTART_MODE before this block.
: "\${ZELLIJ_AUTOSTART_MODE:=$mode}"
if [ -z "\$ZELLIJ" ] && [ -n "\$PS1" ] && command -v zellij >/dev/null 2>&1; then
  if [ "\$ZELLIJ_AUTOSTART_MODE" = "new" ]; then
    zellij
  else
    _zj_last="\$(zellij list-sessions -n 2>/dev/null | grep -v EXITED | tail -n1 | awk '{print \$1}')"
    if [ -n "\$_zj_last" ]; then zellij attach "\$_zj_last"; else zellij attach -c; fi
    unset _zj_last
  fi
  [ "\$ZELLIJ_AUTO_EXIT" = "true" ] && exit
fi
# end linux.sh: zellij auto-start
EOF
  if [[ "$mode" == "new" ]]; then
    ok "set zellij auto-start in $rc to start a fresh session each terminal (ZELLIJ_AUTO_EXIT=true to exit shell on detach)"
  else
    ok "set zellij auto-start in $rc to reconnect to your most recent session (ZELLIJ_AUTO_EXIT=true to exit shell on detach)"
  fi
}

# Remove the zellij auto-start block from the user's shell rc.
disable_zellij_autostart() {
  local rc; rc="$(_login_rc)" || { warn "unsupported login shell"; return 0; }
  if ! grep -qF "# linux.sh: zellij auto-start" "$rc" 2>/dev/null; then
    ok "zellij auto-start not present in $rc"
    return 0
  fi
  remove_block "$rc" "# linux.sh: zellij auto-start" "# end linux.sh: zellij auto-start"
  ok "removed zellij auto-start from $rc"
}

# Move risky Ctrl chords to Ctrl+Shift so a stray keypress can't disrupt the
# session: quit (Ctrl+q, kills the session) and scroll-mode entry (Ctrl+s, which
# many terminals also swallow as XOFF flow control). zellij honors only the FIRST
# keybinds block, so we can't append our own — we edit the existing bindings in
# place (or write a fresh config if none exists). Pure-bash line rewrite keeps
# this portable across sed/awk variants.
configure_zellij_quit() {
  if ! command -v zellij >/dev/null 2>&1; then
    warn "zellij not installed; skipping keybind rebind"
    return 0
  fi
  local cfg="$HOME/.config/zellij/config.kdl"
  mkdir -p "$(dirname "$cfg")"

  if [[ -f "$cfg" ]] && zellij_quit_set; then
    ok "zellij Ctrl+q/Ctrl+s already rebound to Ctrl+Shift in $cfg"
    return 0
  fi

  if [[ ! -f "$cfg" ]]; then
    cat > "$cfg" <<'EOF'
// linux.sh: move risky chords to Ctrl+Shift so a stray key can't disrupt the
// session — quit (Ctrl+q) and scroll-mode entry (Ctrl+s, often eaten as XOFF).
// Built on top of zellij's defaults (clear-defaults stays off here).
keybinds {
    shared_except "locked" {
        unbind "Ctrl q"
        bind "Ctrl Shift q" { Quit; }
        unbind "Ctrl s"
        bind "Ctrl Shift s" { SwitchToMode "Scroll"; }
    }
}
EOF
    ok "wrote zellij config rebinding Ctrl+q/Ctrl+s to Ctrl+Shift in $cfg"
    warn "Ctrl+Shift+q/Ctrl+Shift+s need a terminal that passes those combos (e.g. Kitty keyboard protocol); otherwise those actions are simply disabled"
    return 0
  fi

  # Existing config: replace the default 'bind "Ctrl q" { Quit; }' and
  # 'bind "Ctrl s" { SwitchToMode "Scroll"; }' lines in place, each preceded by an
  # unbind so a default chord can't resurface on configs without clear-defaults.
  local req='^[[:space:]]*bind[[:space:]]+"Ctrl q"[[:space:]]*\{[[:space:]]*Quit[[:space:]]*;?[[:space:]]*\}[[:space:]]*$'
  local res='^[[:space:]]*bind[[:space:]]+"Ctrl s"[[:space:]]*\{[[:space:]]*SwitchToMode[[:space:]]+"Scroll"[[:space:]]*;?[[:space:]]*\}[[:space:]]*$'
  local tmp indent line replaced_q=0 replaced_s=0
  tmp=$(mktemp)
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ $req ]]; then
      indent="${line%%bind*}"
      printf '%sunbind "Ctrl q"\n'               "$indent" >>"$tmp"
      printf '%sbind "Ctrl Shift q" { Quit; }\n'  "$indent" >>"$tmp"
      replaced_q=1
    elif [[ "$line" =~ $res ]]; then
      indent="${line%%bind*}"
      printf '%sunbind "Ctrl s"\n'                                "$indent" >>"$tmp"
      printf '%sbind "Ctrl Shift s" { SwitchToMode "Scroll"; }\n'  "$indent" >>"$tmp"
      replaced_s=1
    else
      printf '%s\n' "$line" >>"$tmp"
    fi
  done < "$cfg"

  if [[ $replaced_q -eq 1 || $replaced_s -eq 1 ]]; then
    cp -- "$cfg" "$cfg.linuxsh.bak"
    mv "$tmp" "$cfg"
    ok "rebound zellij Ctrl+q/Ctrl+s -> Ctrl+Shift in $cfg (backup: $cfg.linuxsh.bak)"
    [[ $replaced_q -eq 1 ]] || warn "no default 'bind \"Ctrl q\" { Quit; }' found; quit left unchanged"
    [[ $replaced_s -eq 1 ]] || warn "no default 'bind \"Ctrl s\" { SwitchToMode \"Scroll\"; }' found; scroll left unchanged"
    warn "Ctrl+Shift+q/Ctrl+Shift+s need a terminal that passes those combos (e.g. Kitty keyboard protocol); otherwise those actions are simply disabled"
  else
    rm -f "$tmp"
    warn "no default Ctrl+q/Ctrl+s binds found in $cfg; not editing. Add inside your keybinds block:"
    {
      printf '    unbind "Ctrl q"\n'
      printf '    bind "Ctrl Shift q" { Quit; }\n'
      printf '    unbind "Ctrl s"\n'
      printf '    bind "Ctrl Shift s" { SwitchToMode "Scroll"; }\n'
    } >/dev/tty
  fi
}

# zth — quick Zellij theme switcher that previews each theme's colors. Vendored
# in THIS repo (alongside setup.sh) and installed from the helper's own raw URL,
# same as aliastui. Depends on zellij (for live config reload) and bash.
# Fetched from GITEA_BASE.

install_zth() {
  if command -v zth >/dev/null 2>&1; then
    ok "zth already installed"
    return 0
  fi
  step "installing zth"
  # /usr/local/bin usually needs root on Linux ($SUDO) and on Apple Silicon
  # (where Homebrew lives elsewhere, so it isn't user-writable).
  local dest_dir="/usr/local/bin" sudo_cmd="$SUDO"
  [[ "$OS" == "Darwin" && ! -w "$dest_dir" ]] && sudo_cmd="sudo"
  local tmp
  tmp=$(mktemp)
  obtain_raw "zth" "$tmp" || { rm -f "$tmp"; return 1; }
  $sudo_cmd install -d "$dest_dir"
  $sudo_cmd install -m 0755 "$RAW_PATH" "$dest_dir/zth"
  rm -f "$tmp"
  ok "zth installed to $dest_dir/zth"
}

# ---------- menu ----------
# Read a single menu choice from /dev/tty (so `curl ... | bash` still works).
prompt_choice() {
  local answer
  printf '%s%s%s ' "$c_bold" "$1" "$c_reset" >/dev/tty
  read -r answer </dev/tty || answer=""
  printf '%s' "$answer"
}

# Pause so task output stays on screen before the menu redraws.
pause() {
  printf '\n%spress enter to continue%s' "$c_blue" "$c_reset" >/dev/tty
  read -r _ </dev/tty || true
}

# Mark installed/missing next to a tool name in menus.
status_tag() {
  if command -v "$1" >/dev/null 2>&1; then
    printf '%s[installed]%s' "$c_green" "$c_reset"
  else
    printf '%s[missing]%s' "$c_yellow" "$c_reset"
  fi
}

# Tag for a config item: [configured] if the predicate succeeds, else [not set].
setting_tag() {
  if "$@" >/dev/null 2>&1; then
    printf '%s[configured]%s' "$c_green" "$c_reset"
  else
    printf '%s[not set]%s' "$c_yellow" "$c_reset"
  fi
}

# Predicates: do our settings already exist? (mirror the markers/keys the
# configure_* tasks write, so detection survives even if the tool is missing.)
micro_theme_set()  { grep -q '"colorscheme"'                "$HOME/.config/micro/settings.json" 2>/dev/null; }
micro_alias_set()  { local af; af="$(_alias_file)" || return 1; grep -qE "^alias m=" "$af" 2>/dev/null; }
yazi_editor_set()  { grep -qF "# linux.sh: yazi config"     "$HOME/.config/yazi/yazi.toml" 2>/dev/null; }
yazi_alias_set()   { local rc; rc="$(_login_rc)" || return 1; grep -qF "# linux.sh: yazi alias" "$rc" 2>/dev/null; }
# Active zellij auto-start mode: echoes 'new' | 'reconnect', or nothing if off.
zellij_mode() {
  local rc; rc="$(_login_rc)" || return 1
  grep -qF "# linux.sh: zellij auto-start" "$rc" 2>/dev/null || return 1
  if grep -q 'ZELLIJ_AUTOSTART_MODE:=new' "$rc" 2>/dev/null; then echo new; else echo reconnect; fi
}
zellij_new_set()       { [[ "$(zellij_mode)" == "new" ]]; }
zellij_reconnect_set() { [[ "$(zellij_mode)" == "reconnect" ]]; }
zellij_quit_set()      { local c="$HOME/.config/zellij/config.kdl"; grep -qE 'bind +"Ctrl Shift q" *\{ *Quit' "$c" 2>/dev/null && grep -qE 'bind +"Ctrl Shift s" *\{ *SwitchToMode +"Scroll"' "$c" 2>/dev/null; }
# aliastui writes its block between '# --- aliastui ---' markers in the rc.
aliastui_shell_set()   { local rc; rc="$(_login_rc)" || return 1; grep -qF "# --- aliastui ---" "$rc" 2>/dev/null; }
aliastui_alias_set()   { local af; af="$(_alias_file)" || return 1; grep -qE "^alias a=" "$af" 2>/dev/null; }

# Run a task, keeping the menu alive even if it fails (set -e safe).
run_task() { "$@" || warn "task did not complete"; pause; }

# Print a tool's version string (one line). micro uses `-version`; the rest --version.
_tool_version() {
  case "$1" in
    micro) micro -version 2>/dev/null | head -1 ;;
    *)     "$1" --version  2>/dev/null | head -1 ;;
  esac
}

# Re-install a single tool to the latest version and report the change. Skips
# tools that aren't installed yet (install them from their own menu first).
update_tool() {
  local name="$1" fn="$2" old new
  if ! command -v "$name" >/dev/null 2>&1; then
    info "$name not installed — skipping"
    return 0
  fi
  old="$(_tool_version "$name")"
  step "updating $name (current: ${old:-unknown})"
  if ! "$fn" force; then
    warn "$name update failed"
    return 1
  fi
  new="$(_tool_version "$name")"
  if [[ "$old" == "$new" ]]; then
    ok "$name already up to date (${new:-unknown})"
  else
    ok "$name updated: ${old:-unknown} -> ${new:-unknown}"
  fi
}

# Check for and install the latest micro/zellij/yazi. On Linux this re-fetches
# each project's "latest" release and overwrites the binary; on macOS it runs
# `brew upgrade`. Only touches tools that are already installed.
update_tools() {
  local any=0 t
  for t in micro zellij yazi; do
    if command -v "$t" >/dev/null 2>&1; then any=1; fi
  done
  if [[ $any -eq 0 ]]; then
    warn "none of micro/zellij/yazi are installed yet — install them first"
    return 0
  fi
  [[ "$PKG_MGR" == brew ]] && pkg_update   # refresh brew formulae once before upgrades
  update_tool micro  install_micro
  update_tool zellij install_zellij
  update_tool yazi   install_yazi
}

menu_micro() {
  while :; do
    step "micro  $(status_tag micro)"
    {
      printf '  1) install micro\n'
      printf '  2) set colorscheme + clipboard          %s\n' "$(setting_tag micro_theme_set)"
      printf "  3) add 'alias m=micro' to alias file     %s\n" "$(setting_tag micro_alias_set)"
      printf '  b) back\n'
    } >/dev/tty
    case "$(prompt_choice 'choice:')" in
      1) run_task install_micro ;;
      2) run_task configure_micro_theme simple ;;
      3) run_task configure_micro_alias ;;
      b|B|"") return ;;
      q|Q) exit 0 ;;
      *) warn "invalid choice" ;;
    esac
  done
}

menu_zellij() {
  while :; do
    step "zellij  $(status_tag zellij)"
    {
      printf '  1) install zellij\n'
      printf '  2) auto-start: fresh session each terminal    %s\n' "$(setting_tag zellij_new_set)"
      printf '  3) auto-start: reconnect to last session      %s\n' "$(setting_tag zellij_reconnect_set)"
      printf '  4) disable auto-start\n'
      printf '  5) rebind Ctrl+q/Ctrl+s -> Ctrl+Shift+q/s     %s\n' "$(setting_tag zellij_quit_set)"
      printf '  6) install zth (theme switcher + previews)    %s\n' "$(status_tag zth)"
      printf '  b) back\n'
    } >/dev/tty
    case "$(prompt_choice 'choice:')" in
      1) run_task install_zellij ;;
      2) run_task configure_zellij_autostart new ;;
      3) run_task configure_zellij_autostart reconnect ;;
      4) run_task disable_zellij_autostart ;;
      5) run_task configure_zellij_quit ;;
      6) run_task install_zth ;;
      b|B|"") return ;;
      q|Q) exit 0 ;;
      *) warn "invalid choice" ;;
    esac
  done
}

menu_yazi() {
  while :; do
    step "yazi  $(status_tag yazi)"
    {
      printf '  1) install yazi\n'
      printf '  2) set editor opener (micro / $EDITOR)   %s\n' "$(setting_tag yazi_editor_set)"
      printf "  3) add 'y' cd-on-quit wrapper to shell   %s\n" "$(setting_tag yazi_alias_set)"
      printf '  b) back\n'
    } >/dev/tty
    case "$(prompt_choice 'choice:')" in
      1) run_task install_yazi ;;
      2) run_task configure_yazi_editor ;;
      3) run_task configure_yazi_alias ;;
      b|B|"") return ;;
      q|Q) exit 0 ;;
      *) warn "invalid choice" ;;
    esac
  done
}

menu_aliastui() {
  while :; do
    step "aliastui  $(status_tag aliastui)"
    {
      printf '  1) install aliastui\n'
      printf "  2) add 'alias a=aliastui' to alias file  %s\n" "$(setting_tag aliastui_alias_set)"
      printf "  3) wire up shell ('aliases' command)     %s\n" "$(setting_tag aliastui_shell_set)"
      printf '  4) remove shell wiring\n'
      printf '  b) back\n'
    } >/dev/tty
    case "$(prompt_choice 'choice:')" in
      1) run_task install_aliastui ;;
      2) run_task configure_aliastui_alias ;;
      3) run_task configure_aliastui_shell ;;
      4) run_task remove_aliastui_shell ;;
      b|B|"") return ;;
      q|Q) exit 0 ;;
      *) warn "invalid choice" ;;
    esac
  done
}

# ---------- main ----------
main() {
  step "linux.sh setup"
  detect_distro
  resolve_gitea_base

  if [[ -z "$PKG_MGR" ]]; then
    if [[ "$OS" == "Darwin" ]]; then
      err "Homebrew not found — install it from https://brew.sh then re-run"
    else
      err "no supported package manager found (apt/dnf/pacman/zypper/apk)"
    fi
    exit 1
  fi
  if [[ "$OS" != "Darwin" ]] && ! is_debian_like; then
    warn "non-debian system; some tasks may not work"
    prompt_yn "continue anyway?" n || exit 0
  fi

  while :; do
    step "linux.sh setup — main menu"
    {
      printf '  1) micro    %s  (editor)\n'              "$(status_tag micro)"
      printf '  2) zellij   %s  (terminal multiplexer)\n' "$(status_tag zellij)"
      printf '  3) yazi     %s  (file manager)\n'         "$(status_tag yazi)"
      printf '  4) aliastui %s  (shell alias editor)\n'    "$(status_tag aliastui)"
      printf '  5) check for updates (micro/zellij/yazi)\n'
      printf '  q) quit\n'
    } >/dev/tty
    case "$(prompt_choice 'choice:')" in
      1) menu_micro ;;
      2) menu_zellij ;;
      3) menu_yazi ;;
      4) menu_aliastui ;;
      5) run_task update_tools ;;
      q|Q|"") break ;;
      *) warn "invalid choice" ;;
    esac
  done

  step "done"
}

main "$@"
