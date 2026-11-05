# zypper-auto-remove

A Bash script that removes orphaned packages on openSUSE, for anyone who wants an `apt autoremove` for zypper.

It asks zypper which installed packages nothing else needs (`zypper packages --unneeded`), filters that list, shows it to you, and hands the exact versions to `zypper remove`. Zypper still does the actual work and still shows you its own summary before anything is touched.

## Prerequisites

- An openSUSE system with zypper: Tumbleweed, Leap, Slowroll, or whichever derivative uses zypper on a writable root.
- bash 4.4 or newer.
- root (sudo) for actual removal. `--dry-run` and `--list` work as a normal user.
- rpm, which is always there on openSUSE. The script uses it to find which packages belong to the running kernel so it never offers to remove them.
- snapper is optional. If it's installed along with snapper-zypp-plugin, you get a pre and post snapshot of the removal for free.

Transactional systems (MicroOS, Aeon, Kalpa, Leap Micro) are not supported. The root filesystem is read-only there, so the script refuses and tells you to use `transactional-update pkg remove` instead.

## Install

1. Clone the repo: `git clone https://github.com/NullAngst/zypper-auto-remove.git`
2. Go into it: `cd zypper-auto-remove`
3. Make it executable: `chmod +x zypper-auto-remove.sh`
4. Optional, put it on your PATH: `sudo install -m 755 zypper-auto-remove.sh /usr/local/bin/zypper-auto-remove`, since `/usr/local/bin` is where hand-installed tools go and it stays out of zypper's way. Put it wherever you prefer.

## Usage

1. Look first: `zypper-auto-remove --dry-run`
2. Read the list. Every line is a package, its version, and its arch.
3. If something on it is a thing you use, keep it with `-x`: `zypper-auto-remove --dry-run -x 'python311*'`
4. When the list looks right, run it for real: `sudo zypper-auto-remove`
5. Zypper shows its own summary and asks. Answer it.
5.5. If you used the default `--clean-deps`, zypper's summary can be longer than the script's list. Read zypper's summary, since that's the one that actually happens.
6. Removing orphans can orphan more packages. Run it again, or use `--repeat` to keep going until the list is empty.

### Options

- `-n`, `--dry-run`: show what would be removed and exit. No root needed.
- `-l`, `--list`: print just the package names, one per line, and exit. Notes go to stderr, so stdout stays clean for piping.
- `-y`, `--yes`: don't prompt. Passes `--non-interactive` to zypper.
- `-k`, `--keep-deps`: don't pass `--clean-deps` to zypper. Only the listed packages go.
- `-r`, `--repeat`: keep going until nothing is left, up to 5 passes. It stops early if a pass changes nothing.
- `-x`, `--exclude PATTERN`: never remove packages whose name matches this shell glob. Use it as many times as you want. Quote the pattern so your shell doesn't expand it.
- `-s`, `--skip-sensitive`: drop kernel, boot, driver and package-manager packages from the list instead of only warning about them.
- `-m`, `--max N`: refuse to remove more than N packages in one pass. Default is 50. `-m 0` turns the limit off.
- `-h`, `--help` and `-V`, `--version`.

### Examples

```
# what's orphaned right now
zypper-auto-remove -n

# drain everything, but leave all python packages and anything boot related alone
sudo zypper-auto-remove -r -s -x 'python3*'

# just the names, for a script or a diff
zypper-auto-remove -l > orphans.txt
```

### Exit codes

- `0`: success, or nothing to do.
- `1`: usage error, missing command, refused by `--max`, or zypper failed.
- `2`: removal worked, but zypper says reboot.
- `3`: removal worked, but zypper itself must be restarted. Run the script again after.

## What it protects you from

- The running kernel. Whatever package owns `/usr/lib/modules/$(uname -r)` is never offered for removal, so you can't pull the kernel you're booted on out from under yourself.
- Removing every version of a multiversion package. The script passes `name.arch=version` to zypper, so only the exact version zypper flagged goes. An older kernel can go while the newer ones stay.
- Explicitly installed packages. Only packages zypper marks `i` (installed as a dependency) are considered. `i+` (you installed it on purpose) is always kept.
- Huge lists. More than 50 packages in one pass is refused until you raise `--max`. That limit is there for the case below.
- A changed zypper output format. If the script can't find the S, Name, Version and Arch columns, it stops instead of guessing.

## Warnings

Zypper only knows what you installed on purpose if it recorded that at install time. On a system installed from an image, migrated from another release, or set up by a tool that didn't mark packages as user-installed, the unneeded list can include things you use every day. That's what `--max` is for. If you hit the limit on your first run, assume the list is wrong until you've read every line.

DO NOT RUN WITH `-y` UNTIL YOU HAVE READ A DRY RUN ON THAT MACHINE.

`-y` with the default `--clean-deps` means zypper removes the list plus whatever it decides is now unneeded, without asking. That's fine once you trust the list. It's a bad idea on a box you haven't looked at.

The sensitive-package warning is a name match against a short list (kernel, grub2, shim, dracut, systemd, glibc, zypper, rpm, firmware, nvidia, snapper, NetworkManager and similar). Plenty of packages that matter to you won't be on it, so read the whole list anyway.

## Undoing it

If snapper-zypp-plugin is installed, the script tells you a pre and post snapshot will be taken. Find them with `sudo snapper list` and roll back with `sudo snapper undochange PRE..POST`, or whichever rollback method you use. Without snapper, `/var/log/zypp/history` has every package that was removed, and you can reinstall from that.

Now the orphans are gone, the running kernel is untouched, and zypper's history log has a record of everything that left. Tinker with the exclude patterns and the sensitive list as you see fit.
