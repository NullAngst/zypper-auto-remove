# Maintenance

Run through this every couple of months, or right after a big zypper or openSUSE release. It takes about ten minutes on an openSUSE box.

## Prerequisites

- An openSUSE machine or VM with zypper, the same kind of system people run this on.
- shellcheck: `sudo zypper install ShellCheck`, or `pip install shellcheck-py` if you'd rather.

## Checks

1. Lint it: `shellcheck zypper-auto-remove.sh`. It must come back with no output. The two `SC2053` disables are on purpose, since those lines are glob matches.
2. Check the zypper table still looks the same: `LC_ALL=C zypper --no-refresh packages --unneeded | head`. You want a header row with `S`, `Name`, `Version` and `Arch` columns separated by `|`. If the names changed, update the awk block in `list_unneeded`.
3. Compare the script against zypper directly: `zypper-auto-remove -l` and the Name column from step 2 should match, minus anything the script tells you it kept.
4. Check the version syntax still works, without removing anything. Take one line from a dry run and run `sudo zypper --no-refresh remove --dry-run -- 'NAME.ARCH=VERSION'`. Zypper should resolve exactly that one package. If it says it can't find it, the `PKG_SPECS` format in `collect_packages` needs changing.
5. Check the running-kernel lookup: `rpm -qf /usr/lib/modules/$(uname -r)`. It should print the kernel package. If openSUSE moves the module directory again, add the new path to the loop in `load_running_kernel`.
6. Check zypper's exit codes: `man zypper`, then search for `EXIT CODES`. The script relies on 102 (reboot needed), 103 (restart zypper), 104 (capability not found), 106 (repos skipped) and 5, 6, 7, 8 for its hints. If any changed meaning, update `list_unneeded`, `remove_packages` and `zypper_hint`.
7. Review the `SENSITIVE` list at the top of the script. New boot tools show up over time (sdbootutil did). Add anything that would leave the machine unbootable or without a package manager if it vanished.
8. Do one real run on a machine you don't mind fixing: `sudo zypper-auto-remove -k` with a small list, and confirm zypper removes what was shown.

## Updating

1. Make your changes.
1.5. Re-run checks 1 through 4 at minimum.
2. Bump `VERSION` near the top of the script.
3. Add an entry to `changes.md` in the same format as the others: date, update type, bullet list, reasons.
4. Commit and push.

If a check fails and you can't fix it right away, the safe fallback is `zypper packages --unneeded` and a manual `zypper remove`. Don't ship a version that parses the table wrong.
