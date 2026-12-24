#!/usr/bin/env bash
#
# zypper_auto_remove.sh: remove orphaned (unneeded) packages on openSUSE.
#
# Rough equivalent of "apt autoremove" for zypper. It asks zypper which
# installed packages nothing else requires, filters that list, asks zypper
# what removing it would really take out, checks that too, shows it, and
# hands the exact package editions to "zypper remove".
#
# See README.md for caveats. Short version: read the list before confirming.

set -euo pipefail
shopt -s inherit_errexit

PROGNAME=${0##*/}
# Date of the newest CHANGELOG.md entry. There are no releases to number.
VERSION=2026.12.23

NAME_RE='^[A-Za-z0-9][A-Za-z0-9._+-]*$'
EDITION_RE='^[A-Za-z0-9._+~^:-]+$'
ARCH_RE='^[A-Za-z0-9_]+$'

# One package per line, in the same shape as the keys of PROTECTED.
RPM_QF='%{NAME}\t%{VERSION}-%{RELEASE}\t%{ARCH}\n'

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

# Name globs for packages that can leave the machine unbootable, offline or
# without a package manager if removed. These get a warning, or are kept
# with -s.
SENSITIVE=(
    'kernel' 'kernel-*' '*-kmp-*' 'dracut' 'dracut-*'
    'grub2' 'grub2-*' 'shim' 'mokutil' 'efibootmgr'
    'sdbootutil' 'sdbootutil-*' 'systemd-boot'
    'systemd' 'udev' 'glibc' 'glibc-*'
    'cryptsetup' 'lvm2' 'mdadm' 'selinux-policy' 'selinux-policy-*'
    'zypper' 'libzypp' 'rpm' 'rpm-*'
    'ucode-*' '*-firmware' '*-firmware-*' '*nvidia*'
    'btrfsprogs' 'snapper' 'snapper-*'
    'NetworkManager' 'NetworkManager-*' 'wicked' 'wicked-*'
    'systemd-network*' 'openssh-server'
    'sudo' 'polkit' 'patterns-*' '*-release' '*-release-*'
)

TMP_ERR=''
CAN_PLAN=0
USE_CLEAN_DEPS=1
KEEP_REASON=''

# What to exit with once the last pass is done.
FAILED=0
REBOOT_NEEDED=0
RESTART_NEEDED=0
REMOVED_TOTAL=0

# Keys are "name<TAB>version-release<TAB>arch" for the running kernel.
declare -A PROTECTED=()

# Filled by collect_packages on each pass: what zypper calls unneeded.
PKG_NAMES=()
PKG_SPECS=()
PKG_SHOW=()
declare -A LISTED=()

# Filled by plan_removal on each pass: everything zypper would remove.
# Same shape as the keys of PROTECTED.
PLAN=()

# Filled by check_plan on each pass.
EXTRA_SHOW=()
BLOCKED=()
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
  -n, --dry-run          Show what would be removed and exit. Works without
                         root, but only root sees the dependencies that
                         would go too.
  -l, --list             Print the names zypper calls unneeded, one per line,
                         and exit. Does not need root. Notes go to stderr.
  -y, --yes              Do not prompt; passes --non-interactive to zypper.
  -k, --keep-deps        Do not pass --clean-deps to zypper remove.
  -r, --repeat           Repeat until no unneeded packages remain
                         (max $REPEAT_LIMIT passes).
  -x, --exclude PATTERN  Never remove packages whose name matches PATTERN,
                         a shell glob such as 'python3*'. Repeatable.
  -s, --skip-sensitive   Keep boot, kernel, driver, network and
                         package-manager packages instead of only warning.
  -m, --max N            Refuse to remove more than N packages in one pass,
                         dependencies included (default $DEFAULT_MAX, 0 means no limit).
  -h, --help             Show this help and exit.
  -V, --version          Show version and exit.

Packages that belong to the running kernel are always kept.

Exit status:
  0    Success, or nothing to do.
  1    Usage error, missing command, refused by a check, answered no at
       zypper's prompt, or zypper failure.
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
                # No package name starts with a dash, so this is a forgotten
                # pattern that swallowed the next option, maybe --dry-run.
                case $OPTARG in
                    ''|-*) die "--exclude needs a package name pattern, got '$OPTARG'" ;;
                esac
                EXCLUDES+=("$OPTARG")
                ;;
            m)
                case $OPTARG in
                    # Ten digits and up could overflow and end up as "no limit".
                    ''|*[!0-9]*|??????????*) die "--max needs a whole number under a billion, got '$OPTARG'" ;;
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

    for cmd in zypper rpm awk sed sort id uname mktemp rm cat; do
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

    rel=$(uname -r)
    for dir in "/usr/lib/modules/$rel" "/lib/modules/$rel"; do
        if [ ! -d "$dir" ]; then
            continue
        fi
        if owners=$(LC_ALL=C rpm -qf --qf "$RPM_QF" -- "$dir" 2>/dev/null); then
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
    # fail loudly if there is neither a header nor zypper's "nothing found"
    # message, since that means the output format changed and guessing would
    # be dangerous. A "|" in a repository's name adds columns to its rows,
    # so columns after Repository are counted from the right.
    parsed=$(printf '%s\n' "$raw" | LC_ALL=C awk -F'|' '
        function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
        function col(c) { return trim($(c > rc ? c + NF - ncols : c)) }
        /^No packages found/ { none = 1 }
        !hdr {
            sc = rc = nc = vc = ac = 0
            for (i = 1; i <= NF; i++) {
                f = trim($i)
                if (f == "S") sc = i
                else if (f == "Repository") rc = i
                else if (f == "Name") nc = i
                else if (f == "Version") vc = i
                else if (f == "Arch") ac = i
            }
            if (sc && nc && vc && ac) { hdr = 1; ncols = NF }
            next
        }
        NF == ncols || (rc && NF > ncols) {
            printf "%s\t%s\t%s\t%s\n", col(sc), col(nc), col(vc), col(ac)
        }
        END { if (!hdr && !none) exit 3 }
    ') || die "could not find the S, Name, Version and Arch columns in zypper's output; its format may have changed"

    if [ -z "$parsed" ]; then
        return 0
    fi
    printf '%s\n' "$parsed" | LC_ALL=C sort -u
}

