#!/usr/bin/env bash
#
# zypper-auto-remove: remove orphaned (unneeded) packages on openSUSE.
#
# Rough equivalent of "apt autoremove" for zypper. It asks zypper which
# installed packages nothing else requires, filters that list, shows it,
# and hands the exact package editions to "zypper remove".
#
# See README.md for caveats. Short version: read the list before confirming.

set -euo pipefail
shopt -s inherit_errexit

PROGNAME=${0##*/}
VERSION=3.0.0

NAME_RE='^[A-Za-z0-9][A-Za-z0-9._+-]*$'
EDITION_RE='^[A-Za-z0-9._+~^:-]+$'
ARCH_RE='^[A-Za-z0-9_]+$'

REPEAT_LIMIT=5
DEFAULT_MAX=50

DRY_RUN=0
LIST_ONLY=0
ASSUME_YES=0
CLEAN_DEPS=1
SKIP_SENSITIVE=0
MAX_PASSES=1
MAX_PKGS=$DEFAULT_MAX
EXCLUDES=()

# Name globs for packages that can break booting, drivers or package
# management if removed. These get a warning, or are dropped with -s.
SENSITIVE=(
    'kernel' 'kernel-*' '*-kmp-*' 'dracut' 'dracut-*'
    'grub2' 'grub2-*' 'shim' 'mokutil' 'sdbootutil' 'systemd-boot'
    'systemd' 'udev' 'glibc' 'glibc-*'
    'zypper' 'libzypp' 'rpm' 'rpm-*'
    'ucode-*' '*-firmware' '*-firmware-*' '*nvidia*'
    'btrfsprogs' 'snapper' 'snapper-*'
    'NetworkManager' 'NetworkManager-*' 'wicked' 'wicked-*'
    'sudo' 'polkit' 'patterns-*' '*-release' '*-release-*'
)

TMP_ERR=''
REBOOT_NEEDED=0

# Keys are "name<TAB>version-release<TAB>arch" for the running kernel.
declare -A PROTECTED=()

# Filled by collect_packages on each pass.
PKG_NAMES=()
PKG_SPECS=()
PKG_SHOW=()
SENSITIVE_HITS=()

C_BOLD=''
C_WARN=''
C_OK=''
C_RESET=''

usage() {
    cat <<EOF
$PROGNAME $VERSION: remove unneeded (orphaned) packages on openSUSE.

Usage: $PROGNAME [options]

Options:
  -n, --dry-run          Show what would be removed and exit. Does not need root.
  -l, --list             Print package names only, one per line, and exit.
                         Does not need root. Notes go to stderr.
  -y, --yes              Do not prompt; passes --non-interactive to zypper.
  -k, --keep-deps        Do not pass --clean-deps to zypper remove.
  -r, --repeat           Repeat until no unneeded packages remain
                         (max $REPEAT_LIMIT passes).
  -x, --exclude PATTERN  Never remove packages whose name matches PATTERN,
                         a shell glob such as 'python3*'. Repeatable.
  -s, --skip-sensitive   Drop boot, kernel, driver and package-manager
                         packages from the list instead of only warning.
  -m, --max N            Refuse to remove more than N packages in one pass
                         (default $DEFAULT_MAX, 0 means no limit).
  -h, --help             Show this help and exit.
  -V, --version          Show version and exit.

Packages that belong to the running kernel are always kept.

Exit status:
  0    Success, or nothing to do.
  1    Usage error, missing command, refused by --max, or zypper failure.
  2    Removal succeeded but a reboot is required (zypper exit 102).
  3    Removal succeeded but zypper must be restarted (zypper exit 103).
EOF
}

die() {
    printf '%s: %s\n' "$PROGNAME" "$*" >&2
    exit 1
}

warn() {
    printf '%s: %s\n' "$PROGNAME" "$*" >&2
}

cleanup() {
    if [ -n "$TMP_ERR" ]; then
        rm -f -- "$TMP_ERR"
    fi
}

setup_colors() {
    if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
        C_BOLD=$'\033[1m'
        C_WARN=$'\033[33m'
        C_OK=$'\033[32m'
        C_RESET=$'\033[0m'
    fi
}

parse_args() {
    local -a args=()
    local arg opt literal=0

    # getopts has no long options, so translate them to short ones first.
    for arg in "$@"; do
        if [ "$literal" -eq 1 ]; then
            args+=("$arg")
            continue
        fi
        case $arg in
            --)               literal=1; args+=(--) ;;
            --dry-run)        args+=(-n) ;;
            --list)           args+=(-l) ;;
            --yes)            args+=(-y) ;;
            --keep-deps)      args+=(-k) ;;
            --repeat)         args+=(-r) ;;
            --skip-sensitive) args+=(-s) ;;
            --exclude)        args+=(-x) ;;
            --exclude=*)      args+=(-x "${arg#*=}") ;;
            --max)            args+=(-m) ;;
            --max=*)          args+=(-m "${arg#*=}") ;;
            --help)           args+=(-h) ;;
            --version)        args+=(-V) ;;
            --*)              die "unknown option '$arg' (try --help)" ;;
            *)                args+=("$arg") ;;
        esac
    done
    set -- "${args[@]}"

    OPTIND=1
    while getopts ':nlykrsx:m:hV' opt; do
        case $opt in
            n) DRY_RUN=1 ;;
            l) LIST_ONLY=1 ;;
            y) ASSUME_YES=1 ;;
            k) CLEAN_DEPS=0 ;;
            r) MAX_PASSES=$REPEAT_LIMIT ;;
            s) SKIP_SENSITIVE=1 ;;
            x)
                [ -n "$OPTARG" ] || die "--exclude needs a non-empty pattern"
                EXCLUDES+=("$OPTARG")
                ;;
            m)
                case $OPTARG in
                    ''|*[!0-9]*) die "--max needs a whole number, got '$OPTARG'" ;;
                esac
                MAX_PKGS=$((10#$OPTARG))
                ;;
            h) usage; exit 0 ;;
            V) printf '%s %s\n' "$PROGNAME" "$VERSION"; exit 0 ;;
            :) die "option -$OPTARG needs a value (try --help)" ;;
            *) die "unknown option '-$OPTARG' (try --help)" ;;
        esac
    done
    shift $((OPTIND - 1))
    [ "$#" -eq 0 ] || die "unexpected argument '$1' (try --help)"

    if [ "$LIST_ONLY" -eq 1 ]; then
        DRY_RUN=1
    fi
}

