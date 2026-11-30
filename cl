#!/usr/bin/env bash
#
# cl: run a command and, when it succeeds, put what it printed on the clipboard.
#
# Author: Dr. Denys Dutykh (Mathematics Department, Khalifa University of
#         Science and Technology, Abu Dhabi, UAE).
#
# Homepage:  https://github.com/dutykh/cl
# License:   LGPL-2.1-or-later, see the LICENSE file of the distribution.
#
# Dependencies: bash 3.2 or newer, and one way to reach a clipboard: wl-copy of
# wl-clipboard in a Wayland session, CopyQ, xclip or xsel in an X11 session,
# pbcopy on macOS, or a terminal that accepts the OSC 52 sequence (Herdr,
# Ghostty, kitty, WezTerm, foot, iTerm2 and others), which is the way out of an
# SSH session. Optional: perl, which keeps a picture off the screen while it is
# copied, and file, which names the type of an output that is not text.
#
# Layout of the file: settings and messages, the routes to a clipboard (their
# choice, then copy, read and clear along each), the shaping of the text, the
# modes (a command, a pipe, files, paste, clear, doctor), the completion and the
# shell additions, the help, main.

# Some functions are reached only through a trap or a background job, which the
# linter cannot follow.
# shellcheck disable=SC2329

set -uo pipefail

CL_VERSION="1.1.0"

# Exit statuses besides that of the command, documented in the help and in the README.
readonly EX_EMPTY=1        # the command succeeded and printed nothing
readonly EX_CL=125         # cl itself failed: an option, no clipboard, the clipboard program
readonly EX_NOEXEC=126     # the command cannot be run
readonly EX_NOTFOUND=127   # no command of that name
readonly EX_INT=130        # interrupted by Ctrl+C

# The longest text sent through the terminal: 1 MiB once encoded in base64, the limit of Herdr.
readonly TERMINAL_LIMIT=786432

ESC=$'\033'
BEL=$'\007'
CR=$'\r'
NL=$'\n'

# Escape sequences removed from a copied text: colours and cursor moves (CSI),
# hyperlinks and titles (OSC), character sets, keypad modes.
SED_CSI="s/${ESC}\\[[0-?]*[ -/]*[@-~]//g"
SED_OSC="s/${ESC}\\][^${BEL}${ESC}]*(${BEL}|${ESC}\\\\)//g"
SED_CHARSET="s/${ESC}[()*+][0-9A-Za-z]//g"
SED_KEYPAD="s/${ESC}[=>]//g"

# The tee of the output: every byte goes to the file named first; the screen
# gets the same bytes, except that a terminal stops receiving them at the first
# NUL byte (a picture). A reader that goes away (cl cmd | head) stops the echo
# and not the copy.
IFS= read -r -d '' CL_PERL_TEE <<'PERL' || true
use strict;
use warnings;
my ($keep, $tty) = @ARGV;
open(my $fh, '>', $keep) or die "cl: cannot write $keep: $!\n";
binmode(STDIN);
binmode(STDOUT);
binmode($fh);
$SIG{PIPE} = 'IGNORE';
my ($show, $buf) = (1, '');
while (1) {
    my $n = sysread(STDIN, $buf, 65536);
    if (!defined $n) { next if $!{EINTR}; last; }
    last if $n == 0;
    print {$fh} $buf or die "cl: cannot write $keep: $!\n";
    next unless $show;
    if ($tty && index($buf, "\0") >= 0) { $show = 0; next; }
    my $off = 0;
    while ($off < $n) {
        my $w = syswrite(STDOUT, $buf, $n - $off, $off);
        if (!defined $w) { next if $!{EINTR}; $show = 0; last; }
        $off += $w;
    }
}
close($fh) or die "cl: cannot write $keep: $!\n";
PERL

# ---------------------------------------------------------------------------
# Global state, all assigned before use so that "set -u" stays meaningful
# ---------------------------------------------------------------------------

MODE="run"                # run, files, paste, clear, doctor, completion, shellinit, help, version
OPT_SILENT=0              # -s: the output is not shown
OPT_QUIET=0               # -q: no confirmation line
OPT_ALWAYS=0              # -a: copy even when the command fails
OPT_STDERR=0              # -e: the error stream is copied too
OPT_RAW=0                 # -r: the bytes as they came
OPT_PRIMARY=0             # -p: the primary selection
OPT_CMDLINE=0             # -c: the command line before its output
OPT_MARKDOWN=0            # -m: a Markdown code block
OPT_QUOTE=0               # -Q: every line quoted for the shell
OPT_JOIN=""               # -j: the separator of the joined lines
JOIN_SET=0
OPT_SECRET=0              # -S: a secret, cleared after a while
SHOWN_OPEN=0              # the output shown on the terminal ended without a newline
CLEAR_AFTER=""            # --clear-after: seconds before the clipboard is cleared
OPT_VIA="${CL_VIA:-}"     # --via: the route asked for
VIA_SOURCE=""             # whether OPT_VIA came from --via or CL_VIA
[ -n "$OPT_VIA" ] && VIA_SOURCE="CL_VIA"
GIVEN_STATUS=""           # --status: the status of a command run beforehand
GIVEN_LINE=""             # --line: its command line
SHELL_ARG=""              # --completion and --shell-init: the shell
WORK=""                   # the private temporary folder of this run
CMD_NAME=""               # the command, as the messages name it
CMD_LINE=""               # the command line, as -c prints it
CMD_STATUS=0              # the status of the command, kept with -a
ROUTE_USED=""             # the route that took the copy
ROUTE_NOTES=""            # why the routes before it were passed over
COPYQ_STATE=""            # yes or no once CopyQ was asked whether it runs
OS_NAME=""                # cached output of uname -s
CL_Q=""                   # result of cl_quote_word
CL_DESC=""                # result of the describe functions
CL_PREVIEW=""             # start of the text shown for -s
CL_DETAIL=""              # the details of a picture: format, size

# ---------------------------------------------------------------------------
# Messages
# ---------------------------------------------------------------------------

cl_colour() {
    [ -t 2 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != dumb ]
}

cl_colour_out() {
    [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != dumb ]
}

# The line that says what was copied: at a terminal only, and not with -q.
# An optional second argument carries secondary detail, shown softly dimmed.
cl_say_ok() {
    local main=$1 detail=${2:-}
    [ "$OPT_QUIET" -eq 1 ] && return 0
    [ -t 2 ] || return 0
    [ "$SHOWN_OPEN" -eq 1 ] && printf '\n' >&2
    if cl_colour; then
        if [ -n "$detail" ]; then
            printf '\033[1;32m✓\033[0m %s\033[2m%s\033[0m\n' "$main" "$detail" >&2
        else
            printf '\033[1;32m✓\033[0m %s\n' "$main" >&2
        fi
    else
        printf '✓ %s%s\n' "$main" "$detail" >&2
    fi
}

# A failure line: a mark at a terminal, the name of the program in a log.
cl_mark_fail() {
    if [ -t 2 ]; then
        [ "$SHOWN_OPEN" -eq 1 ] && printf '\n' >&2
        if cl_colour; then
            printf '\033[1;31m✗\033[0m %s\n' "$1" >&2
        else
            printf '✗ %s\n' "$1" >&2
        fi
    else
        printf 'cl: %s\n' "$1" >&2
    fi
}

# Nothing was copied because of the command (silenced by -q), then exit.
cl_nothing() {
    local status=$1
    shift
    [ "$OPT_QUIET" -eq 1 ] || cl_mark_fail "nothing copied: $*"
    exit "$status"
}

# A non-error stop (such as an empty clipboard on -o), silenced by -q.
cl_quiet_exit() {
    local status=$1
    shift
    [ "$OPT_QUIET" -eq 1 ] || cl_mark_fail "$*"
    exit "$status"
}

# cl itself cannot go on: always said.
cl_die() {
    local status=$1
    shift
    cl_mark_fail "$*"
    exit "$status"
}

cl_usage_error() {
    cl_die "$EX_CL" "$* (cl --help lists the options)"
}

cl_plural() {
    if [ "$1" -eq 1 ]; then
        printf '%s %s' "$1" "$2"
    else
        printf '%s %ss' "$1" "$2"
    fi
}

# The command, as the messages name it.
cl_what() {
    if [ -n "$CMD_NAME" ]; then
        printf '%s' "$CMD_NAME"
    else
        printf 'the command'
    fi
}

cl_have() {
    command -v "$1" > /dev/null 2>&1
}

cl_workdir() {
    [ -n "$WORK" ] && return 0
    WORK=$(mktemp -d "${TMPDIR:-/tmp}/cl.XXXXXX") || cl_die "$EX_CL" "cannot make a temporary folder"
}

cl_cleanup() {
    if [ -n "$WORK" ]; then
        rm -rf "$WORK"
    fi
}

cl_interrupted() {
    trap - INT TERM HUP
    [ "$OPT_QUIET" -eq 1 ] || cl_mark_fail "nothing copied: interrupted"
    exit "$1"
}

trap cl_cleanup EXIT
trap 'cl_interrupted "$EX_INT"' INT
trap 'cl_interrupted 143' TERM
trap 'cl_interrupted 129' HUP

cl_timeout_secs() {
    local secs=${CL_TIMEOUT:-5}
    case "$secs" in '' | *[!0-9]*) secs=5 ;; esac
    printf '%s' "$secs"
}

cl_have_timeout() {
    cl_have timeout || cl_have gtimeout
}

cl_with_timeout() {
    local secs
    secs=$(cl_timeout_secs)
    if cl_have timeout; then
        timeout "$secs" "$@"
    elif cl_have gtimeout; then
        gtimeout "$secs" "$@"
    else
        "$@"
    fi
}

# A short reason from the error file of a clipboard program.
cl_reason() {
    local status=$1 prog=$2 err=$3 line=""
    if [ "$status" -eq 124 ] && cl_have_timeout; then
        printf '%s did not answer within %s s' "$prog" "$(cl_timeout_secs)"
        return
    fi
    [ -s "$err" ] && line=$(head -n 1 "$err")
    if [ -n "$line" ]; then
        printf '%s failed: %s' "$prog" "$line"
    else
        printf '%s failed with status %s' "$prog" "$status"
    fi
}

cl_note() {
    if [ -z "$ROUTE_NOTES" ]; then
        ROUTE_NOTES=$1
    else
        ROUTE_NOTES="$ROUTE_NOTES; $1"
    fi
}

# ---------------------------------------------------------------------------
# The routes to a clipboard
# ---------------------------------------------------------------------------

cl_in_ssh() {
    [ -n "${SSH_CONNECTION:-}${SSH_CLIENT:-}${SSH_TTY:-}" ]
}

cl_is_macos() {
    if [ -z "$OS_NAME" ]; then
        OS_NAME=$(uname -s 2> /dev/null)
        [ -n "$OS_NAME" ] || OS_NAME=unknown
    fi
    [ "$OS_NAME" = Darwin ]
}