# matches_any NAME PATTERN...
matches_any() {
    local name=$1 pat
    shift
    for pat in "$@"; do
        # Unquoted on purpose: the right side is a glob pattern.
        # shellcheck disable=SC2053
        if [[ $name == $pat ]]; then
            return 0
        fi
    done
    return 1
}

# must_keep NAME KEY: true if this package may not be removed, with the
# reason in KEEP_REASON.
must_keep() {
    KEEP_REASON=''
    if [ -n "${PROTECTED[$2]:-}" ]; then
        KEEP_REASON='it belongs to the running kernel'
    elif matches_any "$1" "${EXCLUDES[@]}"; then
        KEEP_REASON='matched --exclude'
    elif [ "$SKIP_SENSITIVE" -eq 1 ] && matches_any "$1" "${SENSITIVE[@]}"; then
        KEEP_REASON='sensitive package and --skip-sensitive is set'
    fi
    [ -n "$KEEP_REASON" ]
}

collect_packages() {
    local listing state name version arch key line

    PKG_NAMES=()
    PKG_SPECS=()
    PKG_SHOW=()
    LISTED=()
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
        if must_keep "$name" "$key"; then
            warn "keeping $name $version: $KEEP_REASON"
            continue
        fi
        if matches_any "$name" "${SENSITIVE[@]}"; then
            SENSITIVE_HITS+=("$name $version")
        fi

        printf -v line '%-40s %-30s %s' "$name" "$version" "$arch"
        LISTED["$key"]=1
        PKG_NAMES+=("$name")
        # Exact name, arch and edition, so a multiversion package such as
        # a kernel only loses the one version zypper flagged.
        PKG_SPECS+=("$name.$arch=$version")
        PKG_SHOW+=("$line")
    done <<<"$listing"
}

