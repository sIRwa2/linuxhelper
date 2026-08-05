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
_GITEA_BASE_DEFAULT="https://raw.githubusercontent.com/sIRwa2/linuxhelper/main"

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
  alias_hint m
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

# Ask yazi itself whether its config parses, echoing the error when it doesn't.
# Using yazi as the validator beats grepping for the breakages we happen to know
# about: it catches all of them and quotes the real message, line number and all.
# --debug reports a parse failure without entering the TUI, and closing stdin
# stops it waiting on its "press enter to continue" prompt.
yazi_config_error() {
  command -v yazi >/dev/null 2>&1 || return 1
  local out
  out="$(yazi --debug </dev/null 2>&1)" || true
  [[ "$out" == *"TOML parse error"* ]] || return 1
  # Print the error block only — stop before the rest of the debug dump.
  awk '/TOML parse error/{f=1} f{ if ($0 == "" || $0 ~ /^Error:/) exit; print }' <<<"$out"
}

# Say something useful about a yazi.toml we've decided not to touch. Without
# this the task only reports that it's skipping, leaving yazi to fall back to
# preset settings on every start with no clue as to why.
report_yazi_config_error() {
  local cfg="$1" err
  err="$(yazi_config_error)" || return 0
  warn "yazi rejects $cfg, so it starts with preset settings until this is fixed:"
  printf '%s\n' "$err" | sed 's/^/    /' >&2
  # Keyed on yazi's own report, not on a guess about the file: [open] rules used
  # to take 'name' and 'run', and now take 'url' (or 'mime') plus 'use', which
  # names an entry under [opener]. Which field yazi names first varies with the
  # rule, so match the legacy key it quotes back as well as either complaint.
  if grep -qE 'name[[:space:]]*=|missing field `use`|`url` or `mime`' <<<"$err"; then
    cat >&2 <<'EOF'

    yazi renamed the [open] rule keys, so a rule like

        { name = "*.srt", run = "code" }

    needs both keys changed, plus the opener it now points at:

        [opener]
        code = [ { run = 'code "$@"', orphan = true, desc = "VS Code" } ]

        [open]
        prepend_rules = [ { url = "*.srt", use = "code" } ]
EOF
  fi
  info "or move it aside and re-run this task to use the helper's config instead"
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
    report_yazi_config_error "$cfg"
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
  local force=0; [[ "${1:-}" == force ]] && force=1
  if [[ $force -eq 0 ]] && command -v aliastui >/dev/null 2>&1; then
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
  alias_hint a
}

# The name of the rerun alias. 'lh' and not the shorter 'l' on purpose: 'l' is a
# popular alias for 'ls -l'/'ls -CF' (Debian's skeleton .bashrc suggests it), and
# a mistyped 'ls' should not kick off an installer. Overridable either way.
SETUP_ALIAS_NAME="${SETUP_ALIAS_NAME:-lh}"

# Version marker for the rc block below. Bump it when the block's behaviour
# changes: setup_alias_set keys on it, so an older block reads as todo and the
# task rewrites it instead of leaving the user on stale wiring.
SETUP_HELPER_VERSION="v1"