cl_copyq_runs() {
    if [ -z "$COPYQ_STATE" ]; then
        COPYQ_STATE=no
        if cl_have copyq && cl_with_timeout copyq eval -- 1 > /dev/null 2>&1; then
            COPYQ_STATE=yes
        fi
    fi
    [ "$COPYQ_STATE" = yes ]
}

cl_tty_opens() {
    if [ -n "${CL_TTY:-}" ]; then
        { : >> "$CL_TTY"; } 2> /dev/null
        return
    fi
    { : > /dev/tty; } 2> /dev/null
}

# Whether a route can be tried here.
cl_route_ready() {
    case "$1" in
        wayland) [ -n "${WAYLAND_DISPLAY:-}" ] && cl_have wl-copy ;;
        copyq) cl_copyq_runs ;;
        x11) [ -n "${DISPLAY:-}" ] && { cl_have xclip || cl_have xsel; } ;;
        macos) cl_have pbcopy ;;
        tmux) [ -n "${TMUX:-}" ] && cl_have tmux ;;
        terminal) cl_tty_opens ;;
        *) return 1 ;;
    esac
}

# The routes for a kind of copy, in the order they are tried: text, picture,
# files, secret, read (for -o and for the check before a secret is cleared).
cl_routes_for() {
    local kind=$1 list
    if [ -n "$OPT_VIA" ]; then
        printf '%s' "$OPT_VIA"
        return
    fi
    if cl_in_ssh; then
        case "$kind" in
            text | clear) list="tmux terminal x11" ;;
            secret) list="terminal x11" ;;
            picture | files) list="x11" ;;
            read) list="x11" ;;
        esac
    elif cl_is_macos; then
        case "$kind" in
            text | clear) list="macos copyq tmux terminal" ;;
            secret) list="copyq macos terminal" ;;
            picture | files) list="copyq" ;;
            read) list="macos copyq" ;;
        esac
    else
        case "$kind" in
            text | clear) list="wayland copyq x11 tmux terminal" ;;
            secret) list="copyq wayland x11 terminal" ;;
            picture) list="wayland copyq x11" ;;
            files) list="copyq wayland x11" ;;
            read) list="wayland copyq x11" ;;
        esac
    fi
    # The primary selection is reached by wl-copy, xclip, xsel, the terminal,
    # and read through CopyQ.
    if [ "$OPT_PRIMARY" -eq 1 ]; then
        local r kept=""
        for r in $list; do
            case "$r:$kind" in
                wayland:* | x11:* | terminal:* | copyq:read) kept="$kept $r" ;;
            esac
        done
        list=$kept
    fi
    printf '%s' "$list"
}

cl_valid_route() {
    case "$1" in
        wayland | copyq | x11 | macos | tmux | terminal) return 0 ;;
    esac
    return 1
}

# Copy a file along one route. The kind is text, secret (a text that CopyQ
# keeps out of its history), files (a list of addresses, which CopyQ offers
# in three forms) or the MIME type of a picture or other data.
cl_copy_via() {
    local route=$1 f=$2 kind=$3 type err status sel
    case "$kind" in
        text | secret) type=text ;;
        files) type=text/uri-list ;;
        *) type=$kind ;;
    esac
    cl_workdir
    err="$WORK/err.$route"
    : > "$err"
    case "$route" in
        wayland)
            if ! cl_have wl-copy; then
                cl_note "wl-copy is not installed"
                return 1
            fi
            if [ -z "${WAYLAND_DISPLAY:-}" ]; then
                cl_note "no Wayland session (WAYLAND_DISPLAY is not set)"
                return 1
            fi
            local -a args=()
            [ "$OPT_PRIMARY" -eq 1 ] && args=(--primary)
            if [ "$type" = text ]; then
                args=(${args[@]+"${args[@]}"} --type text/plain)
            else
                args=(${args[@]+"${args[@]}"} --type "$type")
            fi
            # Its child serves the clipboard from the background: no stream of
            # ours may stay open in it, or the reader of our output would wait.
            cl_with_timeout wl-copy "${args[@]}" < "$f" > /dev/null 2> "$err"
            status=$?
            [ "$status" -eq 0 ] || { cl_note "$(cl_reason "$status" wl-copy "$err")"; return 1; }
            ;;
        x11)
            if [ -z "${DISPLAY:-}" ]; then
                cl_note "no X11 session (DISPLAY is not set)"
                return 1
            fi
            sel=clipboard
            [ "$OPT_PRIMARY" -eq 1 ] && sel=primary
            if cl_have xclip; then
                if [ "$type" = text ]; then
                    cl_with_timeout xclip -selection "$sel" -in < "$f" > /dev/null 2> "$err"
                else
                    cl_with_timeout xclip -selection "$sel" -t "$type" -in < "$f" > /dev/null 2> "$err"
                fi
                status=$?
                [ "$status" -eq 0 ] || { cl_note "$(cl_reason "$status" xclip "$err")"; return 1; }
                cl_wait_wayland "$kind" "$f" "$type" || { cl_note "the copy of xclip did not reach the Wayland programs"; return 1; }
            elif cl_have xsel; then
                if [ "$type" != text ]; then
                    cl_note "xsel takes text only"
                    return 1
                fi
                cl_with_timeout xsel "--$sel" --input < "$f" > /dev/null 2> "$err"
                status=$?
                [ "$status" -eq 0 ] || { cl_note "$(cl_reason "$status" xsel "$err")"; return 1; }
                cl_wait_wayland "$kind" "$f" "$type" || { cl_note "the copy of xsel did not reach the Wayland programs"; return 1; }
            else
                cl_note "neither xclip nor xsel is installed"
                return 1
            fi
            ;;
        copyq)
            if ! cl_have copyq; then
                cl_note "copyq is not installed"
                return 1
            fi
            if [ "$OPT_PRIMARY" -eq 1 ]; then
                cl_note "CopyQ cannot set the primary selection"
                return 1
            fi
            case "$kind" in
                text) cl_with_timeout copyq copy text/plain - < "$f" > /dev/null 2> "$err" ;;
                secret) cl_with_timeout copyq copy text/plain - x-kde-passwordManagerHint secret < "$f" > /dev/null 2> "$err" ;;
                files)
                    # After --, CopyQ takes the data as written (a backslash
                    # in a file name stays a backslash). Each form is read
                    # whole, with its final CR LF.
                    local uris gnome paths
                    uris=$(cat "$f"; printf x)
                    gnome=$(cat "$WORK/gnome"; printf x)
                    paths=$(cat "$WORK/paths"; printf x)
                    cl_with_timeout copyq copy -- text/uri-list "${uris%x}" \
                        x-special/gnome-copied-files "${gnome%x}" \
                        text/plain "${paths%x}" < /dev/null > /dev/null 2> "$err"
                    ;;
                *) cl_with_timeout copyq copy "$type" - < "$f" > /dev/null 2> "$err" ;;
            esac
            status=$?
            [ "$status" -eq 0 ] || { cl_note "$(cl_reason "$status" copyq "$err")"; return 1; }
            cl_wait_wayland "$kind" "$f" "$type" || { cl_note "the copy of CopyQ did not reach the Wayland programs"; return 1; }
            ;;
        macos)
            if ! cl_have pbcopy; then
                cl_note "pbcopy is not installed"
                return 1
            fi
            if [ "$type" != text ]; then
                cl_note "pbcopy takes text only"
                return 1
            fi
            LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 cl_with_timeout pbcopy < "$f" > /dev/null 2> "$err"
            status=$?
            [ "$status" -eq 0 ] || { cl_note "$(cl_reason "$status" pbcopy "$err")"; return 1; }
            ;;
        tmux)
            if ! cl_have tmux; then
                cl_note "tmux is not installed"
                return 1
            fi
            if [ -z "${TMUX:-}" ]; then
                cl_note "not inside a tmux session"
                return 1
            fi
            if [ "$type" != text ]; then
                cl_note "tmux takes text only"
                return 1
            fi
            cl_with_timeout tmux load-buffer -w - < "$f" > /dev/null 2> "$err"
            status=$?
            [ "$status" -eq 0 ] || { cl_note "$(cl_reason "$status" tmux "$err")"; return 1; }
            ;;
        terminal)
            if [ "$type" != text ]; then
                cl_note "the terminal takes text only"
                return 1
            fi
            cl_osc52 "$f" || return 1
            ;;
        *)
            cl_note "no route named $route"
            return 1
            ;;
    esac
    ROUTE_USED=$route
    return 0
}

# In a Wayland session a copy made through X11 (CopyQ, xclip) reaches the
# Wayland programs a few tens of milliseconds later. Wait for it, at most a
# second, so that the copy is in place when cl returns; a copy that never
# arrives counts as failed. A wl-paste that does not answer ends the check.
cl_wait_wayland() {
    local kind=$1 f=$2 type=$3 want="" got st i=0
    if [ -z "${WAYLAND_DISPLAY:-}" ] || ! cl_have wl-paste || [ "$OPT_PRIMARY" -eq 1 ]; then
        return 0
    fi
    case "$kind" in
        text | secret) want=$(cksum < "$f") ;;
        files) type=text/uri-list ;;
    esac
    while [ "$i" -lt 20 ]; do
        if [ -n "$want" ]; then
            CL_TIMEOUT=1 cl_with_timeout wl-paste --no-newline --type text > "$WORK/wlcheck" 2> /dev/null
            st=$?
            if [ "$st" -eq 0 ] && [ "$(cksum < "$WORK/wlcheck")" = "$want" ]; then
                return 0
            fi
        else
            got=$(CL_TIMEOUT=1 cl_with_timeout wl-paste --list-types 2> /dev/null)
            st=$?
            case "$NL$got$NL" in *"$NL$type$NL"*) return 0 ;; esac
        fi
        [ "$st" -eq 124 ] && return 0
        sleep 0.05
        i=$((i + 1))
    done
    return 1
}

# The OSC 52 sequence: the terminal puts the text on the clipboard of the
# machine where its window is, however many SSH sessions lie between.
cl_osc52() {
    local f=$1 size data target=c seq tty
    size=$(($(wc -c < "$f")))
    if [ "$size" -gt "$TERMINAL_LIMIT" ]; then
        cl_note "the text ($(((size + 1023) / 1024)) KB) is longer than the 768 KB a terminal takes"
        return 1
    fi
    if ! cl_tty_opens; then
        cl_note "no terminal is attached"
        return 1
    fi
    if ! cl_have base64; then
        cl_note "base64 is not installed"
        return 1
    fi
    [ "$OPT_PRIMARY" -eq 1 ] && target=p
    data=$(base64 < "$f" | tr -d '\r\n')
    seq="${ESC}]52;${target};${data}${BEL}"
    # Inside tmux the sequence travels wrapped, for a tmux that lets it through.
    if [ -n "${TMUX:-}" ]; then
        seq="${ESC}Ptmux;${seq//${ESC}/${ESC}${ESC}}${ESC}\\"
    fi
    tty=${CL_TTY:-/dev/tty}
    if ! { printf '%s' "$seq" > "$tty"; } 2> /dev/null; then
        cl_note "the terminal could not be written"
        return 1
    fi
    return 0
}