check_commands() {
    local -a missing=()
    local cmd

    for cmd in zypper awk sort id uname mktemp rm cat; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done

    if [ "${#missing[@]}" -gt 0 ]; then
        printf '%s: missing required commands: %s\n' "$PROGNAME" "${missing[*]}" >&2
        case " ${missing[*]} " in
            *' zypper '*)
                printf '%s: this script is for openSUSE-based systems\n' "$PROGNAME" >&2
                ;;
        esac
        exit 1
    fi
}

# Extra context for zypper exit codes worth explaining. See "man zypper".
zypper_hint() {
    case $1 in
        5) warn "zypper says this needs root." ;;
        6) warn "no repositories are defined, so zypper cannot resolve dependencies." ;;
        7) warn "zypper is locked by another process (YaST, PackageKit, or another zypper). Close it and try again." ;;
        8) warn "an error happened while zypper was removing packages. Check /var/log/zypper.log." ;;
    esac
}

# Mark every package that owns the running kernel's module directory, so
# it can never end up in the removal list.
load_running_kernel() {
    local rel dir owners line

    if ! command -v rpm >/dev/null 2>&1; then
        warn "rpm not found; cannot protect the running kernel's packages"
        return 0
    fi

    rel=$(uname -r)
    for dir in "/usr/lib/modules/$rel" "/lib/modules/$rel"; do
        if [ ! -d "$dir" ]; then
            continue
        fi
        if owners=$(LC_ALL=C rpm -qf --qf '%{NAME}\t%{VERSION}-%{RELEASE}\t%{ARCH}\n' -- "$dir" 2>/dev/null); then
            while IFS= read -r line; do
                if [ -n "$line" ]; then
                    PROTECTED["$line"]=1
                fi
            done <<<"$owners"
            return 0
        fi
    done

    warn "could not find the package that owns the running kernel ($rel); check kernel packages in the list by hand"
}