# Install the 'lh' rerun wrapper. Like yazi's 'y' it is a function in a guarded
# rc block, not an entry in the shared alias file, for three reasons:
#   - On exit it re-sources the alias file, so an alias this run added works
#     straight away instead of only in the next shell. That can only happen in
#     the *calling* shell — the installer is a child process and cannot reach
#     into its parent — which is why the wrapper, not setup.sh, does it. It
#     deliberately does NOT re-source the rc: that would re-run the zellij
#     auto-start block and drop the user into a new session mid-work.
#   - It forwards "$@" to the installer. An alias could not: trailing arguments
#     land on its LAST command, so 'lh --all' would hand --all to 'source'.
#   - A function can't live in the shared alias file anyway (aliastui rewrites
#     it and strips anything that isn't an 'alias' line).
# The URL bakes in the *resolved* GITEA_BASE, not _GITEA_BASE_DEFAULT, so a fork
# on another Gitea reruns its own copy rather than upstream's. Process
# substitution rather than 'curl | bash' keeps stdin on the terminal, which the
# checkbox TUI needs to read the keyboard.
configure_setup_alias() {
  local af name="$SETUP_ALIAS_NAME" rc url
  # This name becomes a function name in a file the shell sources, and it arrives
  # from the environment, so hold it to the same charset aliastui accepts.
  if [[ ! "$name" =~ ^[A-Za-z0-9_.-]+$ ]]; then
    warn "SETUP_ALIAS_NAME must be alphanumeric (plus . _ -); skipping rerun alias"
    return 0
  fi
  rc="$(_login_rc)" || { warn "unsupported login shell for alias: $(basename "${SHELL:-/bin/bash}")"; return 0; }
  ensure_alias_file_sourced || return 0
  af="$(_alias_file)" || return 0
  # Both get written verbatim into a file the shell SOURCES, so anything the
  # shell would read as syntax has to be refused rather than quoted around. A
  # '$(...)' or backtick smuggled in through a crafted 'origin' remote — which is
  # where GITEA_BASE comes from when run in a clone — would otherwise execute on
  # every shell start. Allow only what a raw-host URL and a home path need.
  url="${GITEA_BASE%/}/setup.sh"
  if [[ ! "$url" =~ ^(https?|file)://[A-Za-z0-9._~:/@%+-]+$ ]]; then
    warn "download base has characters unsafe to write into $rc; skipping rerun alias"
    return 0
  fi
  if [[ ! "$af" =~ ^[A-Za-z0-9._~:/@%+\ -]+$ ]]; then
    warn "alias-file path has characters unsafe to write into $rc; skipping rerun alias"
    return 0
  fi
  # An alias of this name would win over the function during interactive
  # expansion. Drop ours from an earlier release (it was an alias back then);
  # refuse outright if the name is someone else's, rather than quietly
  # installing a function their alias shadows.
  if grep -qE "^alias ${name}=" "$af" 2>/dev/null; then
    if ! grep -qE "^alias ${name}=.*setup\.sh" "$af" 2>/dev/null; then
      warn "alias '$name' already points elsewhere in $af; leaving it alone"
      info "re-run with SETUP_ALIAS_NAME=<name> to use a different one"
      return 0
    fi
    local tmp; tmp=$(mktemp)
    # grep exits 1 when it filters out every line, which is exactly what happens
    # when the rerun alias is the file's only entry — a result, not a failure.
    grep -vE "^alias ${name}=" "$af" > "$tmp" || [[ $? -eq 1 ]] || { rm -f "$tmp"; return 0; }
    mv "$tmp" "$af" || { rm -f "$tmp"; return 0; }
  fi
  # (Re)write the wrapper block idempotently. LINUXHELPER_WRAPPED tells the child
  # it will be re-sourced on exit, so it can say "ready to use in this shell"
  # instead of "open a new shell".
  remove_block "$rc" "# linux.sh: rerun helper" "# end linux.sh: rerun helper"
  cat >>"$rc" <<EOF

# linux.sh: rerun helper $SETUP_HELPER_VERSION
$name() {
    LINUXHELPER_WRAPPED=1 bash <(curl -fsSL "$url") "\$@"
    # sourcing the alias file applies what this run added; the rc is left alone
    # on purpose — re-running it would fire the zellij auto-start block
    [ -f "$af" ] && . "$af"
}
# end linux.sh: rerun helper
EOF
  ok "added '$name' rerun wrapper to $rc"
  info "run 'source $rc' or open a new shell to use '$name'"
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

# What to tell the user after adding an alias to the shared alias file. Launched
# from the rerun wrapper, that file is re-sourced the instant we exit, so the
# alias already works and "open a new shell" would be a lie.
#
# Only for aliases in the shared file. Things we add to the rc — yazi's 'y'
# function, aliastui's block — are NOT covered: the wrapper deliberately leaves
# the rc alone, so those still need a new shell.
alias_hint() {
  local name="$1" rc
  if [[ -n "${LINUXHELPER_WRAPPED:-}" ]]; then
    info "'$name' is ready to use in this shell"
    return 0
  fi
  rc="$(_login_rc)" && info "run 'source $rc' or open a new shell to use '$name'"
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
  local force=0; [[ "${1:-}" == force ]] && force=1
  if [[ $force -eq 0 ]] && command -v zth >/dev/null 2>&1; then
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

# ---------- task state ----------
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
# Keyed on the block's version marker, not just its begin marker: an rc still
# carrying an older block reads as not-wired so the task re-runs and rewrites it
# (v2's aliases() unaliases what you deleted, which v1 couldn't).
aliastui_shell_set()   { local rc; rc="$(_login_rc)" || return 1; grep -qF "# aliastui shell block v2" "$rc" 2>/dev/null; }
aliastui_alias_set()   { local af; af="$(_alias_file)" || return 1; grep -qE "^alias a=" "$af" 2>/dev/null; }
# The rerun wrapper is a function in the rc, not an entry in the alias file, so
# look for its block there. Keyed on the version marker like aliastui's: an
# earlier release wrote a plain alias instead, and one before that had no
# re-source, and both must read as todo so the task rewrites them.
setup_alias_set()      { local rc; rc="$(_login_rc)" || return 1; grep -qF "# linux.sh: rerun helper $SETUP_HELPER_VERSION" "$rc" 2>/dev/null; }

# Every selectable task, in the order they must run — a tool's install comes
# before the configs that need it. This list is the contract with setup_tui.py;
# `setup.sh --check-tasks` fails loudly if the two ever drift apart.
TASK_IDS=(
  micro.install micro.theme micro.alias
  zellij.install zellij.keybinds zth.install
  zellij.autostart.off zellij.autostart.reconnect zellij.autostart.new
  yazi.install yazi.opener yazi.alias
  aliastui.install aliastui.alias setup.alias
  aliastui.shell.off aliastui.shell
)

# Radio tasks are mutually exclusive shell-startup states, so 'select all' must
# leave them alone rather than picking one for you.
is_radio_task() {
  case "$1" in
    zellij.autostart.*|aliastui.shell|aliastui.shell.off) return 0 ;;
    *) return 1 ;;
  esac
}

# Is a task already satisfied? Drives the [installed]/[configured] tags in the
# TUI and which radio position it opens on.
task_done() {
  case "$1" in
    micro.install)              command -v micro    >/dev/null 2>&1 ;;
    micro.theme)                micro_theme_set ;;
    micro.alias)                micro_alias_set ;;
    zellij.install)             command -v zellij   >/dev/null 2>&1 ;;
    zellij.keybinds)            zellij_quit_set ;;
    zth.install)                command -v zth      >/dev/null 2>&1 ;;
    zellij.autostart.off)       ! zellij_mode >/dev/null 2>&1 ;;
    zellij.autostart.reconnect) zellij_reconnect_set ;;
    zellij.autostart.new)       zellij_new_set ;;
    yazi.install)               command -v yazi     >/dev/null 2>&1 ;;
    yazi.opener)                yazi_editor_set ;;
    yazi.alias)                 yazi_alias_set ;;
    aliastui.install)           command -v aliastui >/dev/null 2>&1 ;;
    aliastui.alias)             aliastui_alias_set ;;
    setup.alias)                setup_alias_set ;;
    aliastui.shell)             aliastui_shell_set ;;
    aliastui.shell.off)         ! aliastui_shell_set ;;
    *) return 1 ;;
  esac
}

