# zypper-auto-remove

A Bash script that removes orphaned packages on openSUSE, for anyone who wants an `apt autoremove` for zypper.

It asks zypper which installed packages nothing else needs (`zypper packages --unneeded`), filters that list, asks zypper what removing it would really take out, and shows you all of it. Then it hands the exact versions to `zypper remove`. Zypper still does the actual work and still shows you its own summary before anything is touched.

## What you need

* An openSUSE system with zypper: Tumbleweed, Leap, Slowroll, or whichever derivative uses zypper on a writable root.
* bash 4.4 or newer.
* root (sudo) for the actual removal. `--dry-run` and `--list` work as a normal user, but only root sees the full dry run.
* snapper is optional. If it's set up for your root filesystem and snapper-zypp-plugin is installed, you get a pre and post snapshot of the removal for free.

Transactional systems (MicroOS, Aeon, Kalpa, Leap Micro) are not supported. The root filesystem is read-only there, so the script refuses and tells you to use `transactional-update pkg remove` instead.

## Install

1. Clone the repo: `git clone https://github.com/NullAngst/zypper-auto-remove.git`
2. Go into it: `cd zypper-auto-remove`
3. Put the script on your PATH: `sudo install -m 755 zypper_auto_remove.sh /usr/local/bin/zypper_auto_remove`, since `/usr/local/bin` is where hand-installed tools go and it stays out of zypper's way. Put it wherever you prefer.
4. If you installed it before it was renamed, remove the old copy: `sudo rm /usr/local/bin/zypper-auto-remove`

## Use

1. Look first: `sudo zypper_auto_remove --dry-run`. It removes nothing. Without sudo it works too, but zypper only plans a removal for root, so you'd see the top of each chain of orphans and not the dependencies that go with them.
2. Read the list. Every line is a package, its version, and its arch.
3. If something on it is a thing you use, keep it with `-x`: `sudo zypper_auto_remove --dry-run -x 'python311*'`
4. When the list looks right, run it for real with the same options: `sudo zypper_auto_remove -x 'python311*'`
5. Zypper shows its own summary and asks. Answer it.
6. Removing orphans can orphan more packages. Run it again, or use `--repeat` to keep going until the list is empty.

Now the orphans are gone, the running kernel is untouched, and `/var/log/zypp/history` has a record of everything that left.

### Options

* `-n`, `--dry-run`: show what would be removed and exit.
* `-l`, `--list`: print the names zypper calls unneeded, one per line, and exit. That's the top of each chain only, as root too. Notes go to stderr, so stdout stays clean for piping.
* `-y`, `--yes`: don't prompt. Passes `--non-interactive` to zypper.
* `-k`, `--keep-deps`: don't pass `--clean-deps` to zypper. Only the listed packages go, and their dependencies turn up as orphans next time.
* `-r`, `--repeat`: keep going until nothing is left, up to 5 passes.
* `-x`, `--exclude PATTERN`: never remove packages whose name matches this shell glob. Use it as many times as you want. Quote the pattern so your shell doesn't expand it.
* `-s`, `--skip-sensitive`: keep kernel, boot, driver, network and package-manager packages instead of only warning about them.
* `-m`, `--max N`: refuse to remove more than N packages in one pass, dependencies included. Default is 50. `-m 0` turns the limit off.
* `-h`, `--help` and `-V`, `--version`. The version is the date of the update, same as in the changelog.

### Examples

```
# everything that's orphaned right now, dependencies included
sudo zypper_auto_remove -n

# drain everything, but leave all python packages and anything boot related alone
sudo zypper_auto_remove -r -s -x 'python3*'

# just the names, for a script or a diff
zypper_auto_remove -l > orphans.txt
```

### Exit codes

* `0`: success, or nothing to do.
* `1`: usage error, missing command, refused by one of the checks below, you answered no at zypper's prompt, or zypper failed.
* `2`: removal worked, but zypper says reboot.
* `3`: removal worked, but zypper itself must be restarted. Run the script again after.

## What it protects you from

These rules cover the whole removal zypper planned, dependencies included.

* Losing the running kernel. Whatever package owns `/usr/lib/modules/$(uname -r)` is never removed, so you can't pull the kernel you're booted on out from under yourself. A kernel you compiled yourself belongs to no package, and the script says so.
* Losing something you excluded. If `--clean-deps` would take a package you're keeping with `-x` or `-s`, the script turns `--clean-deps` off for that pass and removes only the listed packages. The other dependencies become orphans and go in a later pass, so use `--repeat` with `-x`. If a package you're keeping needs one on the list, it refuses and tells you which.
* Removing every version of a multiversion package. The script passes `name.arch=version` to zypper, so only the exact version zypper flagged goes. An older kernel can go while the newer ones stay.
* Removing what you installed on purpose. Only packages zypper marks `i` (installed as a dependency) make the list. `i+` (you installed it) is kept.
* Huge removals. More than 50 packages in one pass is refused until you raise `--max`. That limit is there for the case below.
* A changed zypper output format. If the script can't find what it expects in zypper's output, it stops instead of guessing.

## Warnings

Zypper only knows what you installed on purpose if it recorded that at install time. On a system installed from an image, migrated from another release, or set up by a tool that didn't mark packages as user-installed, the unneeded list can include things you use every day. That's what `--max` is for. If you hit the limit on your first run, assume the list is wrong until you've read every line.

DO NOT RUN WITH `-y` UNTIL YOU HAVE READ A DRY RUN ON THAT MACHINE. Do that dry run with sudo, since that's the one that shows everything.

The sensitive-package warning is a name match against a short list (kernel, grub2, shim, dracut, systemd, glibc, cryptsetup, lvm2, zypper, rpm, firmware, nvidia, snapper, NetworkManager, openssh-server and similar). Plenty of packages that matter to you won't be on it, so read the whole list anyway.

The script plans the removal, then zypper works it out again when it runs. If something else installs or removes packages in between, the two can differ. Zypper's own summary is the one that actually happens.

## Undoing it

If snapper takes snapshots on your system, find the pre and post pair with `sudo snapper list` and roll back with `sudo snapper undochange PRE..POST`, or whichever rollback method you use. Without snapper, `/var/log/zypp/history` has every package that was removed, and you can reinstall from that.

## More

* [CHANGELOG.md](CHANGELOG.md): what changed in each update
* [maintenance.md](maintenance.md): what to check every couple of months
