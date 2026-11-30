#!/usr/bin/env bash
#
# Installer for cl.
#
# Author: Dr. Denys Dutykh (Mathematics Department, Khalifa University of
#         Science and Technology, Abu Dhabi, UAE).
#
# Usage:
#   ./install.sh                     copy the program into ~/.local/bin
#   ./install.sh --link              link it from this checkout instead
#   ./install.sh --prefix /usr/local install into /usr/local/bin (needs sudo)
#   ./install.sh --uninstall         remove the command and its completions
#   curl -fsSL https://raw.githubusercontent.com/dutykh/cl/main/install.sh | bash

set -euo pipefail

REPO_RAW="https://raw.githubusercontent.com/dutykh/cl/main"
PREFIX="${PREFIX:-$HOME/.local}"
UNINSTALL=0
NO_COMPLETION=0
LINK=0
TMP_FILE=""

cleanup() {
    if [ -n "$TMP_FILE" ]; then
        rm -f "$TMP_FILE"
    fi
}
trap cleanup EXIT

use_colour_out() {
    [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != dumb ]
}

use_colour_err() {
    [ -t 2 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != dumb ]
}

say() { printf '%s\n' "$*"; }

ok() {
    if use_colour_out; then
        printf '\033[1;32m✓\033[0m %s\n' "$*"
    else
        printf '✓ %s\n' "$*"
    fi
}

warn() {
    if use_colour_err; then
        printf '\033[1;33m!\033[0m %s\n' "$*" >&2
    else
        printf 'install.sh: %s\n' "$*" >&2
    fi
}

die() {
    if use_colour_err; then
        printf '\033[1;31m✗\033[0m %s\n' "$*" >&2
    else
        printf 'install.sh: error: %s\n' "$*" >&2
    fi
    exit 1
}

head_line() {
    if use_colour_out; then
        printf '\n\033[1m%s\033[0m\n' "$1"
    else
        printf '\n%s\n' "$1"
    fi
}

step_line() {
    if use_colour_out; then
        printf '  \033[36m%-30s\033[0m \033[2m%s\033[0m\n' "$1" "$2"
    else
        printf '  %-30s %s\n' "$1" "$2"
    fi
}

step_long() {
    if use_colour_out; then
        printf '  \033[36m%s\033[0m\n' "$1"
        printf '  %-30s \033[2m%s\033[0m\n' "" "$2"
    else
        printf '  %s\n' "$1"
        printf '  %-30s %s\n' "" "$2"
    fi
}

usage() {
    cat <<'EOS'
Installer for cl.

  ./install.sh                     copy the program into ~/.local/bin
  ./install.sh --link              link it from this checkout instead, so that
                                   a "git pull" of the checkout updates it
  ./install.sh --prefix /usr/local install into /usr/local/bin (needs sudo)
  ./install.sh --uninstall         remove the command and its completions
  ./install.sh --no-completion     skip the bash and zsh completions
  curl -fsSL https://raw.githubusercontent.com/dutykh/cl/main/install.sh | bash
EOS
}

while [ $# -gt 0 ]; do
    case "$1" in
        --prefix)
            [ $# -ge 2 ] && [ -n "$2" ] || die "--prefix needs a folder, for example: --prefix /usr/local"
            PREFIX="$2"; shift 2 ;;
        --prefix=*)
            PREFIX="${1#--prefix=}"
            [ -n "$PREFIX" ] || die "--prefix needs a folder, for example: --prefix /usr/local"
            shift ;;
        --link)           LINK=1; shift ;;
        --uninstall)      UNINSTALL=1; shift ;;
        --no-completion)  NO_COMPLETION=1; shift ;;
        -h|--help)        usage; exit 0 ;;
        *) die "unknown option: $1 (see --help)" ;;
    esac
done

BIN_DIR="$PREFIX/bin"
COMP_DIR="$PREFIX/share/bash-completion/completions"
ZSH_DIR="$PREFIX/share/zsh/site-functions"
TARGET="$BIN_DIR/cl"
USER_COMP="${XDG_DATA_HOME:-$HOME/.local/share}/bash-completion/completions"

# Match shell hints to the user's login shell when it is zsh.
USER_SHELL="bash"
USER_RC_FILE=".bashrc"
case "${SHELL:-}" in
    */zsh)
        USER_SHELL="zsh"
        USER_RC_FILE=".zshrc"
        ;;
esac

# A checkout is used only when this script runs from a file inside it. Piped
# into bash, the script has no file, and the current folder must not be
# mistaken for a checkout: the program is downloaded instead.
SOURCE_DIR=""
script="${BASH_SOURCE[0]:-}"
if [ -n "$script" ] && [ -f "$script" ]; then
    SOURCE_DIR=$(CDPATH="" cd -- "$(dirname -- "$script")" && pwd)
fi