# Try the routes of a kind in turn; the first that takes the copy wins.
cl_copy() {
    local kind=$1 f=$2 type=$3 route tried=0
    for route in $(cl_routes_for "$kind"); do
        cl_valid_route "$route" || cl_usage_error "no route named $route; the routes are wayland, copyq, x11, macos, tmux and terminal"
        if [ -z "$OPT_VIA" ] && ! cl_route_ready "$route"; then
            continue
        fi
        tried=1
        cl_copy_via "$route" "$f" "$type" && return 0
    done
    if [ "$tried" -eq 0 ]; then
        case "$kind" in
            picture | files)
                if cl_in_ssh; then
                    cl_note "a picture or a file cannot travel through the terminal of an SSH session"
                else
                    cl_note "a picture or a file needs wl-copy, CopyQ or xclip in a desktop session"
                fi
                ;;
            *) cl_note "no clipboard is reachable here (no Wayland or X11 session, no CopyQ, no terminal); cl --doctor says more" ;;
        esac
    fi
    return 1
}

# Print what a route holds now for a MIME type ("text" by default).
cl_read_via() {
    local route=$1 type=${2:-text} sel=clipboard target=clipboard
    [ "$OPT_PRIMARY" -eq 1 ] && { sel=primary; target=selection; }
    case "$route" in
        wayland)
            if [ "$OPT_PRIMARY" -eq 1 ]; then
                cl_with_timeout wl-paste --primary --no-newline --type "$type" 2> /dev/null
            else
                cl_with_timeout wl-paste --no-newline --type "$type" 2> /dev/null
            fi
            ;;
        copyq)
            if [ "$type" = text ]; then
                cl_with_timeout copyq "$target" 2> /dev/null
            else
                cl_with_timeout copyq "$target" "$type" 2> /dev/null
            fi
            ;;
        x11)
            if cl_have xclip; then
                if [ "$type" = text ]; then
                    cl_with_timeout xclip -selection "$sel" -o 2> /dev/null
                else
                    cl_with_timeout xclip -selection "$sel" -t "$type" -o 2> /dev/null
                fi
            elif [ "$type" = text ] && cl_have xsel; then
                cl_with_timeout xsel "--$sel" --output 2> /dev/null
            else
                return 1
            fi
            ;;
        macos)
            [ "$type" = text ] || return 1
            LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 cl_with_timeout pbpaste 2> /dev/null
            ;;
        *) return 1 ;;
    esac
}

# What the clipboard of the desktop holds for a MIME type ("text" by default),
# read by the program that sees it best: wl-paste in a Wayland session (CopyQ
# cannot read it there without the focus), else xclip or xsel, pbpaste, CopyQ.
cl_read_back() {
    local type=${1:-text}
    if [ -n "$OPT_VIA" ] && [ "$OPT_VIA" != copyq ]; then
        cl_read_via "$OPT_VIA" "$type"
    elif [ -n "${WAYLAND_DISPLAY:-}" ] && cl_have wl-paste; then
        cl_read_via wayland "$type"
    elif [ -n "${DISPLAY:-}" ] && { cl_have xclip || cl_have xsel; }; then
        cl_read_via x11 "$type"
    elif cl_is_macos && cl_have pbpaste; then
        cl_read_via macos "$type"
    elif cl_copyq_runs; then
        cl_read_via copyq "$type"
    else
        return 1
    fi
}

# Empty the clipboard along one route.
cl_clear_via() {
    local route=$1 sel=clipboard empty
    [ "$OPT_PRIMARY" -eq 1 ] && sel=primary
    case "$route" in
        wayland)
            if [ "$OPT_PRIMARY" -eq 1 ]; then
                cl_with_timeout wl-copy --primary --clear > /dev/null 2>&1
            else
                cl_with_timeout wl-copy --clear > /dev/null 2>&1
            fi
            ;;
        copyq) printf '' | cl_with_timeout copyq copy text/plain - > /dev/null 2>&1 ;;
        x11)
            if cl_have xclip; then
                cl_with_timeout xclip -selection "$sel" -in < /dev/null > /dev/null 2>&1
            elif cl_have xsel; then
                cl_with_timeout xsel "--$sel" --clear > /dev/null 2>&1
            else
                return 1
            fi
            ;;
        macos) cl_with_timeout pbcopy < /dev/null > /dev/null 2>&1 ;;
        tmux) printf '' | cl_with_timeout tmux load-buffer -w - > /dev/null 2>&1 ;;
        terminal)
            cl_workdir
            empty="$WORK/empty"
            : > "$empty"
            cl_osc52 "$empty"
            ;;
        *) return 1 ;;
    esac
}

# A detached job empties the clipboard after a delay, if it still holds what
# cl put there. Only the checksum waits, in a file of its own; through the
# terminal and tmux nothing can be read back, so the clipboard is emptied then
# whatever it holds.
cl_schedule_clear() {
    local secs=$1 f=$2 type=${3:-text} route=$ROUTE_USED sumfile
    sumfile=$(mktemp "${TMPDIR:-/tmp}/cl-clear.XXXXXX") || return 1
    cksum < "$f" > "$sumfile"
    cl_clear_job "$secs" "$route" "$sumfile" "$type" < /dev/null > /dev/null 2>&1 &
    disown 2> /dev/null || true
    return 0
}

# The detached job itself, with a temporary folder of its own.
cl_clear_job() {
    local secs=$1 route=$2 sumfile=$3 type=${4:-text} WORK=""
    trap '' HUP INT TERM
    sleep "$secs"
    case "$route" in
        terminal | tmux) cl_clear_via "$route" ;;
        *)
            if [ "$(cl_read_back "$type" | cksum)" = "$(cat "$sumfile")" ]; then
                cl_clear_via "$route"
                # A clipboard that still holds it is emptied on the Wayland side.
                if [ "$(cl_read_back "$type" | cksum)" = "$(cat "$sumfile")" ] && [ -n "${WAYLAND_DISPLAY:-}" ] && cl_have wl-copy; then
                    cl_clear_via wayland
                fi
            fi
            ;;
    esac
    rm -f "$sumfile"
    cl_cleanup
}

# ---------------------------------------------------------------------------
# The text
# ---------------------------------------------------------------------------

cl_has_nul() {
    local all clean
    all=$(wc -c < "$1")
    clean=$(LC_ALL=C tr -d '\000' < "$1" | wc -c)
    [ $((all)) -ne $((clean)) ]
}

