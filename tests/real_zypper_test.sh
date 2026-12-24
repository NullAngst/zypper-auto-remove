#!/usr/bin/env bash
#
# Runs the script against the real zypper: builds small empty packages that
# depend on each other, installs them, and checks which ones are left.
#
# THIS INSTALLS AND REMOVES PACKAGES ON THE SYSTEM IT RUNS ON. It is meant for
# a throwaway container, as root, and refuses to start without
# DISPOSABLE_SYSTEM=1. maintenance.md has the podman line for it.
#
# Needs rpmbuild (package rpm-build).

set -euo pipefail
unset CDPATH

if [ "${DISPOSABLE_SYSTEM:-0}" != 1 ]; then
    printf 'This installs and removes packages. Run it in a throwaway container with DISPOSABLE_SYSTEM=1.\n' >&2
    exit 1
fi

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
script="$here/../zypper_auto_remove.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/real_zypper_test.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir -p -- "$work/bin" "$work/rpms"

# build NAME VERSION [TAG] [SECTIONS] [FILES]: a small package. TAG is one
# more header line, SECTIONS whole spec sections, FILES the file list.
build() {
    local name=$1 version=$2
    {
        printf 'Name: %s\nVersion: %s\nRelease: 1\nSummary: test\nLicense: MIT\nBuildArch: noarch\n' "$name" "$version"
        printf '%s\n' "${3:-}"
        printf '%%description\ntest\n'
        printf '%b\n' "${4:-}"
        printf '%%files\n%s\n' "${5:-}"
    } >"$work/$name.spec"
    if ! rpmbuild -bb --define "_topdir $work/build" --define "_rpmdir $work/rpms" "$work/$name.spec" >"$work/log" 2>&1; then
        cat -- "$work/log" >&2
        exit 1
    fi
}

# zar-top needs zar-mid, which needs zar-low. zypper only lists zar-top.
build zar-top 1.0 'Requires: zar-mid'
build zar-mid 1.0 'Requires: zar-low'
build zar-low 1.0
build zar-solo 1.0
build zar-driver 1.0 'Requires: zar-firmware'
build zar-firmware 1.0
build zar-ring-a 1.0 'Requires: zar-ring-b'
build zar-ring-b 1.0 'Requires: zar-ring-a'
build zar-badscript 1.0 '' '%postun\nexit 1'
# Two kernels installed side by side, each owning its module folder.
kernel() {
    build zar-kernel "$1" 'Provides: multiversion(kernel)' \
        "%install\nmkdir -p %{buildroot}/usr/lib/modules/$1-zar" "%dir /usr/lib/modules/$1-zar"
}
kernel 1.0
kernel 2.0

cat >"$work/bin/uname" <<'EOF'
#!/bin/sh
printf '%s\n' "$FAKE_KERNEL"
EOF
chmod 755 -- "$work/bin/uname"
export PATH="$work/bin:$PATH"
export FAKE_KERNEL=2.0-zar

mine() { rpm -qa --qf '%{NAME}-%{VERSION}\n' 'zar-*' | LC_ALL=C sort; }

# setup NAME...: have exactly these test packages installed, all of them
# marked as pulled in by something else.
auto=/var/lib/zypp/AutoInstalled
setup() {
    local name
    local -a files=() old=()
    mapfile -t old < <(rpm -qa 'zar-*')
    if [ "${#old[@]}" -gt 0 ]; then
        rpm -e --nodeps --noscripts "${old[@]}"
    fi
    for name in "$@"; do
        files+=("$work/rpms/noarch/$name"-[0-9]*.rpm)
        if ! grep -qx "$name" "$auto" 2>/dev/null; then
            printf '%s\n' "$name" >>"$auto"
        fi
    done
    if [ "${#files[@]}" -gt 0 ]; then
        rpm -i --nodeps "${files[@]}" 2>/dev/null
    fi
}
mkdir -p /var/lib/zypp

# The container may have orphans of its own. Leave those alone.
setup
keep=()
while IFS= read -r name; do
    [ -z "$name" ] || keep+=(-x "$name")
done < <(bash "$script" -l 2>/dev/null)

run() {
    rc=0
    out=$(bash "$script" "${keep[@]}" "$@" 2>&1 </dev/null) || rc=$?
}

pass=0
failed=0

# expect DESC EXIT_CODE PATTERN LEFT...: checks the last run's exit code,
# that its output has PATTERN (a glob) in it, and which packages are left.
expect() {
    local desc=$1 want_rc=$2 pattern=$3 left want
    shift 3
    left=$(mine)
    want=$(printf '%s\n' "$@")
    if [ "$rc" -eq "$want_rc" ] && [[ $out == *$pattern* ]] && [ "$left" = "$want" ]; then
        pass=$((pass + 1))
        printf 'ok    %s\n' "$desc"
    else
        failed=$((failed + 1))
        printf 'FAIL  %s\n      wanted exit %s, "%s" and [%s] left\n      got exit %s, [%s] left and:\n%s\n' \
            "$desc" "$want_rc" "$pattern" "${want//$'\n'/ }" "$rc" "${left//$'\n'/ }" "$out" >&2
    fi
}

chain=(zar-low zar-mid zar-solo zar-top)
chain_left=(zar-low-1.0 zar-mid-1.0 zar-solo-1.0 zar-top-1.0)

setup "${chain[@]}"; run -n
expect 'a dry run shows the dependencies too' 0 'Removed along with them (2)*zar-low*zar-mid*Total: 4' "${chain_left[@]}"
run -y -m 3
expect '--max counts the dependencies' 1 '4 packages is over the --max limit' "${chain_left[@]}"
run -y
expect 'removes the whole chain' 0 'Removed 4 package(s)' ''

setup "${chain[@]}"; run -y -x zar-low
expect '--exclude holds for a dependency' 0 'zar-low 1.0-1: matched --exclude' zar-low-1.0 zar-mid-1.0
setup "${chain[@]}"; run -y -r -x zar-low
expect '--exclude holds with --repeat' 0 'Removed 3 package(s)' zar-low-1.0
setup "${chain[@]}"; run -y -k
expect '--keep-deps removes only the list' 0 'Removed 2 package(s)' zar-low-1.0 zar-mid-1.0

setup zar-driver zar-firmware; run -y -s
expect '--skip-sensitive holds for a dependency' 0 'zar-firmware 1.0-1: sensitive' zar-firmware-1.0
setup zar-driver zar-firmware; run -n
expect 'a sensitive dependency gets the warning' 0 'Warning:*zar-firmware 1.0-1' zar-driver-1.0 zar-firmware-1.0

setup zar-ring-a zar-ring-b; run -y -x zar-ring-a
expect 'refuses when a kept package needs one on the list' 1 'refusing' zar-ring-a-1.0 zar-ring-b-1.0

setup zar-kernel; run -y
expect 'removes the old kernel and keeps the running one' 0 'belongs to the running kernel' zar-kernel-2.0

setup zar-badscript; run -y
expect 'a failed uninstall script is not a failed removal' 0 'uninstall script failed' ''

setup
printf '\n%d passed, %d failed, on %s\n' "$pass" "$failed" "$(zypper --version)"
[ "$failed" -eq 0 ]
