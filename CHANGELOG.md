# Changelog

Format: [Better Changelogs](https://github.com/NullAngst/Better_Changelogs)

## 2026.12.23 - Checks cover dependencies too, bug fixes, tests

* BREAKING: The script is now `zypper_auto_remove.sh`, with underscores. Install it again with the command in the README, delete the old copy with `sudo rm /usr/local/bin/zypper-auto-remove`, and change the name in any alias or script that calls it.
* BREAKING: `--max` counts the dependencies that go too, so a run that used to pass can now be refused. Read the list, then raise it with `-m`.
* Fixed `--exclude`, `--skip-sensitive`, `--max` and the running-kernel check missing everything `--clean-deps` pulled in. zypper only lists the top of each chain of orphans, so `-y -x 'python3*'` could still remove python3 packages that sat below something on the list. The script now asks zypper for the full removal first and checks all of it.
* Fixed `-x` followed by another option using that option as the pattern. `-y -x -n` did a real removal instead of a dry run.
* Fixed orphans missing from the list when they came from a repository with a `|` in its name.
* Fixed zypper exit 107 being treated as a failure. The packages are removed at that point and only an uninstall script went wrong, so it's a warning now and `--repeat` carries on.
* Fixed answering no at zypper's prompt being reported as `zypper remove exited 4` with no explanation.
* Fixed "nothing to do" when zypper's output had no table in it that the script could read. It stops now.
* Fixed `--max` with a number too big for bash turning the limit off.
* Changed `--dry-run` as root to show the dependencies that would go too, with a total. Without root zypper won't say, so the script points that out.
* Changed the count at the end to what is really gone according to rpm. It used to be how many packages were asked for, which was wrong whenever dependencies went too.
* Changed `--version` to print the date of the update instead of 3.0.0, since this is a single script without releases.
* Changed the snapshot notice to check that snapper has a config for the root filesystem.
* Added cryptsetup, lvm2, mdadm, efibootmgr, selinux-policy, systemd-networkd, openssh-server and the sdbootutil subpackages to the sensitive list.
* Added tests, and a GitHub Actions workflow that runs them on Tumbleweed and Leap with the real zypper.

Why: The checks only looked at zypper's short list, and `--clean-deps` went around every one of them.

## 2026.11.04 - Backend overhaul, security patches

* Rewritten to the current shell standards: printf instead of echo, `[ ]` tests instead of `(( ))`, getopts for flags with long options translated first, all required commands checked up front, `shopt -s inherit_errexit`, temp file from mktemp cleaned up by an EXIT trap.
* Fixed: bare package names were passed to `zypper remove`, which removes every installed version of a multiversion package such as the kernel. It now passes `name.arch=version`, so only the flagged version goes.
* Fixed: zypper's stderr was merged into the output being parsed. It is now captured separately and only shown if zypper fails.
* Fixed: the Name column was assumed to be third from the right. Columns are now found by their header names, and the script stops if the header is missing.
* Fixed: `i+` (explicitly installed) packages were accepted. Only `i` (auto-installed) packages are removed now.
* Fixed: `--repeat` would prompt with the same list again if zypper exited 0 without removing anything. It now stops when a pass changes nothing.
* Fixed: zypper exit 102 (reboot needed) ended `--repeat` after the first pass. Remaining passes now run and the script exits 2 at the end.
* Fixed: zypper exit 106 (repositories skipped) while listing was treated as fatal. It is now a warning.
* Added: packages owning the running kernel's module directory are never removed.
* Added: `-x`/`--exclude PATTERN`, `-s`/`--skip-sensitive`, `-m`/`--max N` (default 50), `-l`/`--list`.
* Added: refusal on a read-only root, with a pointer to `transactional-update pkg remove`.
* Added: snapper snapshot notice, hints for common zypper failures (locked, no repos, commit error), aligned list output, color only on a terminal and never with `NO_COLOR` set.
* Expanded the sensitive-package warning list (shim, mokutil, sdbootutil, ucode, firmware, nvidia, zypper, rpm, snapper, network managers, patterns, release packages).
* `zypper remove` now runs with `--no-refresh`, same as the listing.

Why: The name-only removal could take out the running kernel along with an old one, and the parsing depended on column position and mixed-in stderr. Both were real ways to remove the wrong thing. The rest brings the script in line with the shell standards and adds guard rails for systems where zypper's idea of "unneeded" is unreliable.