# Prints "state<TAB>name<TAB>version<TAB>arch" per unneeded package.
list_unneeded() {
    local raw parsed status=0

    raw=$(LC_ALL=C zypper --no-refresh --non-interactive packages --unneeded 2>"$TMP_ERR") || status=$?

    case $status in
        0|104) ;;
        106) warn "zypper skipped some repositories (exit 106); continuing" ;;
        *)
            cat -- "$TMP_ERR" >&2
            zypper_hint "$status"
            die "zypper exited $status while listing unneeded packages"
            ;;
    esac

    # Find the columns by their header names instead of by position, and
    # fail loudly if the header is missing, since that means the output
    # format changed and guessing would be dangerous.
    parsed=$(printf '%s\n' "$raw" | LC_ALL=C awk -F'|' '
        function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
        !hdr {
            if (NF < 4) next
            seen = 1
            sc = nc = vc = ac = 0
            for (i = 1; i <= NF; i++) {
                f = trim($i)
                if (f == "S") sc = i
                else if (f == "Name") nc = i
                else if (f == "Version") vc = i
                else if (f == "Arch") ac = i
            }
            if (sc && nc && vc && ac) { hdr = 1; ncols = NF }
            next
        }
        NF == ncols {
            n = trim($nc)
            if (n == "" || n ~ /^-+$/) next
            printf "%s\t%s\t%s\t%s\n", trim($sc), n, trim($vc), trim($ac)
        }
        END { if (seen && !hdr) exit 3 }
    ') || die "could not find the S, Name, Version and Arch columns in zypper's output; its format may have changed"

    if [ -z "$parsed" ]; then
        return 0
    fi
    printf '%s\n' "$parsed" | LC_ALL=C sort -u
}

is_sensitive() {
    local pat
    for pat in "${SENSITIVE[@]}"; do
        # Unquoted on purpose: the right side is a glob pattern.
        # shellcheck disable=SC2053
        if [[ $1 == $pat ]]; then
            return 0
        fi
    done
    return 1
}

is_excluded() {
    local pat
    for pat in "${EXCLUDES[@]}"; do
        # Unquoted on purpose: the right side is a glob pattern.
        # shellcheck disable=SC2053
        if [[ $1 == $pat ]]; then
            return 0
        fi
    done
    return 1
}

collect_packages() {
    local listing state name version arch key line

    PKG_NAMES=()
    PKG_SPECS=()
    PKG_SHOW=()
    SENSITIVE_HITS=()

    listing=$(list_unneeded)
    if [ -z "$listing" ]; then
        return 0
    fi

    while IFS=$'\t' read -r state name version arch; do
        if [ "$state" != "i" ]; then
            warn "keeping $name: state is '$state', only auto-installed ('i') packages are removed"
            continue
        fi
        if ! [[ $name =~ $NAME_RE && $version =~ $EDITION_RE && $arch =~ $ARCH_RE ]]; then
            printf '%s: skipping unparseable entry: %q %q %q\n' \
                "$PROGNAME" "$name" "$version" "$arch" >&2
            continue
        fi

        # rpm reports version-release without the epoch, zypper with it.
        key="$name"$'\t'"${version#*:}"$'\t'"$arch"
        if [ -n "${PROTECTED[$key]:-}" ]; then
            warn "keeping $name $version: it belongs to the running kernel"
            continue
        fi
        if is_excluded "$name"; then
            warn "keeping $name: matched --exclude"
            continue
        fi
        if is_sensitive "$name"; then
            if [ "$SKIP_SENSITIVE" -eq 1 ]; then
                warn "keeping $name: sensitive package and --skip-sensitive is set"
                continue
            fi
            SENSITIVE_HITS+=("$name $version")
        fi

        printf -v line '%-40s %-30s %s' "$name" "$version" "$arch"
        PKG_NAMES+=("$name")
        # Exact name, arch and edition, so a multiversion package such as
        # a kernel only loses the one version zypper flagged.
        PKG_SPECS+=("$name.$arch=$version")
        PKG_SHOW+=("$line")
    done <<<"$listing"
}

show_list() {
    if [ "$MAX_PASSES" -gt 1 ]; then
        printf '%sPass %d of %d%s\n' "$C_BOLD" "$1" "$MAX_PASSES" "$C_RESET"
    fi
    printf '%sUnneeded packages (%d):%s\n' "$C_BOLD" "${#PKG_SHOW[@]}" "$C_RESET"
    printf '  %s\n' "${PKG_SHOW[@]}"

    if [ "${#SENSITIVE_HITS[@]}" -gt 0 ]; then
        printf '\n%sWarning:%s these can affect booting, drivers or package management.\n' \
            "$C_WARN" "$C_RESET"
        printf 'Check them before confirming, or rerun with --skip-sensitive:\n'
        printf '  %s\n' "${SENSITIVE_HITS[@]}"
    fi
    printf '\n'
}

snapshot_note() {
    if ! command -v snapper >/dev/null 2>&1; then
        return 0
    fi
    if command -v rpm >/dev/null 2>&1 && rpm -q --quiet snapper-zypp-plugin; then
        printf 'snapper-zypp-plugin is installed, so snapper will take pre and post snapshots.\n'
    else
        printf '%sNote:%s snapper is installed but snapper-zypp-plugin is not, so no automatic snapshot will be taken.\n' \
            "$C_WARN" "$C_RESET"
    fi
}