# Print a tool's version string (one line). micro uses `-version`; the rest --version.
_tool_version() {
  case "$1" in
    micro) micro -version 2>/dev/null | head -1 ;;
    *)     "$1" --version  2>/dev/null | head -1 ;;
  esac
}

# Re-install a single tool to the latest version and report the change.
update_tool() {
  local name="$1" fn="$2" old new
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

# One "install / update" checkbox covers both cases: install when missing, fetch
# the latest release when already present.
tool_install() {
  local name="$1" fn="$2"
  [[ "$PKG_MGR" == brew ]] && pkg_update   # refresh formulae once before an upgrade
  if command -v "$name" >/dev/null 2>&1; then
    update_tool "$name" "$fn"
  else
    "$fn"
  fi
}

# Same idea for the helpers vendored in this repo (aliastui, zth): they are
# single files, so "update" just overwrites with the current copy. zth has no
# --version to diff, so report the refresh plainly instead.
vendored_install() {
  local name="$1" fn="$2"
  if command -v "$name" >/dev/null 2>&1; then
    step "refreshing $name"
    "$fn" force
  else
    "$fn"
  fi
}

# Run one task by id. Every id in TASK_IDS must appear here.
task_run() {
  case "$1" in
    micro.install)              tool_install micro  install_micro ;;
    micro.theme)                configure_micro_theme simple ;;
    micro.alias)                configure_micro_alias ;;
    zellij.install)             tool_install zellij install_zellij ;;
    zellij.keybinds)            configure_zellij_quit ;;
    zth.install)                vendored_install zth install_zth ;;
    zellij.autostart.off)       disable_zellij_autostart ;;
    zellij.autostart.reconnect) configure_zellij_autostart reconnect ;;
    zellij.autostart.new)       configure_zellij_autostart new ;;
    yazi.install)               tool_install yazi   install_yazi ;;
    yazi.opener)                configure_yazi_editor ;;
    yazi.alias)                 configure_yazi_alias ;;
    aliastui.install)           vendored_install aliastui install_aliastui ;;
    aliastui.alias)             configure_aliastui_alias ;;
    setup.alias)                configure_setup_alias ;;
    aliastui.shell)             configure_aliastui_shell ;;
    aliastui.shell.off)         remove_aliastui_shell ;;
    *) err "unknown task: $1"; return 1 ;;
  esac
}