cl_mime() {
    local t=""
    if cl_have file; then
        t=$(file -b --mime-type "$1" 2> /dev/null)
    fi
    case "$t" in
        */*) printf '%s' "$t" ;;
        *) printf 'application/octet-stream' ;;
    esac
}

# Quote a word for the shell only when it needs it; the result is in CL_Q.
cl_quote_word() {
    local w=$1 out="" part
    case "$w" in
        '')
            CL_Q="''"
            return
            ;;
        *[!A-Za-z0-9_./:=@%^,+-]*) ;;
        *)
            CL_Q=$w
            return
            ;;
    esac
    while :; do
        case "$w" in
            *\'*)
                part=${w%%\'*}
                out=$out$part"'\\''"
                w=${w#*\'}
                ;;
            *)
                out=$out$w
                break
                ;;
        esac
    done
    CL_Q="'$out'"
}

cl_quote_words() {
    local w line=""
    for w in "$@"; do
        cl_quote_word "$w"
        if [ -z "$line" ]; then
            line=$CL_Q
        else
            line="$line $CL_Q"
        fi
    done
    printf '%s' "$line"
}

# Shape the captured output into the text that is copied: escape sequences
# removed, lines quoted, lines joined, the command line first, the Markdown
# fence around, final newlines removed.
cl_shape() {
    local in=$1 out=$2 body line first fence lang step
    if [ "$OPT_RAW" -eq 1 ] && [ "$OPT_QUOTE$OPT_CMDLINE$OPT_MARKDOWN$JOIN_SET" = 0000 ]; then
        cp "$in" "$out"
        return
    fi
    if [ "$OPT_RAW" -eq 0 ]; then
        if LC_ALL=C sed -E -e "$SED_CSI" -e "$SED_OSC" -e "$SED_CHARSET" -e "$SED_KEYPAD" "$in" > "$WORK/clean" 2> /dev/null; then
            in="$WORK/clean"
        fi
    fi
    body=$(cat "$in")
    while :; do
        case "$body" in
            *"$CR") body=${body%"$CR"} ;;
            *"$NL") body=${body%"$NL"} ;;
            *) break ;;
        esac
    done
    if [ -z "$body" ]; then
        : > "$out"
        return
    fi
    if [ "$OPT_QUOTE" -eq 1 ]; then
        step="$WORK/quoted"
        printf '%s' "$body" > "$WORK/step"
        first=1
        {
            while IFS= read -r line || [ -n "$line" ]; do
                cl_quote_word "$line"
                if [ "$first" -eq 1 ]; then
                    printf '%s' "$CL_Q"
                    first=0
                else
                    printf '\n%s' "$CL_Q"
                fi
            done
        } < "$WORK/step" > "$step"
        body=$(cat "$step")
    fi
    if [ "$JOIN_SET" -eq 1 ]; then
        step="$WORK/joined"
        printf '%s' "$body" > "$WORK/step"
        first=1
        {
            while IFS= read -r line || [ -n "$line" ]; do
                if [ "$first" -eq 1 ]; then
                    printf '%s' "$line"
                    first=0
                else
                    printf '%s%s' "$OPT_JOIN" "$line"
                fi
            done
        } < "$WORK/step" > "$step"
        body=$(cat "$step")
    fi
    if [ "$OPT_CMDLINE" -eq 1 ] && [ -n "$CMD_LINE" ]; then
        body="\$ $CMD_LINE$NL$body"
    fi
    if [ "$OPT_MARKDOWN" -eq 1 ]; then
        fence='```'
        lang=text
        [ "$OPT_CMDLINE" -eq 1 ] && lang=console
        while :; do
            case "$body" in
                *"$fence"*) fence="$fence\`" ;;
                *) break ;;
            esac
        done
        body="$fence$lang$NL$body$NL$fence"
    fi
    printf '%s' "$body" > "$out"
}

cl_size_words() {
    local n=$1
    if [ "$n" -lt 1024 ]; then
        cl_plural "$n" byte
    elif [ "$n" -lt 1048576 ]; then
        printf '%s KB' $(((n + 512) / 1024))
    else
        printf '%s.%s MB' $((n / 1048576)) $(((n % 1048576) * 10 / 1048576))
    fi
}

cl_count_lines() {
    local lines
    lines=$(($(wc -l < "$1")))
    [ -s "$1" ] && [ -n "$(tail -c 1 "$1")" ] && lines=$((lines + 1))
    printf '%s' "$lines"
}

# CL_DESC: "2 lines, 41 characters", with CL_PREVIEW holding the start for -s.
cl_describe_text() {
    local f=$1 lines chars first
    lines=$(cl_count_lines "$f")
    chars=$(($(wc -m < "$f")))
    CL_DESC="$(cl_plural "$lines" line), $(cl_plural "$chars" character)"
    CL_PREVIEW=""
    if [ "$OPT_SILENT" -eq 1 ] && [ "$OPT_SECRET" -eq 0 ]; then
        first=$(head -n 1 "$f" |
            LC_ALL=C sed -E -e "$SED_CSI" -e "$SED_OSC" -e "$SED_CHARSET" -e "$SED_KEYPAD" 2> /dev/null |
            tr '\t\r' '  ' |
            LC_ALL=C tr -d '\000-\037\177')
        if [ "${#first}" -gt 60 ]; then
            first="${first:0:60}…"
        elif [ "$lines" -gt 1 ]; then
            first="${first:+$first }…"
        fi
        [ -n "$first" ] && CL_PREVIEW=": $first"
    fi
}

# CL_DESC: "a picture (PNG, 1240 x 1754, 312 KB)" or "data (application/pdf, 2.1 MB)".
cl_describe_binary() {
    local f=$1 type=$2 size dims="" fmt desc
    size=$(($(wc -c < "$f")))
    if cl_have file; then
        # Skip DPI/resolution pairs (such as JFIF "density 72x72") before real dimensions.
        desc=$(file -b "$f" 2> /dev/null | sed -E 's/(density|resolution) [0-9]+ ?x ?[0-9]+//g')
        dims=$(printf '%s' "$desc" | grep -oE '[0-9]+ ?x ?[0-9]+' | head -n 1 | sed -E 's/ ?x ?/ x /')
    fi
    case "$type" in
        image/*)
            fmt=$(printf '%s' "${type#image/}" | tr '[:lower:]' '[:upper:]')
            case "$fmt" in
                SVG+XML) fmt=SVG ;;
                X-MS-BMP) fmt=BMP ;;
                X-ICON | VND.MICROSOFT.ICON) fmt=ICO ;;
            esac
            if [ -n "$dims" ]; then
                CL_DETAIL="$fmt, $dims, $(cl_size_words "$size")"
            else
                CL_DETAIL="$fmt, $(cl_size_words "$size")"
            fi
            CL_DESC="a picture ($CL_DETAIL)"
            ;;
        *)
            CL_DETAIL="$type, $(cl_size_words "$size")"
            CL_DESC="data ($CL_DETAIL)"
            ;;
    esac
}

cl_where() {
    local w=""
    case "$ROUTE_USED" in
        terminal) w=" through the terminal" ;;
        tmux) w=" through tmux" ;;
    esac
    [ "$OPT_PRIMARY" -eq 1 ] && w="$w to the primary selection"
    [ -n "$ROUTE_NOTES" ] && w="$w ($ROUTE_NOTES)"
    [ "$CMD_STATUS" -ne 0 ] && w="$w; the command stopped with status $CMD_STATUS"
    printf '%s' "$w"
}

cl_clear_delay() {
    if [ -n "$CLEAR_AFTER" ]; then
        printf '%s' "$CLEAR_AFTER"
    elif [ "$OPT_SECRET" -eq 1 ]; then
        printf '45'
    fi
}

# Copy the captured output (a text or a picture) and say what was copied.
cl_copy_output() {
    local out=$1 text type delay tail_msg="" shape_note=""
    cl_workdir
    if cl_has_nul "$out"; then
        if [ "$OPT_SECRET" -eq 1 ]; then
            cl_die "$EX_CL" "nothing copied: a secret is text, and this output is not"
        fi
        type=$(cl_mime "$out")
        cl_copy picture "$out" "$type" || cl_die "$EX_CL" "nothing copied: $ROUTE_NOTES"
        cl_describe_binary "$out" "$type"
        if [ "$OPT_QUOTE$OPT_CMDLINE$OPT_MARKDOWN$JOIN_SET" != 0000 ]; then
            shape_note=", as it came (-c, -m, -Q and -j shape a text only)"
        fi
        delay=$(cl_clear_delay)
        if [ -n "$delay" ] && cl_schedule_clear "$delay" "$out" "$type"; then
            tail_msg="; the clipboard is cleared in $delay s if it still holds it"
        fi
        cl_say_ok "copied $CL_DESC" "$shape_note$(cl_where)$tail_msg"
        return 0
    fi
    text="$WORK/text"
    cl_shape "$out" "$text"
    if [ ! -s "$text" ]; then
        cl_nothing "$EX_EMPTY" "$(cl_what) printed only escape sequences or blank lines"
    fi
    if [ "$OPT_SECRET" -eq 1 ]; then
        cl_copy secret "$text" secret || cl_die "$EX_CL" "nothing copied: $ROUTE_NOTES"
    else
        cl_copy text "$text" text || cl_die "$EX_CL" "nothing copied: $ROUTE_NOTES"
    fi
    cl_describe_text "$text"
    delay=$(cl_clear_delay)
    if [ -n "$delay" ] && cl_schedule_clear "$delay" "$text" text; then
        case "$ROUTE_USED" in
            terminal | tmux) tail_msg="; the clipboard is emptied in $delay s, whatever it then holds" ;;
            *) tail_msg="; the clipboard is cleared in $delay s if it still holds it" ;;
        esac
    fi
    if [ "$OPT_SECRET" -eq 1 ]; then
        [ "$ROUTE_USED" = copyq ] && tail_msg="$tail_msg, and CopyQ keeps it out of its history"
        cl_say_ok "copied a secret of $(cl_plural "$(cl_count_lines "$text")" line)" "$(cl_where)$tail_msg"
    else
        cl_say_ok "copied $CL_DESC" "$CL_PREVIEW$(cl_where)$tail_msg"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# The modes
# ---------------------------------------------------------------------------

# The tee of the command's output: the screen and the file at once.
cl_tee() {
    local tty=0
    [ -t 1 ] && tty=1
    if cl_have perl; then
        perl -e "$CL_PERL_TEE" "$1" "$tty"
    else
        tee "$1"
    fi
}

cl_alias_hint() {
    # shellcheck disable=SC2016
    printf ' (an alias or a function runs after: eval "$(cl --shell-init bash)" or zsh)'
}

# Refuse a command that cannot run, with the status a shell would give.
cl_check_command() {
    local name=$1 kind
    if [ -z "$name" ]; then
        cl_nothing "$EX_NOTFOUND" "no command named ''"
    fi
    case "$name" in
        */*)
            if [ -d "$name" ]; then
                cl_nothing "$EX_NOEXEC" "$name is a folder, not a command"
            elif [ ! -e "$name" ]; then
                cl_nothing "$EX_NOTFOUND" "no command named $name"
            elif [ ! -x "$name" ]; then
                cl_nothing "$EX_NOEXEC" "$name cannot be run (it is not executable)"
            fi
            ;;
        *)
            kind=$(type -t -- "$name" 2> /dev/null)
            case "$kind" in
                builtin | file) ;;
                *)
                    # The functions of cl itself never run in place of a command.
                    if ! type -P -- "$name" > /dev/null 2>&1; then
                        cl_nothing "$EX_NOTFOUND" "no command named $name$(cl_alias_hint)"
                    fi
                    ;;
            esac
            ;;
    esac
}

cl_after() {
    local status=$1 out=$2
    CMD_STATUS=$status
    # An output shown on the terminal without a final newline would run into
    # the line that follows.
    if [ "$OPT_SILENT" -eq 0 ] && [ "$OPT_SECRET" -eq 0 ] && [ -t 1 ] && [ -s "$out" ] &&
        [ -n "$(tail -c 1 "$out")" ] && ! cl_has_nul "$out"; then
        SHOWN_OPEN=1
    fi
    if [ "$status" -ne 0 ]; then
        case "$status" in
            129 | 130 | 131 | 137 | 143) cl_nothing "$status" "$(cl_what) was interrupted" ;;
        esac
        [ "$OPT_ALWAYS" -eq 1 ] || cl_nothing "$status" "$(cl_what) stopped with status $status"
    fi
    if [ ! -s "$out" ]; then
        local why
        if [ -n "$CMD_NAME" ]; then
            why="$CMD_NAME printed nothing; the clipboard keeps what it had"
        else
            why="nothing came through the pipe; the clipboard keeps what it had"
        fi
        if [ "$status" -ne 0 ]; then
            cl_nothing "$status" "$why"
        fi
        cl_nothing "$EX_EMPTY" "$why"
    fi
    cl_copy_output "$out"
    exit "$status"
}

cl_run() {
    local status tee_status=0 out
    local -a ps=()
    CMD_NAME=$1
    if [ -n "$GIVEN_LINE" ]; then
        CMD_LINE=$GIVEN_LINE
    else
        CMD_LINE=$(cl_quote_words "$@")
    fi
    cl_check_command "$1"
    cl_workdir
    out="$WORK/out"
    if [ "$OPT_SILENT" -eq 1 ] || [ "$OPT_SECRET" -eq 1 ]; then
        if [ "$OPT_STDERR" -eq 1 ]; then
            command -- "$@" > "$out" 2>&1
            status=$?
        else
            command -- "$@" > "$out"
            status=$?
        fi
    else
        if [ "$OPT_STDERR" -eq 1 ]; then
            command -- "$@" 2>&1 | cl_tee "$out"
            ps=("${PIPESTATUS[@]}")
        else
            command -- "$@" | cl_tee "$out"
            ps=("${PIPESTATUS[@]}")
        fi
        status=${ps[0]}
        tee_status=${ps[1]}
        if [ "$status" -eq 0 ] && [ "$tee_status" -ne 0 ] && [ "$tee_status" -ne 141 ]; then
            cl_die "$EX_CL" "nothing copied: could not write the captured output"
        fi
    fi
    cl_after "$status" "$out"
}

cl_pipe() {
    local out
    CMD_LINE=$GIVEN_LINE
    CMD_NAME=${GIVEN_LINE%% *}
    cl_workdir
    out="$WORK/out"
    if [ "$OPT_SILENT" -eq 1 ] || [ "$OPT_SECRET" -eq 1 ]; then
        cat > "$out" || cl_die "$EX_CL" "nothing copied: could not read the pipe"
    else
        cl_tee "$out"
        local tee_status=$?
        if [ "$tee_status" -ne 0 ] && [ "$tee_status" -ne 141 ]; then
            cl_die "$EX_CL" "nothing copied: could not write the captured output"
        fi
    fi
    cl_after "${GIVEN_STATUS:-0}" "$out"
}

