# Maintenance

How to check zypper-auto-remove every couple of months, or right after a big zypper or openSUSE release.

Last checked: not yet

## What can go stale

* The table `zypper packages --unneeded` prints. `list_unneeded` finds its columns by name. If a name changes, the script stops with "format may have changed".
* The XML summary `zypper --xmlout remove --dry-run` prints. `plan_removal` reads the `<to-remove>` part. If that changes, the script stops the same way.
* zypper's exit codes: 102, 103, 104, 106, 107 and 4 through 8. If one changes meaning, a good removal looks failed, or the other way around.
* The kernel's module folder, `/usr/lib/modules`. If openSUSE moves it, the running kernel loses its protection and the script warns about it on every run.
* The `SENSITIVE` list at the top of the script. New boot tools show up over time (sdbootutil did).
* The versions of the actions in `.github/workflows/checks.yml`. GitHub shuts old ones off eventually, and the checks fail when it does.

## Every couple of months

1. Run the checks against today's openSUSE: on GitHub go to Actions, click Checks, then Run workflow. All three jobs should turn green. They run shellcheck, then test the script against the real zypper in Tumbleweed and Leap containers. That covers the table, the XML, the exit codes and the version syntax.
2. On your own openSUSE machine, check the kernel lookup: `rpm -qf "/usr/lib/modules/$(uname -r)"`. It should print a kernel package.
3. Do a dry run there: `sudo zypper_auto_remove --dry-run`. It should list packages or say there are none, with no "format may have changed" and no kernel warning.
4. Compare it with zypper: `zypper --no-refresh packages --unneeded`. Every name there should be in the dry run, or in a "keeping" line.
5. Read the `SENSITIVE` list. Add anything that would leave the machine unbootable, offline or without a package manager if it vanished.
6. Change the "Last checked" date at the top.

## If something is wrong

* "could not find the S, Name, Version and Arch columns": look at `LC_ALL=C zypper --no-refresh packages --unneeded | head` and update the awk block in `list_unneeded`.
* "could not find the summary in zypper's XML output": look at `sudo zypper --no-refresh --non-interactive --xmlout remove --dry-run -- NAME` for a package you have installed, and update the awk block in `plan_removal`. It removes nothing.
* zypper says "No provider of" a package that is installed: the version syntax changed. Look up `remove` in `man zypper` and fix `PKG_SPECS` in `collect_packages`.
* `rpm -qf` says the module folder isn't owned by any package: find where the kernel keeps its modules now with `rpm -ql kernel-default | grep modules | head`, and add that path to the loop in `load_running_kernel`.
* zypper exits with a code the script calls a failure, but the packages are gone: look it up under EXIT CODES in `man zypper` and add it to `remove_packages`.

If you can't fix it right away, use `zypper packages --unneeded` and a manual `zypper remove` in the meantime. DON'T SHIP A VERSION THAT READS ZYPPER'S OUTPUT WRONG.

## When you change something

1. Lint it: `shellcheck *.sh tests/*.sh`. I get it from `sudo zypper install ShellCheck`. There should be no output.
2. Run the tests that need nothing installed: `bash tests/fake_zypper_test.sh`. The last line should say `0 failed`.
3. Run the ones with the real zypper in a throwaway container, since they install and remove packages. I use podman, docker takes the same options: `podman run --rm -v "$PWD:/repo:ro" opensuse/tumbleweed sh -c 'zypper -n install rpm-build gawk && DISPOSABLE_SYSTEM=1 bash /repo/tests/real_zypper_test.sh'`. The last line should say `0 failed`. Opening a pull request runs the same tests.
4. Add an entry to `CHANGELOG.md`, and set `VERSION` near the top of the script to the same date. There are no releases, so that date is how you tell which copy is installed.
