# Changes

2026.11.04 - Backend overhaul / Security patches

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

Reasons for changes: the name-only removal could take out the running kernel along with an old one, and the parsing depended on column position and mixed-in stderr. Both were real ways to remove the wrong thing. The rest brings the script in line with the shell standards and adds guard rails for systems where zypper's idea of "unneeded" is unreliable.