cl_abspath() {
    local f=$1 dir base p
    if [ -d "$f" ]; then
        (CDPATH="" cd -- "$f" && pwd -P)
        return
    fi
    dir=$(dirname -- "$f")
    base=$(basename -- "$f")
    p=$(CDPATH="" cd -- "$dir" && pwd -P) || return 1
    [ "$p" = / ] && p=""
    printf '%s/%s\n' "$p" "$base"
}

# Percent-encoding of a path for a file:// address (RFC 3986): every byte
# but the letters, digits and - . _ ~ / becomes %XX.
cl_uri_escape() {
    local b ch out=""
    for b in $(printf '%s' "$1" | od -An -tx1 -v | tr 'a-f' 'A-F'); do
        case "$b" in
            2D | 2E | 2F | 5F | 7E | 3[0-9] | 4[1-9A-F] | 5[0-9A] | 6[1-9A-F] | 7[0-9A])
                printf -v ch '%b' "\\x$b"
                out=$out$ch
                ;;
            *) out="$out%$b" ;;
        esac
    done
    printf '%s' "$out"
}

cl_files() {
    local f abs uri n=0 names="" type delay tail_msg=""
    [ "${1:-}" = -- ] && shift
    [ $# -gt 0 ] || cl_usage_error "-f needs at least one file"
    [ "$OPT_SECRET" -eq 0 ] || cl_usage_error "-S copies a text, not files"
    for f in "$@"; do
        [ -e "$f" ] || cl_die "$EX_CL" "nothing copied: no file named $f"
    done
    cl_workdir
    delay=$(cl_clear_delay)
    # One picture goes as the picture: it pastes into a message or a document.
    if [ $# -eq 1 ] && [ -f "$1" ]; then
        type=$(cl_mime "$1")
        case "$type" in
            image/*)
                cl_copy picture "$1" "$type" || cl_die "$EX_CL" "nothing copied: $ROUTE_NOTES"
                cl_describe_binary "$1" "$type"
                if [ -n "$delay" ] && cl_schedule_clear "$delay" "$1" "$type"; then
                    tail_msg="; the clipboard is cleared in $delay s if it still holds it"
                fi
                cl_say_ok "copied the picture $(basename -- "$1") ($CL_DETAIL)" "$(cl_where)$tail_msg"
                exit 0
                ;;
        esac
    fi
    : > "$WORK/uris"
    : > "$WORK/paths"
    printf 'copy' > "$WORK/gnome"
    for f in "$@"; do
        abs=$(cl_abspath "$f") || cl_die "$EX_CL" "nothing copied: cannot find where $f is"
        uri="file://$(cl_uri_escape "$abs")"
        printf '%s\r\n' "$uri" >> "$WORK/uris"
        printf '\n%s' "$uri" >> "$WORK/gnome"
        if [ "$n" -eq 0 ]; then
            printf '%s' "$abs" >> "$WORK/paths"
        else
            printf '\n%s' "$abs" >> "$WORK/paths"
        fi
        n=$((n + 1))
        if [ "$n" -le 3 ]; then
            names="${names:+$names, }$(basename -- "$f")"
        fi
    done
    [ "$n" -gt 3 ] && names="$names and $((n - 3)) more"
    cl_copy files "$WORK/uris" files || cl_die "$EX_CL" "nothing copied: $ROUTE_NOTES"
    if [ -n "$delay" ] && cl_schedule_clear "$delay" "$WORK/uris" text/uri-list; then
        tail_msg="; the clipboard is cleared in $delay s if it still holds it"
    fi
    cl_say_ok "copied $(cl_plural "$n" file): $names" "$(cl_where)$tail_msg"
    exit 0
}

# -o: what the clipboard holds, on standard output.
cl_paste() {
    local route types="" text_type="" image_type="" t tried=0 saw_empty=0 st err ext listed
    cl_workdir
    for route in $(cl_routes_for read); do
        cl_valid_route "$route" || cl_usage_error "no route named $route; the routes are wayland, copyq, x11, macos, tmux and terminal"
        case "$route" in
            terminal | tmux) cl_die "$EX_CL" "the clipboard cannot be read through the terminal" ;;
        esac
        [ -n "$OPT_VIA" ] || cl_route_ready "$route" || continue
        tried=1
        types=""
        text_type=""
        image_type=""
        err="$WORK/err.$route"
        : > "$err"
        case "$route" in
            wayland)
                if ! cl_have wl-paste; then
                    cl_note "wl-paste is not installed"
                    continue
                fi
                local -a p=()
                [ "$OPT_PRIMARY" -eq 1 ] && p=(--primary)
                types=$(cl_with_timeout wl-paste ${p[@]+"${p[@]}"} --list-types 2> "$err")
                st=$?
                if [ "$st" -ne 0 ]; then
                    if grep -qi 'nothing is copied' "$err" 2> /dev/null; then
                        saw_empty=1
                        break
                    fi
                    cl_note "$(cl_reason "$st" wl-paste "$err")"
                    continue
                fi
                ;;
            copyq)
                if ! cl_have copyq; then
                    cl_note "copyq is not installed"
                    continue
                fi
                local target=clipboard
                [ "$OPT_PRIMARY" -eq 1 ] && target=selection
                types=$(cl_with_timeout copyq "$target" '?' 2> "$err")
                st=$?
                if [ "$st" -ne 0 ]; then
                    cl_note "$(cl_reason "$st" copyq "$err")"
                    continue
                fi
                ;;
            x11)
                if cl_have xclip; then
                    local sel=clipboard
                    [ "$OPT_PRIMARY" -eq 1 ] && sel=primary
                    types=$(cl_with_timeout xclip -selection "$sel" -t TARGETS -o 2> "$err")
                    st=$?
                    if [ "$st" -ne 0 ]; then
                        if grep -qiE 'target.*not available|nothing' "$err" 2> /dev/null; then
                            saw_empty=1
                            break
                        fi
                        cl_note "$(cl_reason "$st" xclip "$err")"
                        continue
                    fi
                elif cl_have xsel; then
                    types="text/plain"
                else
                    cl_note "neither xclip nor xsel is installed"
                    continue
                fi
                ;;
            macos)
                if ! cl_have pbpaste; then
                    cl_note "pbpaste is not installed"
                    continue
                fi
                types="text/plain"
                ;;
        esac
        if [ -z "$types" ]; then
            saw_empty=1
            break
        fi
        while IFS= read -r t; do
            case "$t" in
                text/plain* | UTF8_STRING | STRING | TEXT) [ -n "$text_type" ] || text_type=$t ;;
                image/*) [ -n "$image_type" ] || image_type=$t ;;
            esac
        done <<EOF
$types
EOF
        if [ -n "$text_type" ]; then
            cl_read_via "$route" text > "$WORK/paste"
            st=$?
            if [ "$st" -eq 124 ]; then
                cl_note "$route did not answer within $(cl_timeout_secs) s"
                continue
            fi
            if [ "$st" -ne 0 ]; then
                cl_note "$route could not read the clipboard"
                continue
            fi
            if [ ! -s "$WORK/paste" ]; then
                saw_empty=1
                break
            fi
            cat "$WORK/paste"
            if [ -t 1 ] && [ -n "$(tail -c 1 "$WORK/paste")" ]; then
                printf '\n'
            fi
            exit 0
        fi
        if [ -n "$image_type" ]; then
            if [ -t 1 ]; then
                ext=${image_type#image/}
                ext=${ext%%+*}
                cl_die "$EX_CL" "the clipboard holds a picture ($image_type); send it to a file: cl -o > picture.$ext"
            fi
            cl_read_via "$route" "$image_type"
            exit $?
        fi
        listed=$(printf '%s' "$types" | tr '\n' ',' | sed -E 's/,+$//; s/,/, /g')
        cl_die "$EX_CL" "the clipboard holds neither text nor a picture (types: $listed)"
    done
    if [ "$saw_empty" -eq 1 ]; then
        if [ "$OPT_PRIMARY" -eq 1 ]; then
            cl_quiet_exit "$EX_EMPTY" "the primary selection is empty"
        else
            cl_quiet_exit "$EX_EMPTY" "the clipboard is empty"
        fi
    fi
    if [ "$tried" -eq 0 ]; then
        if [ "$OPT_PRIMARY" -eq 1 ] && cl_is_macos; then
            cl_die "$EX_CL" "macOS has no primary selection"
        fi
        cl_die "$EX_CL" "no clipboard can be read here; cl --doctor says more"
    fi
    if [ -n "$ROUTE_NOTES" ]; then
        cl_die "$EX_CL" "the clipboard could not be read: $ROUTE_NOTES"
    fi
    cl_die "$EX_CL" "the clipboard could not be read"
}

cl_clear() {
    local route where=""
    for route in $(cl_routes_for clear); do
        cl_valid_route "$route" || cl_usage_error "no route named $route; the routes are wayland, copyq, x11, macos, tmux and terminal"
        [ -n "$OPT_VIA" ] || cl_route_ready "$route" || continue
        if cl_clear_via "$route"; then
            ROUTE_USED=$route
            case "$ROUTE_USED" in
                terminal) where=" through the terminal" ;;
                tmux) where=" through tmux" ;;
            esac
            if [ "$OPT_PRIMARY" -eq 1 ]; then
                cl_say_ok "cleared the primary selection" "$where"
            else
                cl_say_ok "cleared the clipboard" "$where"
            fi
            exit 0
        fi
    done
    cl_die "$EX_CL" "the clipboard could not be cleared; cl --doctor says more"
}

cl_version_of() {
    local v
    case "$1" in
        wl-copy) v=$(wl-copy --version 2> /dev/null | head -n 1) ;;
        xclip) v=$(xclip -version 2>&1 | head -n 1) ;;
        xsel) v=$(xsel --version 2>&1 | head -n 1) ;;
        copyq) v=$(copyq --version 2> /dev/null | head -n 1) ;;
        tmux) v=$(tmux -V 2> /dev/null) ;;
        perl) v=$(perl -e 'printf "perl %vd", $^V' 2> /dev/null) ;;
        file) v=$(file --version 2> /dev/null | head -n 1) ;;
        *) v=$1 ;;
    esac
    printf '%s' "${v:-$1}"
}

cl_doctor_detail() {
    case "$1" in
        wayland) printf '(%s)' "$(cl_version_of wl-copy)" ;;
        copyq) printf '(%s, running)' "$(cl_version_of copyq)" ;;
        x11) if cl_have xclip; then printf '(%s)' "$(cl_version_of xclip)"; else printf '(%s)' "$(cl_version_of xsel)"; fi ;;
        macos) printf '(pbcopy)' ;;
        tmux) printf '(%s)' "$(cl_version_of tmux)" ;;
        terminal) printf '(OSC 52, text up to 768 KB, if the terminal accepts it)' ;;
    esac
}

cl_detect_terminal() {
    if [ -n "${HC_TERMINAL_ID:-}" ]; then
        printf 'Herdr terminal %s, which accepts OSC 52' "$HC_TERMINAL_ID"
    elif [ -n "${GHOSTTY_RESOURCES_DIR:-}" ] || [ "${TERM_PROGRAM:-}" = ghostty ]; then
        printf 'Ghostty, which accepts OSC 52'
    elif [ -n "${KITTY_WINDOW_ID:-}" ] || [ "${TERM:-}" = xterm-kitty ]; then
        printf 'kitty, which accepts OSC 52'
    elif [ -n "${WEZTERM_EXECUTABLE:-}" ] || [ "${TERM_PROGRAM:-}" = WezTerm ]; then
        printf 'WezTerm, which accepts OSC 52'
    elif [ "${TERM_PROGRAM:-}" = iTerm.app ]; then
        printf 'iTerm2 (accepts OSC 52 once allowed in its settings)'
    elif [ "${TERM_PROGRAM:-}" = Apple_Terminal ]; then
        printf 'macOS Terminal (does not accept OSC 52)'
    elif [ "${TERM_PROGRAM:-}" = Alacritty ] || [ -n "${ALACRITTY_WINDOW_ID:-}" ]; then
        printf 'Alacritty, which accepts OSC 52'
    else
        case "${TERM:-}" in
            foot | foot-*) printf 'foot, which accepts OSC 52' ;;
            *) [ -n "${TERM_PROGRAM:-}" ] && printf '%s' "$TERM_PROGRAM" ;;
        esac
    fi
}

cl_doctor_kv() {
    local label=$1 value=$2 tone=${3:-}
    if cl_colour_out; then
        if [ "$tone" = warn ]; then
            printf '  \033[2m%-13s\033[0m \033[33m%s\033[0m\n' "$label" "$value"
        else
            printf '  \033[2m%-13s\033[0m %s\n' "$label" "$value"
        fi
    else
        printf '  %-11s %s\n' "$label" "$value"
    fi
}

cl_doctor_line() {
    local label=$1 kind=$2 r ready="" first="" detail="" rest=""
    for r in $(cl_routes_for "$kind"); do
        cl_valid_route "$r" || continue
        cl_route_ready "$r" || continue
        ready="$ready $r"
    done
    for r in $ready; do
        if [ -z "$first" ]; then
            first=$r
            detail=$(cl_doctor_detail "$r")
        else
            rest="${rest:+$rest, }$r"
        fi
    done
    if cl_colour_out; then
        if [ -z "$first" ]; then
            printf '  \033[31m○\033[0m \033[2m%-11s\033[0m \033[31mnone reachable\033[0m\n' "$label"
        elif [ -n "$rest" ]; then
            printf '  \033[32m●\033[0m \033[2m%-11s\033[0m \033[1m%s\033[0m %s\033[2m; if it fails: %s\033[0m\n' \
                "$label" "$first" "$detail" "$rest"
        else
            printf '  \033[32m●\033[0m \033[2m%-11s\033[0m \033[1m%s\033[0m %s\n' "$label" "$first" "$detail"
        fi
    else
        if [ -z "$first" ]; then
            printf '  %-11s none reachable\n' "$label"
        elif [ -n "$rest" ]; then
            printf '  %-11s %s %s; if it fails: %s\n' "$label" "$first" "$detail" "$rest"
        else
            printf '  %-11s %s %s\n' "$label" "$first" "$detail"
        fi
    fi
}

cl_doctor_head() {
    if cl_colour_out; then
        printf '\n\033[1m%s\033[0m\n' "$1"
    else
        printf '\n%s\n' "$1"
    fi
}

# --doctor: what cl sees and which way a copy would go. Nothing changes.
cl_doctor() {
    local session="" term="" notes_shown=0 routes_head="Routes"
    if cl_colour_out; then
        printf '\033[1mcl %s\033[0m\n' "$CL_VERSION"
    else
        printf 'cl %s\n' "$CL_VERSION"
    fi

    cl_doctor_head "Environment"
    if cl_in_ssh; then
        session="an SSH session"
    elif cl_is_macos; then
        session="macOS"
    fi
    if [ -n "${WAYLAND_DISPLAY:-}" ]; then
        session="${session:+$session, }Wayland ($WAYLAND_DISPLAY)"
    fi
    if [ -n "${DISPLAY:-}" ]; then
        session="${session:+$session, }X11 ($DISPLAY)"
    fi
    if [ -n "${XDG_CURRENT_DESKTOP:-}" ]; then
        session="${session:+$session, }desktop $XDG_CURRENT_DESKTOP"
    fi
    cl_doctor_kv "Session" "${session:-no graphical session}"
    term=$(cl_detect_terminal)
    [ -n "${TMUX:-}" ] && term="${term:+$term, }inside tmux"
    if cl_tty_opens; then
        term="${term:+$term, }attached"
    else
        term="${term:+$term, }none attached (a script or an agent)"
    fi
    cl_doctor_kv "Terminal" "$term"
    if [ -n "$OPT_VIA" ]; then
        cl_doctor_kv "Override" "route forced to $OPT_VIA (by ${VIA_SOURCE:---via})" warn
    fi
    if [ -n "${CL_TIMEOUT:-}" ]; then
        cl_doctor_kv "Timeout" "$(cl_timeout_secs) s (by CL_TIMEOUT)"
    fi
    if cl_have perl; then
        cl_doctor_kv "Screen" "a picture is kept off the screen ($(cl_version_of perl))"
    else
        cl_doctor_kv "Screen" "without perl, a picture would be shown as raw bytes" warn
    fi

    [ "$OPT_PRIMARY" -eq 1 ] && routes_head="Routes (primary selection)"
    cl_doctor_head "$routes_head"
    cl_doctor_line "Text" text
    cl_doctor_line "Pictures" picture
    cl_doctor_line "Files" files
    cl_doctor_line "Secrets" secret
    cl_doctor_line "Paste (-o)" read

    if [ "$COPYQ_STATE" = yes ]; then
        [ "$notes_shown" -eq 0 ] && { cl_doctor_head "Notes"; notes_shown=1; }
        cl_doctor_kv "History" "CopyQ keeps every copy but the secrets"
    elif ! cl_in_ssh && cl_have copyq && [ "$COPYQ_STATE" = no ]; then
        [ "$notes_shown" -eq 0 ] && { cl_doctor_head "Notes"; notes_shown=1; }
        cl_doctor_kv "CopyQ" "installed, not running (start it for multi-format file copies and secret history exclusion)" warn
    fi
    if ! cl_in_ssh && [ -n "${WAYLAND_DISPLAY:-}" ] && ! cl_have wl-copy; then
        [ "$notes_shown" -eq 0 ] && { cl_doctor_head "Notes"; notes_shown=1; }
        cl_doctor_kv "Wayland" "wl-copy is not installed (on Ubuntu: sudo apt install wl-clipboard)" warn
    fi
    if ! cl_in_ssh && [ -z "${WAYLAND_DISPLAY:-}" ] && [ -n "${DISPLAY:-}" ] && ! cl_have xclip && ! cl_have xsel; then
        [ "$notes_shown" -eq 0 ] && { cl_doctor_head "Notes"; notes_shown=1; }
        cl_doctor_kv "X11" "neither xclip nor xsel is installed" warn
    fi

    if cl_colour_out; then
        printf '\n\033[2mNothing was changed.\033[0m\n'
    else
        printf '\nNothing was changed.\n'
    fi
}

# ---------------------------------------------------------------------------
# The completion and the shell additions
# ---------------------------------------------------------------------------

cl_completion() {
    case "$1" in
        bash)
            cat << 'EOS'
# bash completion for cl, from "cl --completion bash".
# Author: Dr. Denys Dutykh (Mathematics Department, Khalifa University of
#         Science and Technology, Abu Dhabi, UAE).
_cl() {
    local cur prev i word prefix offset=0
    local IFS=$' \t\n'
    cur=${COMP_WORDS[COMP_CWORD]}
    prev=${COMP_WORDS[COMP_CWORD-1]}
    i=1
    while [ "$i" -lt "$COMP_CWORD" ]; do
        word=${COMP_WORDS[i]}
        case "$word" in
            --) offset=$((i + 1)); break ;;
            -j|--join|--via|--clear-after|--status|--line|--completion|--shell-init) i=$((i + 2)) ;;
            -f|--file) return 0 ;;
            --*) i=$((i + 1)) ;;
            -j*) i=$((i + 1)) ;;
            -?*)
                prefix=${word%%j*}
                case "$prefix" in
                    *f*) return 0 ;;
                esac
                case "$word" in
                    *j) i=$((i + 2)) ;;
                    *) i=$((i + 1)) ;;
                esac
                ;;
            *) offset=$i; break ;;
        esac
    done
    if [ "$offset" -eq 0 ] || [ "$offset" -ge "$COMP_CWORD" ]; then
        case "$prev" in
            --via) COMPREPLY=($(compgen -W "wayland copyq x11 macos tmux terminal" -- "$cur")); return 0 ;;
            --completion) COMPREPLY=($(compgen -W "bash zsh" -- "$cur")); return 0 ;;
            --shell-init) COMPREPLY=($(compgen -W "bash zsh" -- "$cur")); return 0 ;;
            -j|--join|--clear-after|--status|--line) return 0 ;;
        esac
        if [ "$offset" -eq 0 ] && [[ $cur == -* ]]; then
            COMPREPLY=($(compgen -W "-s --silent -q --quiet -a --always -e --stderr -r --raw -p --primary -c --command -m --markdown -Q --quote -j --join -f --file -S --secret --clear-after -o --paste --clear --via --doctor --completion --shell-init --status --line -h --help -V --version --" -- "$cur"))
        else
            COMPREPLY=($(compgen -c -- "$cur"))
        fi
        return 0
    fi
    if declare -F _comp_command_offset > /dev/null 2>&1; then
        _comp_command_offset "$offset"
    elif declare -F _command_offset > /dev/null 2>&1; then
        _command_offset "$offset"
    fi
}
complete -F _cl -o bashdefault -o default cl
EOS
            ;;
        zsh)
            cat << 'EOS'
#compdef cl
# zsh completion for cl, from "cl --completion zsh".
# Author: Dr. Denys Dutykh (Mathematics Department, Khalifa University of
#         Science and Technology, Abu Dhabi, UAE).
_arguments -s -S \
    '(-s --silent)'{-s,--silent}'[do not show the output]' \
    '(-q --quiet)'{-q,--quiet}'[no confirmation line]' \
    '(-a --always)'{-a,--always}'[copy even when the command fails]' \
    '(-e --stderr)'{-e,--stderr}'[copy the error stream too]' \
    '(-r --raw)'{-r,--raw}'[copy the bytes as they came]' \
    '(-p --primary)'{-p,--primary}'[use the primary selection]' \
    '(-c --command)'{-c,--command}'[put the command line first]' \
    '(-m --markdown)'{-m,--markdown}'[wrap in a Markdown code block]' \
    '(-Q --quote)'{-Q,--quote}'[quote every line for the shell]' \
    '(-j --join)'{-j,--join}'[join the lines with a separator]:separator: ' \
    '(-S --secret)'{-S,--secret}'[a secret: never shown, cleared after 45 s]' \
    '--clear-after[seconds before the clipboard is cleared]:seconds: ' \
    '--via[the route to the clipboard]:route:(wayland copyq x11 macos tmux terminal)' \
    '--status[with a pipe: exit status of the command]:status: ' \
    '--line[with a pipe: command line for -c and messages]:line: ' \
    '(-o --paste --clear)'{-f,--file}'[put files on the clipboard]:*:file:_files' \
    '(-f --file --clear)'{-o,--paste}'[print the clipboard]' \
    '(-f --file -o --paste)--clear[empty the clipboard]' \
    '(- *)--doctor[say which way a copy would go]' \
    '(- *)--completion[print a completion script]:shell:(bash zsh)' \
    '(- *)--shell-init[print the shell additions]:shell:(bash zsh)' \
    '(- *)'{-h,--help}'[show the help]' \
    '(- *)'{-V,--version}'[show the version]' \
    '(-)1:command: _command_names -e' \
    '*::arguments: _normal'
EOS
            ;;
        *) cl_usage_error "--completion takes bash or zsh" ;;
    esac
}

cl_shell_init() {
    case "$1" in
        bash)
            cat << 'EOS'
# The shell additions of cl, from "cl --shell-init bash".
# Author: Dr. Denys Dutykh (Mathematics Department, Khalifa University of
#         Science and Technology, Abu Dhabi, UAE).
#
# The function cl runs a first word that is an alias, a function or a builtin
# of this shell in the shell itself (cl ll, cl history 5), then hands its
# output and status to the program cl. Any other command goes to the program
# directly. The keys Ctrl+X Ctrl+W copy the command line being typed (not
# Ctrl+X Ctrl+C: the terminal turns Ctrl+C into an interrupt before bash sees it).
if [ -n "${BASH_VERSION:-}" ] && [ "${BASH_VERSINFO[0]}" -ge 4 ]; then
    cl() {
        local i=1 word kind tmp status line errs=0 k len ch old_int
        local -a opts=()
        while [ "$i" -le "$#" ]; do
            word=${!i}
            case "$word" in
                --) i=$((i + 1)); break ;;
                -j|--join|--via|--clear-after|--line)
                    if [ $((i + 1)) -gt "$#" ]; then
                        command cl "$@"
                        return
                    fi
                    opts+=("$word")
                    i=$((i + 1))
                    opts+=("${!i}")
                    i=$((i + 1))
                    ;;
                --status|--status=*|-f|--file|-o|--paste|--clear|--doctor|--completion|--shell-init|-h|--help|-V|--version)
                    command cl "$@"
                    return
                    ;;
                --stderr) errs=1; opts+=("$word"); i=$((i + 1)) ;;
                --*) opts+=("$word"); i=$((i + 1)) ;;
                -j*) opts+=("$word"); i=$((i + 1)) ;;
                -?*)
                    k=1
                    len=${#word}
                    while [ "$k" -lt "$len" ]; do
                        ch=${word:k:1}
                        case "$ch" in
                            f|o|h|V)
                                command cl "$@"
                                return
                                ;;
                            e) errs=1 ;;
                            j)
                                if [ $((k + 1)) -eq "$len" ]; then
                                    if [ $((i + 1)) -gt "$#" ]; then
                                        command cl "$@"
                                        return
                                    fi
                                    opts+=("$word")
                                    i=$((i + 1))
                                    opts+=("${!i}")
                                    word=""
                                fi
                                break
                                ;;
                        esac
                        k=$((k + 1))
                    done
                    [ -n "$word" ] && opts+=("$word")
                    i=$((i + 1))
                    ;;
                *) break ;;
            esac
        done
        if [ "$i" -gt "$#" ]; then
            command cl "$@"
            return
        fi
        word=${!i}
        kind=$(type -t -- "$word" 2> /dev/null)
        case "$kind" in
            alias | function | builtin | keyword) ;;
            *)
                command cl "$@"
                return
                ;;
        esac
        line=$(printf '%q ' "${@:i}")
        line=${line% }
        tmp=$(mktemp "${TMPDIR:-/tmp}/cl-shell.XXXXXX") || return 125
        old_int=$(trap -p INT)
        trap 'rm -f -- "$tmp"' INT
        if [ "$errs" -eq 1 ]; then
            eval "$line" > "$tmp" 2>&1
        else
            eval "$line" > "$tmp"
        fi
        status=$?
        eval "${old_int:-trap - INT}"
        if [ -f "$tmp" ]; then
            command cl --status "$status" --line "$line" ${opts[@]+"${opts[@]}"} < "$tmp"
            status=$?
            rm -f -- "$tmp"
        else
            command cl --status "$status" --line "$line" ${opts[@]+"${opts[@]}"} < /dev/null
            status=$?
        fi
        return "$status"
    }
    if [[ $- == *i* ]]; then
        __cl_copy_line() {
            [ -n "$READLINE_LINE" ] || return 0
            local err
            if err=$(printf '%s' "$READLINE_LINE" | command cl -s -q 2>&1); then
                if [ -t 2 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != dumb ]; then
                    printf '\r\033[K\033[1;32m✓\033[0m copied the command line\n' >&2
                else
                    printf '\r\033[K✓ copied the command line\n' >&2
                fi
            elif [ -n "$err" ]; then
                printf '\r\033[K%s\n' "$err" >&2
            fi
        }
        # A shell without line editing (bash -i in a script) has nothing to bind.
        bind -x '"\C-x\C-w": __cl_copy_line' 2> /dev/null
    fi
fi
EOS
            ;;
        zsh)
            cat << 'EOS'
# The shell additions of cl, from "cl --shell-init zsh".
# Author: Dr. Denys Dutykh (Mathematics Department, Khalifa University of
#         Science and Technology, Abu Dhabi, UAE).
#
# The function cl runs a first word that is an alias, a function, a builtin or
# a reserved word of this shell in the shell itself (cl ll, cl history -5), then
# hands its output and status to the program cl. Any other command goes to the
# program directly. The keys Ctrl+X Ctrl+W copy the command line being typed.
if [ -n "${ZSH_VERSION:-}" ]; then
    cl() {
        emulate -L zsh
        local i=1 word kind tmp st line errs=0 k len ch
        local -a opts=()
        while (( i <= $# )); do
            word=$argv[i]
            case "$word" in
                --) (( i++ )); break ;;
                -j|--join|--via|--clear-after|--line)
                    if (( i + 1 > $# )); then
                        command cl "$@"
                        return
                    fi
                    opts+=("$word" "$argv[i+1]")
                    (( i += 2 ))
                    ;;
                --status|--status=*|-f|--file|-o|--paste|--clear|--doctor|--completion|--shell-init|-h|--help|-V|--version)
                    command cl "$@"
                    return
                    ;;
                --stderr) errs=1; opts+=("$word"); (( i++ )) ;;
                --*) opts+=("$word"); (( i++ )) ;;
                -j*) opts+=("$word"); (( i++ )) ;;
                -?*)
                    len=${#word}
                    k=2
                    while (( k <= len )); do
                        ch=${word[k]}
                        case "$ch" in
                            f|o|h|V)
                                command cl "$@"
                                return
                                ;;
                            e) errs=1 ;;
                            j)
                                if (( k == len )); then
                                    if (( i + 1 > $# )); then
                                        command cl "$@"
                                        return
                                    fi
                                    opts+=("$word" "$argv[i+1]")
                                    (( i++ ))
                                    word=""
                                fi
                                break
                                ;;
                        esac
                        (( k++ ))
                    done
                    [[ -n "$word" ]] && opts+=("$word")
                    (( i++ ))
                    ;;
                *) break ;;
            esac
        done
        if (( i > $# )); then
            command cl "$@"
            return
        fi
        word=$argv[i]
        kind=$(whence -w -- "$word" 2> /dev/null)
        case "${kind##*: }" in
            alias | function | builtin | reserved) ;;
            *)
                command cl "$@"
                return
                ;;
        esac
        line="${(j: :)${(@q)argv[i,-1]}}"
        tmp=$(mktemp "${TMPDIR:-/tmp}/cl-shell.XXXXXX") || return 125
        {
            if (( errs )); then
                eval "$line" > "$tmp" 2>&1
            else
                eval "$line" > "$tmp"
            fi
            st=$?
            command cl --status "$st" --line "$line" "${opts[@]}" < "$tmp"
            st=$?
        } always {
            rm -f -- "$tmp"
        }
        return "$st"
    }
    if [[ -o interactive ]]; then
        __cl_copy_line() {
            [[ -n "$BUFFER" ]] || return 0
            local err
            if err=$(printf '%s' "$BUFFER" | command cl -s -q 2>&1); then
                zle -M "✓ copied the command line"
            elif [[ -n "$err" ]]; then
                zle -M "$err"
            fi
        }
        zle -N __cl_copy_line
        bindkey '^X^W' __cl_copy_line
    fi
fi
EOS
            ;;
        *) cl_usage_error "--shell-init takes bash or zsh" ;;
    esac
}

# ---------------------------------------------------------------------------
# The help
# ---------------------------------------------------------------------------

cl_help() {
    local B="" D="" C="" R=""
    if cl_colour_out; then
        B=$'\033[1m'
        D=$'\033[2m'
        C=$'\033[36m'
        R=$'\033[0m'
    fi
    cl_h_head() { printf '\n%s%s%s\n' "$B" "$1" "$R"; }
    cl_h_use()  { printf '  %s%-37s%s  %s\n' "$C" "$1" "$R" "$2"; }
    cl_h_opt()  { printf '  %s%-22s%s  %s\n' "$C" "$1" "$R" "$2"; }
    cl_h_cont() { printf '                          %s\n' "$1"; }
    cl_h_st()   { printf '  %s%-12s%s  %s\n' "$B" "$1" "$R" "$2"; }
    cl_h_env()  { printf '  %s%-12s%s  %s\n' "$C" "$1" "$R" "$2"; }
    cl_h_ex()   { printf '  %s%-43s%s  %s%s%s\n' "$C" "$1" "$R" "$D" "$2" "$R"; }

    printf '%scl %s%s — run a command and put its output on the clipboard when it succeeds.\n' \
        "$B" "$CL_VERSION" "$R"

    cl_h_head "Usage:"
    cl_h_use "cl [OPTIONS] COMMAND [ARGUMENTS...]" "run COMMAND; copy if it succeeds"
    cl_h_use "COMMAND | cl [OPTIONS]" "copy what comes through the pipe"
    cl_h_use "cl -f FILE..." "put files (or one picture) on clipboard"
    cl_h_use "cl -o" "print what the clipboard holds"
    cl_h_use "cl --clear" "empty the clipboard"

    printf '\nThe output appears as usual while it is copied; the final newlines and the\n'
    printf 'colour codes are left out of the copy, and one line on the terminal says what\n'
    printf 'was copied. A command that fails copies nothing: the clipboard keeps what it\n'
    printf 'had. Options of cl come before the command; "--" ends them.\n'

    cl_h_head "Capture and output:"
    cl_h_opt "-s, --silent" "do not show output; confirmation shows its start"
    cl_h_opt "-q, --quiet" "no confirmation line"
    cl_h_opt "-a, --always" "copy even when the command fails (its status is kept)"
    cl_h_opt "-e, --stderr" "copy the error stream too, in the order it came"
    cl_h_opt "-r, --raw" "copy raw bytes, keeping colour codes and final newline"
    cl_h_opt "-p, --primary" "use the primary selection (middle click) instead"

    cl_h_head "Shaping text:"
    cl_h_opt "-c, --command" 'put the command line before the output: "$ cmd"'
    cl_h_opt "-m, --markdown" "wrap the copy in a Markdown code block"
    cl_h_opt "-Q, --quote" "quote every line for the shell (paths with spaces)"
    cl_h_opt "-j, --join SEP" "join the lines with SEP, for example: cl -j ' ' ls"

    cl_h_head "Files and secrets:"
    cl_h_opt "-f, --file FILE..." "put files on the clipboard (Ctrl+V attaches them);"
    cl_h_cont "one picture named alone goes as the picture"
    cl_h_opt "-S, --secret" "a secret: never shown, kept out of CopyQ history,"
    cl_h_cont "cleared after 45 s if the clipboard still holds it"
    cl_h_opt "    --clear-after SEC" "clear the clipboard after SEC seconds"

    cl_h_head "Clipboard actions:"
    cl_h_opt "-o, --paste" "print the clipboard (a picture only into a file)"
    cl_h_opt "    --clear" "empty the clipboard"

    cl_h_head "Routes, shell and help:"
    cl_h_opt "    --via ROUTE" "wayland, copyq, x11, macos, tmux or terminal"
    cl_h_opt "    --doctor" "say which way a copy would go here; nothing changes"
    cl_h_opt "    --completion SHELL" "print the completion for bash or zsh"
    cl_h_opt "    --shell-init SHELL" "print shell additions for bash or zsh: aliases and"
    cl_h_cont "functions after cl, and Ctrl+X Ctrl+W copies the line"
    cl_h_opt "    --status N" "with a pipe: the status of the command that wrote it"
    cl_h_opt "    --line TEXT" "with a pipe: its command line, for -c and messages"
    cl_h_opt "-h, --help" "this help"
    cl_h_opt "-V, --version" "the version"

    cl_h_head "Where the copy goes:"
    printf '  In a Wayland session through wl-copy, else CopyQ, else xclip or xsel;\n'
    printf '  on macOS through pbcopy. In an SSH session, or with no desktop at all,\n'
    printf '  the terminal takes it (OSC 52, text up to 768 KB) and puts it on the\n'
    printf '  clipboard of the machine where its window is: Herdr, Ghostty, kitty,\n'
    printf '  WezTerm and foot accept it, iTerm2 once allowed in its settings, and\n'
    printf '  tmux passes it on.\n'

    cl_h_head "Exit status:"
    cl_h_st "0" "the command succeeded and its output was copied"
    cl_h_st "command's" "the command failed (copied only with -a)"
    cl_h_st "1" "the command printed nothing, or the clipboard is empty"
    cl_h_st "125" "cl failed (option, no clipboard, missing file, > 768 KB)"
    cl_h_st "126, 127" "the command cannot run or does not exist"
    cl_h_st "130" "stopped by Ctrl+C, nothing copied"

    cl_h_head "Environment:"
    cl_h_env "CL_VIA" "force a route, as --via does"
    cl_h_env "CL_TIMEOUT" "seconds a clipboard program may take (default: 5)"
    cl_h_env "CL_TTY" "where the OSC 52 sequence goes instead of /dev/tty"
    cl_h_env "NO_COLOR" "disable terminal colours"

    cl_h_head "Examples:"
    cl_h_ex "cl realpath notes.txt" "the full path, ready for Ctrl+V"
    cl_h_ex "cl git rev-parse HEAD" "the commit, without its newline"
    cl_h_ex "cl -cm julia --version" "command and output, as Markdown"
    cl_h_ex 'cl -Q realpath "My Papers"/*' "quoted paths, safe in a shell"
    cl_h_ex "cl !!" "the previous command, run again"
    cl_h_ex "ls *.pdf | cl -j ', '" "the names, on one line"
    cl_h_ex "cl -f paper.pdf" "the file itself, to attach"
    cl_h_ex "cl pdftoppm -png -r 150 -f 3 -l 3 paper.pdf" "page 3 as a picture"
    cl_h_ex "cl -S cat ~/.config/service/token" "a secret, for 45 s"
}

cl_short_usage() {
    if cl_colour; then
        printf '\033[1mUsage:\033[0m \033[36mcl [OPTIONS] COMMAND [ARGUMENTS...]\033[0m   \033[2m(cl --help for more)\033[0m\n'
        printf '       \033[36mCOMMAND | cl [OPTIONS]\033[0m\n'
    else
        cat << 'EOS'
Usage: cl [OPTIONS] COMMAND [ARGUMENTS...]   (cl --help for more)
       COMMAND | cl [OPTIONS]
EOS
    fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

cl_need_arg() {
    [ "$1" -ge 2 ] || cl_usage_error "$2 needs $3"
}

cl_positive_seconds() {
    case "$2" in
        '' | *[!0-9]*) cl_usage_error "$1 needs a whole number of seconds, not '$2'" ;;
    esac
    [ "$2" -ge 1 ] || cl_usage_error "$1 needs at least 1 second, not '$2'"
}

cl_exit_status() {
    case "$2" in
        '' | *[!0-9]*) cl_usage_error "$1 needs an exit status (0 to 255), not '$2'" ;;
    esac
    [ "$2" -le 255 ] || cl_usage_error "$1 needs an exit status (0 to 255), not '$2'"
}

cl_main() {
    local first rest
    while [ $# -gt 0 ]; do
        case "$1" in
            --)
                shift
                break
                ;;
            -s | --silent) OPT_SILENT=1 ;;
            -q | --quiet) OPT_QUIET=1 ;;
            -a | --always) OPT_ALWAYS=1 ;;
            -e | --stderr) OPT_STDERR=1 ;;
            -r | --raw) OPT_RAW=1 ;;
            -p | --primary) OPT_PRIMARY=1 ;;
            -c | --command) OPT_CMDLINE=1 ;;
            -m | --markdown) OPT_MARKDOWN=1 ;;
            -Q | --quote) OPT_QUOTE=1 ;;
            -S | --secret) OPT_SECRET=1 ;;
            -j | --join)
                cl_need_arg $# "$1" "a separator, for example: -j ' '"
                OPT_JOIN=$2
                JOIN_SET=1
                shift
                ;;
            --join=*)
                OPT_JOIN=${1#--join=}
                JOIN_SET=1
                ;;
            -j?*)
                OPT_JOIN=${1#-j}
                JOIN_SET=1
                ;;
            --clear-after)
                cl_need_arg $# "$1" "a number of seconds"
                cl_positive_seconds "$1" "$2"
                CLEAR_AFTER=$2
                shift
                ;;
            --clear-after=*)
                CLEAR_AFTER=${1#--clear-after=}
                cl_positive_seconds --clear-after "$CLEAR_AFTER"
                ;;
            --via)
                cl_need_arg $# "$1" "a route: wayland, copyq, x11, macos, tmux or terminal"
                OPT_VIA=$2
                VIA_SOURCE="--via"
                shift
                ;;
            --via=*)
                OPT_VIA=${1#--via=}
                VIA_SOURCE="--via"
                ;;
            --status)
                cl_need_arg $# "$1" "the status of the command"
                cl_exit_status "$1" "$2"
                GIVEN_STATUS=$2
                shift
                ;;
            --status=*)
                GIVEN_STATUS=${1#--status=}
                cl_exit_status --status "$GIVEN_STATUS"
                ;;
            --line)
                cl_need_arg $# "$1" "the command line"
                GIVEN_LINE=$2
                shift
                ;;
            --line=*) GIVEN_LINE=${1#--line=} ;;
            -f | --file)
                MODE=files
                shift
                break
                ;;
            -o | --paste) MODE="paste" ;;
            --clear) MODE=clear ;;
            --doctor) MODE=doctor ;;
            --completion)
                cl_need_arg $# "$1" "a shell: bash or zsh"
                MODE=completion
                SHELL_ARG=$2
                shift
                ;;
            --completion=*)
                MODE=completion
                SHELL_ARG=${1#--completion=}
                ;;
            --shell-init)
                cl_need_arg $# "$1" "a shell: bash or zsh"
                MODE=shellinit
                SHELL_ARG=$2
                shift
                ;;
            --shell-init=*)
                MODE=shellinit
                SHELL_ARG=${1#--shell-init=}
                ;;
            -h | --help) MODE=help ;;
            -V | --version) MODE=version ;;
            --*) cl_usage_error "unknown option $1" ;;
            -?)
                cl_usage_error "unknown option $1"
                ;;
            -?*)
                # A cluster of short options: -sq, -cm, -aej' '.
                first=${1:1:1}
                rest=${1:2}
                shift
                set -- "-$first" "-$rest" "$@"
                continue
                ;;
            *) break ;;
        esac
        shift
    done
    if [ -n "$OPT_VIA" ]; then
        cl_valid_route "$OPT_VIA" || cl_usage_error "no route named $OPT_VIA; the routes are wayland, copyq, x11, macos, tmux and terminal"
    fi
    case "$MODE" in
        help)
            cl_help
            exit 0
            ;;
        version)
            printf 'cl %s\n' "$CL_VERSION"
            exit 0
            ;;
        completion)
            [ $# -eq 0 ] || cl_usage_error "--completion takes one shell name only"
            cl_completion "$SHELL_ARG"
            exit 0
            ;;
        shellinit)
            [ $# -eq 0 ] || cl_usage_error "--shell-init takes one shell name only"
            cl_shell_init "$SHELL_ARG"
            exit 0
            ;;
        doctor)
            [ $# -eq 0 ] || cl_usage_error "--doctor takes no arguments"
            cl_doctor
            exit 0
            ;;
        paste)
            [ $# -eq 0 ] || cl_usage_error "-o takes no arguments (to save to a file, write: cl -o > file)"
            cl_paste
            ;;
        clear)
            [ $# -eq 0 ] || cl_usage_error "--clear takes no arguments"
            cl_clear
            ;;
        files) cl_files "$@" ;;
    esac
    if [ $# -gt 0 ]; then
        [ -z "$GIVEN_STATUS" ] || cl_usage_error "--status goes with a pipe, not with a command"
        cl_run "$@"
    elif [ ! -t 0 ]; then
        cl_pipe
    else
        cl_short_usage >&2
        exit "$EX_CL"
    fi
}

cl_main "$@"