# The text inside zypper's XML messages, for showing its errors.
xml_text() {
    LC_ALL=C sed -e 's/<[^>]*>//g' -e "s/&apos;/'/g" -e 's/&quot;/"/g' \
        -e 's/&lt;/</g' -e 's/&gt;/>/g' -e 's/&amp;/\&/g' -e '/^[[:space:]]*$/d'
}

# Ask zypper what "remove" would really take out, and put that in PLAN.
# "packages --unneeded" only lists the top of each chain of orphans, so the
# list alone does not show what --clean-deps drags in below it.
plan_removal() {
    local raw parsed status=0
    local -a cmd=(zypper --no-refresh --non-interactive --xmlout remove --dry-run)

    if [ "$USE_CLEAN_DEPS" -eq 1 ]; then
        cmd+=(--clean-deps)
    fi

    raw=$(LC_ALL=C "${cmd[@]}" -- "${PKG_SPECS[@]}" 2>"$TMP_ERR") || status=$?
    case $status in
        0|102|103) ;;
        *)
            cat -- "$TMP_ERR" >&2
            printf '%s\n' "$raw" | xml_text >&2
            zypper_hint "$status"
            die "zypper exited $status while working out what would be removed. Nothing was removed"
            ;;
    esac

    parsed=$(printf '%s\n' "$raw" | LC_ALL=C awk '
        function attr(key,    v) {
            if (!match($0, " " key "=\"[^\"]*\"")) return ""
            v = substr($0, RSTART, RLENGTH)
            sub(/^[^"]*"/, "", v)
            sub(/"$/, "", v)
            return v
        }
        /^<install-summary/ { seen = 1 }
        /^<to-remove>/      { on = 1; next }
        /^<\/to-remove>/    { on = 0 }
        on && /^<solvable / && attr("type") == "package" {
            v = attr("edition")
            sub(/^[^:]*:/, "", v)
            printf "%s\t%s\t%s\n", attr("name"), v, attr("arch")
        }
        END { if (!seen) exit 3 }
    ') || die "could not find the summary in zypper's XML output; its format may have changed"

    [ -n "$parsed" ] || die "zypper would not remove anything from the list. Nothing was removed"
    mapfile -t PLAN <<<"$parsed"
}

# Hold every package in PLAN to the same rules as the list.
check_plan() {
    local key name version arch line

    EXTRA_SHOW=()
    BLOCKED=()
    SENSITIVE_HITS=()

    for key in "${PLAN[@]}"; do
        IFS=$'\t' read -r name version arch <<<"$key"
        if must_keep "$name" "$key"; then
            BLOCKED+=("$name $version: $KEEP_REASON")
            continue
        fi
        if matches_any "$name" "${SENSITIVE[@]}"; then
            SENSITIVE_HITS+=("$name $version")
        fi
        if [ -z "${LISTED[$key]:-}" ]; then
            printf -v line '%-40s %-30s %s' "$name" "$version" "$arch"
            EXTRA_SHOW+=("$line")
        fi
    done
}

# Fill PLAN with something that breaks none of the rules, or stop.
make_plan() {
    USE_CLEAN_DEPS=$CLEAN_DEPS
    plan_removal
    check_plan

    if [ "${#BLOCKED[@]}" -gt 0 ] && [ "$USE_CLEAN_DEPS" -eq 1 ]; then
        warn "--clean-deps would also remove these, so it is off for this pass:"
        printf '  %s\n' "${BLOCKED[@]}" >&2
        USE_CLEAN_DEPS=0
        plan_removal
        check_plan
    fi

    if [ "${#BLOCKED[@]}" -gt 0 ]; then
        warn "removing this list would also remove:"
        printf '  %s\n' "${BLOCKED[@]}" >&2
        die "refusing. Use --exclude on the packages these depend on too"
    fi
}

# How many packages would go, as far as is known.
total_count() {
    if [ "$CAN_PLAN" -eq 1 ]; then
        printf '%d' "${#PLAN[@]}"
    else
        printf '%d' "${#PKG_SPECS[@]}"
    fi
}

show_list() {
    if [ "$MAX_PASSES" -gt 1 ] && [ "$DRY_RUN" -eq 0 ]; then
        printf '%sPass %d of %d%s\n' "$C_BOLD" "$1" "$MAX_PASSES" "$C_RESET"
    fi
    printf '%sUnneeded packages (%d):%s\n' "$C_BOLD" "${#PKG_SHOW[@]}" "$C_RESET"
    printf '  %s\n' "${PKG_SHOW[@]}"

    if [ "$CAN_PLAN" -eq 1 ] && [ "${#EXTRA_SHOW[@]}" -gt 0 ]; then
        printf '\n%sRemoved along with them (%d):%s\n' "$C_BOLD" "${#EXTRA_SHOW[@]}" "$C_RESET"
        printf '  %s\n' "${EXTRA_SHOW[@]}"
        printf '\nTotal: %d packages.\n' "${#PLAN[@]}"
    elif [ "$CAN_PLAN" -eq 0 ]; then
        printf '\n%sNote:%s zypper only lists the top of each chain of orphans. Run this as root\n' \
            "$C_WARN" "$C_RESET"
        printf 'to see the dependencies that would go with them.\n'
    fi

    if [ "${#SENSITIVE_HITS[@]}" -gt 0 ]; then
        printf '\n%sWarning:%s these can affect booting, drivers, networking or package management.\n' \
            "$C_WARN" "$C_RESET"
        printf 'Check them before confirming, or rerun with --skip-sensitive:\n'
        printf '  %s\n' "${SENSITIVE_HITS[@]}"
    fi
    printf '\n'
}

check_max() {
    local total
    total=$(total_count)

    if [ "$MAX_PKGS" -eq 0 ] || [ "$total" -le "$MAX_PKGS" ]; then
        return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        printf '%sNote:%s %d packages is over the --max limit of %d; a real run would refuse.\n' \
            "$C_WARN" "$C_RESET" "$total" "$MAX_PKGS"
        return 0
    fi
    warn "$total packages is over the --max limit of $MAX_PKGS, refusing."
    die "read the list. If it is right, rerun with -m $total (or -m 0 for no limit)"
}

snapshot_note() {
    if ! command -v snapper >/dev/null 2>&1; then
        return 0
    fi
    if rpm -q --quiet snapper-zypp-plugin && [ -e /etc/snapper/configs/root ]; then
        printf 'snapper-zypp-plugin is installed, so snapper should take pre and post snapshots.\n\n'
    else
        printf '%sNote:%s snapper is installed, but without snapper-zypp-plugin and a "root" config no automatic snapshot will be taken.\n\n' \
            "$C_WARN" "$C_RESET"
    fi
}

# Prints how many packages in PLAN are gone. Asks rpm, since zypper's exit
# code does not say.
count_removed() {
    local rows key gone=0
    local -A installed=()

    rows=$(LC_ALL=C rpm -qa --qf "$RPM_QF") || return 1
    while IFS= read -r key; do
        if [ -n "$key" ]; then
            installed["$key"]=1
        fi
    done <<<"$rows"

    for key in "${PLAN[@]}"; do
        if [ -z "${installed[$key]:-}" ]; then
            gone=$((gone + 1))
        fi
    done
    printf '%d' "$gone"
}

# Runs the removal that was planned. Returns 1 if there is no point in
# another pass.
remove_packages() {
    local -a cmd=(zypper)
    local rc=0 removed

    if [ "$ASSUME_YES" -eq 1 ]; then
        cmd+=(--non-interactive)
    fi
    cmd+=(--no-refresh remove)
    if [ "$USE_CLEAN_DEPS" -eq 1 ]; then
        cmd+=(--clean-deps)
    fi

    "${cmd[@]}" -- "${PKG_SPECS[@]}" || rc=$?

    # set -e is off in here, since main calls this from an if.
    removed=$(count_removed) || die "zypper exited $rc, and rpm could not say what is still installed"
    REMOVED_TOTAL=$((REMOVED_TOTAL + removed))

    case $rc in
        0)   ;;
        102) REBOOT_NEEDED=1 ;;
        103) RESTART_NEEDED=1; return 1 ;;
        107) warn "an uninstall script failed (zypper exit 107). The packages are gone; the script's output is above and in /var/log/zypp/history" ;;
        4)
            FAILED=1
            if [ "$removed" -eq 0 ]; then
                warn "nothing was removed (zypper exit 4, which is also what it returns when you answer no)"
            else
                warn "zypper remove exited 4 after removing $removed of ${#PLAN[@]} packages"
            fi
            return 1
            ;;
        *)
            FAILED=1
            zypper_hint "$rc"
            warn "zypper remove exited $rc after removing $removed of ${#PLAN[@]} packages"
            return 1
            ;;
    esac

    if [ "$removed" -eq 0 ]; then
        warn "zypper reported success, but every package on the list is still installed; stopping"
        FAILED=1
        return 1
    fi
}