# The machine summary shown under the panel title.
state_subtitle() {
  printf '%s %s %s %s %s' "${DISTRO_ID:-unknown}" "·" "${PKG_MGR:-no pkg manager}" "·" \
    "$(basename "${SHELL:-sh}")"
}

# The TSV setup_tui.py reads: a '# subtitle' line, then one "id<TAB>state" row
# per task.
emit_state() {
  local id
  printf '# %s\n' "$(state_subtitle)"
  for id in "${TASK_IDS[@]}"; do
    if task_done "$id"; then
      printf '%s\tdone\n' "$id"
    else
      printf '%s\ttodo\n' "$id"
    fi
  done
}

# Recipes for the TUI's update check (its 'u' key). One line per checkable task:
#
#   ID<TAB>KIND<TAB>TARGET<TAB>LOCAL
#
# KIND is one of:
#   github  TARGET is owner/repo; the latest tag comes from the /releases/latest
#           redirect, which needs no API token and can't hit a rate limit.
#           LOCAL is the installed version string.
#   brew    TARGET is a formula; `brew outdated` answers it. LOCAL is unused.
#   raw     TARGET is a file (path or URL) to compare against, for the
#           single-file helpers vendored in this repo. LOCAL is the installed
#           path.
#
# This table lives here so the TUI needs no knowledge of where upstream is — it
# only runs what it's told, which also keeps it privilege-free.
#
# The installed versions are resolved HERE, before the TUI starts, and never by
# the TUI itself: `yazi --version` writes terminal queries straight to /dev/tty
# (so redirecting its stdout/stderr doesn't contain them) and the replies land
# in stdin, which would corrupt a curses screen and be read as keystrokes.
emit_checks() {
  if [[ "$PKG_MGR" == brew ]]; then
    printf 'micro.install\tbrew\tmicro\t\n'
    printf 'zellij.install\tbrew\tzellij\t\n'
    printf 'yazi.install\tbrew\tyazi\t\n'
  else
    printf 'micro.install\tgithub\tzyedidia/micro\t%s\n'     "$(_tool_version micro)"
    printf 'zellij.install\tgithub\tzellij-org/zellij\t%s\n' "$(_tool_version zellij)"
    printf 'yazi.install\tgithub\tsxyazi/yazi\t%s\n'         "$(_tool_version yazi)"
  fi
  # Vendored helpers: compare against the copy this run would install from —
  # the local one when we're in a clone, matching what obtain_raw would pick.
  local name path
  for name in aliastui.py zth; do
    if [[ -f "$SCRIPT_DIR/$name" ]]; then
      path="$SCRIPT_DIR/$name"
    else
      path="${GITEA_BASE%/}/$name"
    fi
    case "$name" in
      aliastui.py) printf 'aliastui.install\traw\t%s\t%s\n' "$path" "$(command -v aliastui || true)" ;;
      zth)         printf 'zth.install\traw\t%s\t%s\n'      "$path" "$(command -v zth || true)" ;;
    esac
  done
}

# Everything except the mutually exclusive shell-startup radios — what --all
# runs, and what the TUI's 'a' key ticks.
default_task_ids() {
  local id
  for id in "${TASK_IDS[@]}"; do
    is_radio_task "$id" || printf '%s\n' "$id"
  done
}

