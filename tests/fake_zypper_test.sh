#!/usr/bin/env bash
#
# Tests the cases a real zypper won't produce on demand: its reboot and
# restart exit codes, a changed output format, a lock, a refused removal.
#
# zypper, rpm, id and uname are fakes that read what to say from files in a
# temp folder, so nothing is installed or removed and root isn't needed.
# tests/real_zypper_test.sh covers the rest with the real thing.
#
# Run it from anywhere: bash tests/fake_zypper_test.sh

set -euo pipefail
unset CDPATH

here=$(cd -- "$(dirname -- "$0")" && pwd -P)

work=$(mktemp -d "${TMPDIR:-/tmp}/fake_zypper_test.XXXXXX")
trap 'rm -rf -- "$work"' EXIT

export FAKE="$work/fake"
script="$work/zypper_auto_remove.sh"
mkdir -p -- "$work/bin" "$FAKE"

# A normal user can't write to /, so point that one check at a folder that
# exists while "the root filesystem" is meant to be writable.
sed "s|\[ -w / \]|[ -w \"$work/rootfs\" ]|" "$here/../zypper_auto_remove.sh" >"$script"
if ! grep -q "$work/rootfs" "$script"; then
    printf 'FAIL  could not find the read-only root check to redirect\n' >&2
    exit 1
fi

cat >"$work/bin/zypper" <<'EOF'
#!/usr/bin/env bash
case " $* " in
    *' packages '*)  cat -- "$FAKE/list"; exit "$(cat -- "$FAKE/list_rc")" ;;
    *' --dry-run '*) cat -- "$FAKE/plan"; exit "$(cat -- "$FAKE/plan_rc")" ;;
    *' remove '*)
        printf '%s\n' "$*" >>"$FAKE/calls"
        if [ -e "$FAKE/works" ]; then
            : >"$FAKE/installed"
        fi
        # The next pass finds this list instead, if there is one.
        if [ -e "$FAKE/next_list" ]; then
            mv -- "$FAKE/next_list" "$FAKE/list"
        fi
        exit "$(cat -- "$FAKE/remove_rc")"
        ;;
esac
EOF
cat >"$work/bin/rpm" <<'EOF'
#!/usr/bin/env bash
case $1 in
    -qa) [ ! -e "$FAKE/rpm_broken" ] || exit 1; cat -- "$FAKE/installed" ;;
    *)   exit 1 ;;