# finish LIST_EMPTY: sum up and exit.
finish() {
    if [ "$REMOVED_TOTAL" -gt 0 ]; then
        printf '\n%sRemoved %d package(s).%s\n' "$C_OK" "$REMOVED_TOTAL" "$C_RESET"
        if [ "$1" -eq 0 ] && [ "$FAILED" -eq 0 ] && [ "$RESTART_NEEDED" -eq 0 ]; then
            if [ "$MAX_PASSES" -eq 1 ]; then
                printf 'That can orphan more packages. Run this again, or use --repeat, to get those too.\n'
            else
                warn "reached the pass limit ($MAX_PASSES); run this again if orphans remain"
            fi
        fi
    fi

    if [ "$FAILED" -eq 1 ]; then
        exit 1
    fi
    if [ "$RESTART_NEEDED" -eq 1 ]; then
        printf 'zypper says it must be restarted. Run this again afterwards.\n'
        exit 3
    fi
    if [ "$REBOOT_NEEDED" -eq 1 ]; then
        printf 'zypper says a reboot is required.\n'
        exit 2
    fi
}

main() {
    local pass=1 list_empty=0

    parse_args "$@"
    check_commands
    setup_colors

    # zypper only plans a removal for root, on a root filesystem it can write.
    if [ "$(id -u)" -eq 0 ] && [ -w / ]; then
        CAN_PLAN=1
    elif [ "$DRY_RUN" -eq 0 ]; then
        if [ "$(id -u)" -ne 0 ]; then
            die "must be run as root (use sudo), or pass --dry-run"
        fi
        die "the root filesystem is read-only. On transactional systems (MicroOS, Aeon, Leap Micro) use 'transactional-update pkg remove' instead"
    fi

    trap cleanup EXIT
    TMP_ERR=$(mktemp "${TMPDIR:-/tmp}/zypper_auto_remove.XXXXXX")

    load_running_kernel

    while [ "$pass" -le "$MAX_PASSES" ]; do
        collect_packages

        if [ "${#PKG_SPECS[@]}" -eq 0 ]; then
            list_empty=1
            if [ "$LIST_ONLY" -eq 0 ]; then
                printf 'No unneeded packages to remove.\n'
            fi
            break
        fi

        if [ "$LIST_ONLY" -eq 1 ]; then
            printf '%s\n' "${PKG_NAMES[@]}"
            return 0
        fi

        if [ "$CAN_PLAN" -eq 1 ]; then
            make_plan
        fi
        show_list "$pass"
        check_max

        if [ "$DRY_RUN" -eq 1 ]; then
            printf 'Dry run: nothing was removed.\n'
            return 0
        fi

        if [ "$pass" -eq 1 ]; then
            snapshot_note
        fi
        if ! remove_packages; then
            break
        fi
        pass=$((pass + 1))
    done

    finish "$list_empty"
}

main "$@"