# ---------- picker ----------
TUI_PY=""
TUI_TMP=""
# Keep this status-clean: it runs on EXIT, so a non-zero last command here would
# become the script's exit code.
cleanup_tui() { [[ -z "$TUI_TMP" ]] || rm -f "$TUI_TMP"; return 0; }
trap cleanup_tui EXIT

# Resolve setup_tui.py (local copy when run from a clone, else downloaded) and
# make sure python3 is present. Returns 1 when we can't run the TUI at all.
ensure_tui() {
  [[ -r /dev/tty ]] || { warn "no terminal available; falling back to the plain list"; return 1; }
  if ! command -v python3 >/dev/null 2>&1; then
    info "installing python3 (needed by the setup TUI)"
    pkg_install python3 || { warn "could not install python3; falling back to the plain list"; return 1; }
  fi
  TUI_TMP="$(mktemp)"
  obtain_raw "setup_tui.py" "$TUI_TMP" || { warn "could not obtain setup_tui.py; falling back to the plain list"; return 1; }
  TUI_PY="$RAW_PATH"
}

# Show the TUI and echo the chosen task ids, one per line. Returns 1 if the user
# quit. curses needs a real terminal on stdin AND stdout, which the `curl | bash`
# pipe does not provide — hence the /dev/tty redirects.
pick_tasks_tui() {
  local state_file out_file checks_file rc=0
  state_file="$(mktemp)"; out_file="$(mktemp)"; checks_file="$(mktemp)"
  emit_state >"$state_file"
  emit_checks >"$checks_file"
  python3 "$TUI_PY" "$state_file" "$out_file" "$checks_file" </dev/tty >/dev/tty 2>/dev/tty || rc=$?
  [[ $rc -eq 0 ]] && cat "$out_file"
  rm -f "$state_file" "$out_file" "$checks_file"
  return $rc
}