if [ "$UNINSTALL" -eq 1 ]; then
    removed=0
    if [ -f "$TARGET" ] || [ -L "$TARGET" ]; then
        rm -f "$TARGET" && ok "removed $TARGET" && removed=1
    fi
    for candidate in "$COMP_DIR/cl" "$ZSH_DIR/_cl"; do
        if [ -f "$candidate" ] || [ -L "$candidate" ]; then
            rm -f "$candidate" && ok "removed $candidate"
        fi
    done
    # The completion in the user's own folder serves whichever cl is on the
    # PATH: it goes only when none is left.
    if [ "$removed" -eq 1 ] && { [ -f "$USER_COMP/cl" ] || [ -L "$USER_COMP/cl" ]; } && ! command -v cl >/dev/null 2>&1; then
        rm -f "$USER_COMP/cl" && ok "removed $USER_COMP/cl"
    fi
    [ "$removed" -eq 1 ] || warn "no cl found in $BIN_DIR"
    say ""
    say "A line 'eval \"\$(cl --shell-init $USER_SHELL)\"' in ~/$USER_RC_FILE, if you added one, stays there."
    exit 0
fi

mkdir -p "$BIN_DIR" || die "cannot create $BIN_DIR"

if [ "$LINK" -eq 1 ]; then
    [ -n "$SOURCE_DIR" ] && [ -f "$SOURCE_DIR/cl" ] ||
        die "--link works from a checkout of the repository: git clone https://github.com/dutykh/cl"
    ln -sfn "$SOURCE_DIR/cl" "$TARGET"
    ok "linked $TARGET to $SOURCE_DIR/cl"
elif [ -n "$SOURCE_DIR" ] && [ -f "$SOURCE_DIR/cl" ]; then
    # The new file takes the place of the old one in one step, so that a cl
    # at work never reads a half-written program.
    TMP_FILE="$TARGET.tmp.$$"
    cp "$SOURCE_DIR/cl" "$TMP_FILE"
    chmod 0755 "$TMP_FILE"
    mv -f "$TMP_FILE" "$TARGET"
    TMP_FILE=""
    ok "installed $TARGET from this checkout"
else
    say "downloading cl from $REPO_RAW"
    TMP_FILE="$TARGET.tmp.$$"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL "$REPO_RAW/cl" -o "$TMP_FILE" || die "download failed"
    elif command -v wget >/dev/null 2>&1; then
        wget -q "$REPO_RAW/cl" -O "$TMP_FILE" || die "download failed"
    else
        die "curl or wget is needed to download the program"
    fi
    if ! head -n1 "$TMP_FILE" | grep -q '^#!/usr/bin/env bash' || ! grep -q '^CL_VERSION=' "$TMP_FILE"; then
        die "the downloaded file does not look like cl"
    fi
    chmod 0755 "$TMP_FILE"
    mv -f "$TMP_FILE" "$TARGET"
    TMP_FILE=""
    ok "installed $TARGET"
fi

install_completion() {
    local shell=$1 dest=$2
    TMP_FILE="$dest.tmp.$$"
    if "$TARGET" --completion "$shell" > "$TMP_FILE" 2>/dev/null && [ -s "$TMP_FILE" ]; then
        mv -f "$TMP_FILE" "$dest"
        TMP_FILE=""
        return 0
    fi
    rm -f "$TMP_FILE"
    TMP_FILE=""
    return 1
}

if [ "$NO_COMPLETION" -eq 0 ]; then
    # Always mkdir the full completion path: "$PREFIX/share" being writable
    # does not mean that bash-completion/completions exists underneath it.
    if mkdir -p "$COMP_DIR" 2>/dev/null && [ -w "$COMP_DIR" ] && install_completion bash "$COMP_DIR/cl"; then
        ok "bash completion installed in $COMP_DIR"
    elif mkdir -p "$USER_COMP" 2>/dev/null && [ -w "$USER_COMP" ] && install_completion bash "$USER_COMP/cl"; then
        ok "bash completion installed in $USER_COMP"
    else
        warn "could not install the bash completion (no writable completions folder)"
    fi
    if mkdir -p "$ZSH_DIR" 2>/dev/null && [ -w "$ZSH_DIR" ] && install_completion zsh "$ZSH_DIR/_cl"; then
        ok "zsh completion installed in $ZSH_DIR (add it to fpath if zsh does not see it)"
    fi
fi

found=""
for p in wl-copy copyq xclip xsel pbcopy; do
    if command -v "$p" >/dev/null 2>&1; then found="${found:+$found, }$p"; fi
done
if [ -z "$found" ]; then
    say ""
    warn "no clipboard program found (wl-copy, CopyQ, xclip, xsel, pbcopy): cl will copy"
    warn "through the terminal only (OSC 52); on Ubuntu, 'sudo apt install wl-clipboard' adds one"
fi

case ":$PATH:" in
    *":$BIN_DIR:"*) ;;
    *)
        say ""
        warn "$BIN_DIR is not on your PATH."
        say "Add it with:"
        say "    echo 'export PATH=\"$BIN_DIR:\$PATH\"' >> ~/$USER_RC_FILE"
        say "    source ~/$USER_RC_FILE"
        ;;
esac

head_line "Next steps:"
step_line "cl realpath README.md" "the full path, ready for Ctrl+V"
step_line "cl --doctor" "which way a copy goes on this machine"
step_line "cl --help" "everything else"
step_long "echo 'eval \"\$(cl --shell-init $USER_SHELL)\"' >> ~/$USER_RC_FILE" "aliases, functions, and Ctrl+X Ctrl+W"