esac
EOF
cat >"$work/bin/id" <<'EOF'
#!/bin/sh
cat -- "$FAKE/uid"
EOF
cat >"$work/bin/uname" <<'EOF'
#!/bin/sh
printf '0.0-fake\n'
EOF
chmod 755 -- "$work"/bin/*
export PATH="$work/bin:$PATH"

pass=0
failed=0

# expect DESC EXIT_CODE PATTERN: checks the last run. PATTERN is a glob that
# must be somewhere in the output.
expect() {
    if [ "$rc" -eq "$2" ] && [[ $out == *$3* ]]; then
        pass=$((pass + 1))
        printf 'ok    %s\n' "$1"
    else
        failed=$((failed + 1))
        printf 'FAIL  %s\n      wanted exit %s and "%s", got exit %s and:\n%s\n' \
            "$1" "$2" "$3" "$rc" "$out" >&2
    fi
}

# expect_removals DESC COUNT: how often zypper was told to really remove.
expect_removals() {
    local count=0
    if [ -e "$FAKE/calls" ]; then
        count=$(grep -c '' "$FAKE/calls")
    fi
    rc=$count
    out=''
    expect "$1" "$2" ''
}

run() {
    rc=0
    out=$(bash "$script" "$@" 2>&1 </dev/null) || rc=$?
}

table() {
    printf 'Reading installed packages...\n'
    printf 'S  | Repository | Name | Version | Arch\n'
    printf -- '---+------------+------+---------+-------\n'
    printf '%s\n' "$@"
}

plan_xml() {
    printf '<?xml version="1.0"?>\n<stream>\n<install-summary packages-to-change="1">\n<to-remove>\n'
    printf '%s\n' "$@"
    printf '</to-remove>\n</install-summary>\n</stream>\n'
}

# One orphan with an epoch, which rpm leaves out of version-release.
reset() {
    rm -rf -- "$FAKE"
    mkdir -p -- "$FAKE" "$work/rootfs"
    printf '0\n' | tee "$FAKE/uid" "$FAKE/list_rc" "$FAKE/plan_rc" >"$FAKE/remove_rc"
    table 'i  | @System | foo | 1:2.0-1 | x86_64' >"$FAKE/list"
    plan_xml '<solvable type="package" name="foo" edition="1:2.0-1" arch="x86_64" summary="says name=&quot;bar&quot;"/>' >"$FAKE/plan"
    printf 'foo\t2.0-1\tx86_64\n' >"$FAKE/installed"
    : >"$FAKE/works"
}

reset; run -y
expect 'removes an orphan' 0 'Removed 1 package(s)'
expect_removals 'one removal' 1
reset; run -n
expect 'an epoch does not make a package look like an extra' 0 'Dry run'
[[ $out != *'Removed along'* ]] || { rc=99; expect 'no extras' 0 ''; }

reset; printf '102\n' >"$FAKE/remove_rc"; run -y
expect 'zypper 102 exits 2' 2 'reboot is required'
reset; printf '103\n' >"$FAKE/remove_rc"; run -y -r
expect 'zypper 103 exits 3' 3 'must be restarted'
expect_removals 'zypper 103 ends --repeat' 1
reset; printf '102\n' >"$FAKE/remove_rc"
printf 'No packages found.\n' >"$FAKE/next_list"; run -y -r
expect 'zypper 102 does not end --repeat' 2 'No unneeded packages to remove'

reset; printf '8\n' >"$FAKE/remove_rc"; rm -- "$FAKE/works"; run -y
expect 'a failed removal exits 1 and says how far it got' 1 'exited 8 after removing 0 of 1'
reset; rm -- "$FAKE/works"; run -y -r
expect 'stops when zypper claims success but removed nothing' 1 'still installed'
expect_removals 'and does not try again' 1
reset; : >"$FAKE/rpm_broken"; run -y
expect 'does not claim a removal it could not check' 1 'rpm could not say'

reset; printf '7\n' >"$FAKE/list_rc"; run -y
expect 'a locked zypper stops the listing' 1 'locked by another process'
reset; printf '4\n' >"$FAKE/plan_rc"
printf '<message type="error">it&apos;s broken</message>\n' >"$FAKE/plan"; run -y
expect 'a failed plan shows the reason as text' 1 "it's broken"
expect_removals 'a failed plan removes nothing' 0

reset; sed 's/Version/Edition/' "$FAKE/list" >"$FAKE/list2"; mv -- "$FAKE/list2" "$FAKE/list"; run -y
expect 'a renamed column stops it' 1 'format may have changed'
reset; sed 's/|/:/g' "$FAKE/list" >"$FAKE/list2"; mv -- "$FAKE/list2" "$FAKE/list"; run -y
expect 'a table without pipes is not "nothing to do"' 1 'format may have changed'
reset; printf '<stream>\n</stream>\n' >"$FAKE/plan"; run -y
expect 'a plan without a summary stops it' 1 'format may have changed'
expect_removals 'format changes remove nothing' 0

reset; printf 'Reading installed packages...\nNo packages found.\n' >"$FAKE/list"; run -y
expect 'nothing to do' 0 'No unneeded packages'
reset; table 'i+ | @System | foo | 1:2.0-1 | x86_64' >"$FAKE/list"; run -y
expect 'keeps what you installed yourself' 0 "keeping foo: state is 'i+'"

reset; printf '1000\n' >"$FAKE/uid"; run
expect 'a normal user cannot remove' 1 'must be run as root'
run -n
expect 'a normal user can do a dry run' 0 'Run this as root'
reset; rmdir -- "$work/rootfs"; run -y
expect 'a read-only root is refused' 1 'transactional-update'

reset; run -y -x -n
expect '-x does not swallow -n' 1 'needs a package name pattern'
run -y --max=99999999999999999999
expect '--max does not overflow into no limit' 1 'under a billion'
expect_removals 'bad options remove nothing' 0

printf '\n%d passed, %d failed\n' "$pass" "$failed"
[ "$failed" -eq 0 ]