remove_packages() {
    local -a cmd=(zypper)
    local rc=0

    if [ "$ASSUME_YES" -eq 1 ]; then
        cmd+=(--non-interactive)
    fi
    cmd+=(--no-refresh remove)
    if [ "$CLEAN_DEPS" -eq 1 ]; then
        cmd+=(--clean-deps)
    fi
    cmd+=(-- "$@")

    "${cmd[@]}" || rc=$?

    case $rc in
        0)   return 0 ;;
        102) REBOOT_NEEDED=1; return 0 ;;
        103)
            printf '\n%s: removal succeeded, but zypper must be restarted. Run this again afterwards.\n' "$PROGNAME"
            exit 3
            ;;
        *)
            zypper_hint "$rc"
            die "zypper remove exited $rc"
            ;;
    esac
}

main() {
    local pass=1 requested=0 prev='' current

    parse_args "$@"
    check_commands
    setup_colors

    if [ "$DRY_RUN" -eq 0 ]; then
        if [ "$(id -u)" -ne 0 ]; then
            die "must be run as root (use sudo), or pass --dry-run"
        fi
        if [ ! -w / ]; then
            die "the root filesystem is read-only. On transactional systems (MicroOS, Aeon, Leap Micro) use 'transactional-update pkg remove' instead"
        fi
    fi

    trap cleanup EXIT
    TMP_ERR=$(mktemp "${TMPDIR:-/tmp}/zypper-auto-remove.XXXXXX")

    load_running_kernel

    while [ "$pass" -le "$MAX_PASSES" ]; do
        collect_packages

        if [ "${#PKG_SPECS[@]}" -eq 0 ]; then
            if [ "$LIST_ONLY" -eq 0 ]; then
                if [ "$pass" -eq 1 ]; then
                    printf 'No unneeded packages found. Nothing to do.\n'
                else
                    printf 'No unneeded packages left.\n'
                fi
            fi
            break
        fi

        if [ "$LIST_ONLY" -eq 1 ]; then
            printf '%s\n' "${PKG_NAMES[@]}"
            return 0
        fi

        # If zypper exited 0 but removed nothing (for example the prompt
        # was answered with no), do not keep asking about the same list.
        current=$(printf '%s\n' "${PKG_SPECS[@]}")
        if [ "$pass" -gt 1 ] && [ "$current" = "$prev" ]; then
            warn "the list did not change after the last pass; stopping"
            break
        fi
        prev=$current

        show_list "$pass"

        if [ "$MAX_PKGS" -gt 0 ] && [ "${#PKG_SPECS[@]}" -gt "$MAX_PKGS" ]; then
            if [ "$DRY_RUN" -eq 1 ]; then
                printf '%sNote:%s %d packages is over the --max limit of %d; a real run would refuse.\n' \
                    "$C_WARN" "$C_RESET" "${#PKG_SPECS[@]}" "$MAX_PKGS"
            else
                warn "${#PKG_SPECS[@]} packages is over the --max limit of $MAX_PKGS, refusing."
                warn "Read the list. If it is right, rerun with -m ${#PKG_SPECS[@]} (or -m 0 for no limit)."
                exit 1
            fi
        fi

        if [ "$DRY_RUN" -eq 1 ]; then
            printf 'Dry run: nothing was removed.\n'
            return 0
        fi

        if [ "$pass" -eq 1 ]; then
            snapshot_note
        fi
        if [ "$CLEAN_DEPS" -eq 1 ]; then
            printf 'Note: --clean-deps is on, so zypper may remove more than the list above.\n'
            printf "Read zypper's own summary before confirming.\n\n"
        fi

        remove_packages "${PKG_SPECS[@]}"
        requested=$((requested + ${#PKG_SPECS[@]}))
        pass=$((pass + 1))
    done

    if [ "$requested" -gt 0 ]; then
        printf '\n%sDone.%s Asked zypper to remove %d package(s).\n' "$C_OK" "$C_RESET" "$requested"
        if [ "$MAX_PASSES" -eq 1 ]; then
            printf 'Removing orphans can orphan more packages. Run again, or use --repeat, to drain the list.\n'
        elif [ "$pass" -gt "$MAX_PASSES" ]; then
            warn "reached the pass limit ($MAX_PASSES); run again if orphans remain"
        fi
    fi

    if [ "$REBOOT_NEEDED" -eq 1 ]; then
        printf 'zypper says a reboot is required.\n'
        exit 2
    fi
}

main "$@"