# Fallback picker for hosts without python3: the same tasks as a flat numbered
# list, chosen in one shot. Echoes the selected ids; returns 1 on quit.
pick_tasks_plain() {
  local i id ans tok sel=()
  {
    printf '\n%stasks%s  (%s)\n' "$c_bold" "$c_reset" "$(state_subtitle)"
    i=1
    for id in "${TASK_IDS[@]}"; do
      if task_done "$id"; then
        printf '  %2d) %-30s %s[done]%s\n' "$i" "$id" "$c_green" "$c_reset"
      else
        printf '  %2d) %s\n' "$i" "$id"
      fi
      i=$((i + 1))
    done
    printf '\nenter numbers (space separated), "all", or "q" to quit\n'
    printf '%sselect:%s ' "$c_bold" "$c_reset"
  } >/dev/tty
  read -r ans </dev/tty || ans=""
  case "$ans" in
    q|Q|"") return 1 ;;
    all|ALL) default_task_ids; return 0 ;;
  esac
  for tok in $ans; do
    if [[ "$tok" =~ ^[0-9]+$ ]] && [[ "$tok" -ge 1 && "$tok" -le ${#TASK_IDS[@]} ]]; then
      sel+=("${TASK_IDS[$((tok - 1))]}")
    else
      warn "ignoring '$tok'"
    fi
  done
  [[ ${#sel[@]} -gt 0 ]] && printf '%s\n' "${sel[@]}"
  return 0
}

# Exit codes from setup_tui.py: 0 = selections made, 1 = user quit, anything
# else = it couldn't draw (no terminfo entry for $TERM, unusable terminal). Only
# 1 means "stop" — a failure must not silently end the run, so drop to the plain
# list and stay there for the rest of the session.
pick_tasks() {
  local out rc=0
  if [[ -z "$TUI_PY" ]]; then
    pick_tasks_plain
    return $?
  fi
  out="$(pick_tasks_tui)" || rc=$?
  case $rc in
    0) printf '%s' "$out"; return 0 ;;
    1) return 1 ;;
    *) warn "the setup TUI could not start (TERM=${TERM:-unset}); using the plain list"
       TUI_PY=""
       pick_tasks_plain
       return $? ;;
  esac
}

# Run the selected tasks in TASK_IDS order, keeping going (set -e safe) if one
# fails, then report the tally.
run_selected() {
  local id done_n=0 fail_n=0
  for id in "$@"; do
    if task_run "$id"; then
      done_n=$((done_n + 1))
    else
      warn "$id did not complete"
      fail_n=$((fail_n + 1))
    fi
  done
  if [[ $fail_n -eq 0 ]]; then
    step "$(printf 'done — %d task(s) applied' "$done_n")"
    return 0
  fi
  step "$(printf 'done — %d applied, %d failed' "$done_n" "$fail_n")"
  return 1   # so --run is usable from a script
}

# ---------- main ----------
usage() {
  cat <<'EOF'
usage: setup.sh [options]

With no options: opens the checkbox TUI, then applies everything you ticked.

  --run ID...     apply these task ids non-interactively (see --list-tasks)
  --all           apply every task except the shell-startup radios
  --list-tasks    print the task ids
  --state         print each task id with 'done' or 'todo'
  --checks        print the update-check recipes the TUI's 'u' key uses
  --check-tasks   verify setup.sh and setup_tui.py agree on the task list
  -h, --help      this text

env:
  GITEA_BASE          raw base URL to fetch vendored files from
  SETUP_ALIAS_NAME    name for the rerun alias (default 'lh')
  LINUXHELPER_WIDTH   panel width as a fraction of the terminal (default 0.6)
  LINUXHELPER_HEIGHT  panel height floor, same units (default 0.6)
EOF
}

# Confirm setup_tui.py's manifest covers exactly TASK_IDS — cheap insurance
# against a task being added to one side only.
check_tasks() {
  local tmp diff_out
  tmp="$(mktemp)"
  if [[ -f "$SCRIPT_DIR/setup_tui.py" ]]; then
    TUI_PY="$SCRIPT_DIR/setup_tui.py"
  else
    obtain_raw "setup_tui.py" "$tmp" || { rm -f "$tmp"; return 1; }
    TUI_PY="$RAW_PATH"
  fi
  if ! diff_out="$(diff <(printf '%s\n' "${TASK_IDS[@]}" | sort) \
                        <(python3 "$TUI_PY" --list-tasks | sort))"; then
    err "task lists differ between setup.sh and setup_tui.py:"
    printf '%s\n' "$diff_out" >&2
    rm -f "$tmp"
    return 1
  fi
  rm -f "$tmp"
  ok "task lists agree (${#TASK_IDS[@]} tasks)"
}

main() {
  local mode="tui" ids=() line sel
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h|--help)     usage; return 0 ;;
      --list-tasks)  printf '%s\n' "${TASK_IDS[@]}"; return 0 ;;
      --state)       detect_distro >/dev/null 2>&1; emit_state; return 0 ;;
      --checks)      detect_distro >/dev/null 2>&1; resolve_gitea_base >/dev/null 2>&1; emit_checks; return 0 ;;
      --check-tasks) mode="check" ;;
      --all)         mode="run"; while IFS= read -r line; do ids+=("$line"); done < <(default_task_ids) ;;
      --run)         mode="run"; shift; ids+=("$@"); break ;;
      *)             err "unknown option: $1"; usage >&2; return 2 ;;
    esac
    shift
  done

  step "linux.sh setup"
  detect_distro
  resolve_gitea_base

  if [[ "$mode" == "check" ]]; then
    check_tasks
    return
  fi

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

  if [[ "$mode" == "run" ]]; then
    [[ ${#ids[@]} -gt 0 ]] || { err "--run needs at least one task id"; return 2; }
    run_selected "${ids[@]}" || return 1
    return 0
  fi

  ensure_tui || true   # TUI_PY stays empty -> pick_tasks uses the plain list
  local rc=0
  while :; do
    sel="$(pick_tasks)" || break     # user quit
    ids=()
    while IFS= read -r line; do
      [[ -n "$line" ]] && ids+=("$line")
    done <<<"$sel"
    if [[ ${#ids[@]} -eq 0 ]]; then
      step "nothing selected"
      break
    fi
    # Keep the loop alive on failure (set -e safe) so one broken task doesn't
    # drop you out of the picker, but remember it for the exit status.
    run_selected "${ids[@]}" || rc=1
    prompt_yn "back to the task list?" y || break
  done
  return $rc
}

main "$@"
