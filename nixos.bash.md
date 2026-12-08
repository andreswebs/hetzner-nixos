# About `nixos.bash.template`

This document explains what [nixos.bash.template](nixos.bash.template) does, the
reasoning behind its design, and the trade-offs of its individual decisions.

## What the script is for

The script bootstraps a complete NixOS installation **from a non-NixOS host**
(specifically Hetzner Cloud's Debian-based _rescue_ environment) without ever
booting a NixOS installer ISO.

It is not run by hand. It is a [Packer](https://www.packer.io/) `templatefile()` source, consumed by
[nixos-hetzner.pkr.hcl](nixos-hetzner.pkr.hcl): Packer boots a server into rescue mode,
renders this template, uploads it, runs it, and finally captures the result as a reusable snapshot
image. The end product is a clean, minimal NixOS disk image.

The overall strategy is:

1. Borrow the Nix toolchain out of the official NixOS ISO (no compilation needed).
2. Create the build users that Nix's sandboxed builds require.
3. Partition, format, and mount the target disk.
4. Seed the target's Nix store and generate hardware configuration.
5. Run `nixos-install` against the mounted target.
6. Scrub temporary data and unused store paths so the snapshot is tidy.

This approach is the one described in the NixOS manual under _Installing from another Linux
distribution_: <https://nixos.org/manual/nixos/stable/#sec-installing-from-other-distro>.

## Why it is a template, and the `$$` escaping

Because the file is processed by Packer's `templatefile()`, it lives a double life: it is both a Bash
script and an HCL template. HCL's template engine treats `${...}` as an interpolation to substitute
_before_ the script ever runs. This creates two distinct kinds of `$` reference in the source:

- `${nixos_version}` and `${nixpkgs_ref}` are **real template inputs**. Packer replaces them with
  values from [nixos-hetzner.pkr.hcl](nixos-hetzner.pkr.hcl). Written with a single `$`,
  on purpose.
- `$${NIXOS_INSTALL}`, `$${PATH}`, `$${HOME}`, etc. are **Bash variables**. To emit a literal `${...}`
  into the rendered script, HCL requires the `$` to be escaped by doubling it (`$$` → `$`). So
  `$${NIXOS_INSTALL}` in the source renders to `${NIXOS_INSTALL}` in the script that actually runs on
  the host. Were these written with a single `$`, Packer would try to interpolate them, find no such
  template variable, and fail the build.
- `$(...)` command substitutions are left untouched, because HCL only acts on `${` and `%{`.

A practical consequence: linting the _source_ with `shellcheck` produces false positives. It reads
`$${NIXOS_INSTALL}` as `$$` (the shell PID) followed by literal text, and treats the template inputs
as unassigned variables. The header line `# shellcheck disable=SC2034,SC2154,SC2157` suppresses those
template-artifact warnings. To lint meaningfully, render the template first and check the _output_.
HCL template escaping is documented at
<https://developer.hashicorp.com/terraform/language/expressions/strings#escape-sequences>.

## Strict mode and the trace

The script opens with Bash strict mode:

```bash
set -o errexit   # abort on any unhandled non-zero exit
set -o nounset   # abort on use of an unset variable
set -o pipefail  # a pipeline fails if any stage fails, not just the last
set -o xtrace    # print each command before running it
exec 2>&1        # send the trace and error messages to stdout
```

`xtrace` is deliberately kept on: this runs unattended inside a Packer build, so an echo of every
command makes the build log self-documenting when something goes wrong. The script handles no secret:
its only template inputs are `${nixos_version}` and `${nixpkgs_ref}`, both non-sensitive. The optional
break-glass SSH key is a public key, and it is rendered into `configuration.nix`, not into this script.

## Acquiring the Nix toolchain from the ISO

The first block gets a working Nix toolchain onto a host that has never seen Nix.

`apt-get` is driven non-interactively: `DEBIAN_FRONTEND=noninteractive` is exported up front so
package installs never block on a prompt during the unattended build. `squashfs-tools` is installed
first. The NixOS minimal ISO ships its `/nix/store` as a single compressed, read-only **SquashFS**
image (`nix-store.squashfs`). `squashfs-tools` provides `unsquashfs`, which extracts that image back
into a real directory tree. Debian's rescue system does not include it by default. SquashFS itself is
documented in the kernel tree at <https://docs.kernel.org/filesystems/squashfs.html>.

The flow is:

1. `wget` the minimal ISO for the host architecture (`$(uname -m)`, which is `x86_64` on the servers
   this image supports) and `mount --options loop` it. A loop mount exposes the `.iso` file as if it
   were a block device so its contents can be read.
2. `unsquashfs -d /nix/store nixos/nix-store.squashfs` extracts the store onto the **rescue host**, so
   the prebuilt `nix`, `nixos-install`, and `nixos-generate-config` binaries can run _now_, during the
   install.
3. `find` locates the actual binaries (their store paths contain content hashes and cannot be
   hardcoded) and `head -n1` takes the first match. A `for` loop then fails fast with a clear message
   if any binary is missing, before they are prepended to `PATH`.

Splitting the `PATH` assignment from its `export` is intentional: `export PATH="$(...)"` would mask a
non-zero exit from the command substitution (ShellCheck SC2155), so the value is assigned first and
exported second.

## Build users: the `nixbld` group and `nixbld0`

The `groupadd` and `useradd` calls create the group and user that Nix's multi-user build sandbox
requires. Nix runs each build as a dedicated, unprivileged user belonging to a group named `nixbld`.
If that group is configured but has **no members**, Nix refuses to build, failing with
`error: the build users group 'nixbld' has no members`.

- `groupadd --gid 30000 nixbld`: the build-users group. `30000` is not arbitrary: it is the GID
  NixOS itself uses for `nixbld` by default (and the build GID Nix uses on macOS), and it is the value
  the manual prescribes for this cross-distro scenario.
- `useradd ... nixbld0`: one unprivileged build user, a member of `nixbld`:
  - `--uid 30000 --gid nixbld`: pinned UID and primary group, matching the manual's
    `useradd -u 30000 -g nixbld -G nixbld nixbld`.
  - `--home-dir /var/empty --no-create-home`: build users never log in and need no home, so they
    point at the conventional empty, root-owned `/var/empty`. `--no-create-home` ensures `useradd`
    does not create and populate that directory (which would copy `/etc/skel` into a directory meant
    to stay empty). A writable home would also be a vector for build impurities, defeating the
    isolation the build users exist to provide.
  - `--shell "$(which nologin)"`: no interactive shell.
  - `--no-user-group`: prevents `useradd` from creating a per-user private group named `nixbld0`. It
    is belt-and-suspenders here, since `--gid nixbld` already sets the primary group, so no private
    group would be created anyway; it matches the official installer for consistency across distros.

A workstation install creates many build users (`nixbld1..32`) because there can never be more
concurrent builds than build users; a one-shot image build needs only one. The mechanism and the
`build-users-group` setting are documented under Nix's _Multi-User Mode_:
<https://nix.dev/manual/nix/2.28/installation/multi-user>.

## The `nixpkgs` source

The script downloads `nixpkgs` as a zip at the ref given by `${nixpkgs_ref}`, unpacks it, and points
`NIX_PATH` at it, so `nixos-install` evaluates the configuration against that tree instead of a
registered channel. The default ref is a release branch, which moves; passing a commit hash makes the
same template input yield the same package set.

## Disk layout and filesystems

The partitioning block lays out a GPT disk on `/dev/sda` that boots under **both** legacy BIOS and
UEFI firmware:

```sh
parted --script /dev/sda -- mklabel gpt                              # GPT partition table
parted --script /dev/sda -- mkpart bios_grub 1MiB 2MiB               # partition 1: BIOS boot partition, 1 MiB
parted --script /dev/sda -- mkpart ESP fat32 2MiB 512MiB             # partition 2: EFI System Partition
parted --script /dev/sda -- mkpart swap linux-swap 512MiB 2560MiB    # partition 3: swap, 2 GiB
parted --script /dev/sda -- mkpart root ext4 2560MiB 100%            # partition 4: root, the rest of the disk
parted --script /dev/sda -- set 1 bios_grub on                       # flag partition 1 for GRUB's BIOS core
parted --script /dev/sda -- set 2 esp on                             # flag partition 2 as the ESP
```

Why both a `bios_grub` partition **and** an ESP? Hetzner Cloud is inconsistent about boot firmware:
some instances boot via UEFI, but others still boot via legacy BIOS (SeaBIOS). A snapshot must be
bootable either way, so the layout provides what each firmware mode needs:

- The **`bios_grub` partition** (flagged `bios_grub`) is a tiny, unformatted region where GRUB embeds
  its `core.img` when installing for BIOS on a GPT disk. Without it, BIOS GRUB has nowhere to put its
  core and the machine hangs at the `GRUB` banner. It holds no filesystem and is never mounted.
- The **ESP** (FAT32, flagged `esp`) holds the UEFI bootloader.

Partitions are created in the order they sit on disk, so partition numbers, device names and physical
position all agree:

- `/dev/sda1`: `bios_grub`, 1 MiB to 2 MiB.
- `/dev/sda2`: `ESP`, 2 MiB to 512 MiB.
- `/dev/sda3`: `swap`, 512 MiB to 2560 MiB.
- `/dev/sda4`: `root`, 2560 MiB to the end of the disk.

**Root is last on purpose.** A Hetzner snapshot keeps the partition sizes of the build server, and a
server created from it can have a larger disk. The extra space appears at the end of the disk, and a
partition can only grow into free space that directly follows it. With root at the end, the deployed
system grows the partition and its filesystem on first boot (`boot.growPartition` and
`fileSystems."/".autoResize` in `configuration.nix.template`). Were swap placed after root, that
space would be unreachable without moving partitions.

The filesystems are then created and labelled (the `bios_grub` partition is deliberately left raw):

```sh
mkfs.fat -F 32 -n BOOT /dev/sda2 # ESP  → FAT32, label "BOOT"
mkswap --label swap /dev/sda3    # swap,         label "swap"
mkfs.ext4 -L nixos /dev/sda4     # root → ext4,  label "nixos"
```

The `parted` filesystem-type argument (`ext4`, `fat32`) is only cosmetic metadata in the GPT entry;
the real filesystem is whatever `mkfs.*` writes. The script keeps the two aligned so the metadata is
not misleading.

The FAT label is **uppercase (`BOOT`)** on purpose. FAT volume labels were designed to be uppercase,
and `mkfs.fat` warns `lowercase labels might not work properly on some systems`. More than cosmetic:
some kernels/drivers read a FAT label back uppercased, so a volume written as `boot` can surface as
`BOOT` under `/dev/disk/by-label/`, breaking anything that looks it up by the lowercase name. Using
`BOOT` (≤ 11 chars, so no truncation) avoids both the warning and that case mismatch. The
label is not baked into the final system (`nixos-generate-config` regenerates device references from
the mounted filesystems, defaulting to `by-uuid`), so it only needs to be self-consistent within this
script. The `dosfstools` label rules are in the source at
<https://github.com/dosfstools/dosfstools/blob/master/src/mkfs.fat.c>.

Mounting then assembles the target tree under `/mnt`, which is what `nixos-install --root /mnt`
expects:

```sh
mount --types ext4 /dev/sda4 /mnt
mkdir --parents /mnt/boot
mount --types vfat --options umask=077 /dev/sda2 /mnt/boot
swapon /dev/sda3
```

The filesystems are mounted by device path with an explicit type, not through
`/dev/disk/by-label/`. Those links are created by udev asynchronously, some time after each `mkfs`
closes its device, so a mount by label issued immediately after formatting can find no link and fail
with exit status 32. The device paths are known to the script and exist as soon as the partitions do. The ESP is mounted with `--options umask=077` so its contents (boot configuration) are
readable only by root. Swap is enabled so that `nixos-generate-config` records it in the hardware
configuration.

### On the choice of ext4

NixOS has no single official filesystem recommendation; it supports ext4, xfs, btrfs, and zfs as
first-class options, and the choice is left to the operator. For a disposable, single-disk cloud
image, **ext4 is the right default**: it is the simplest and most reliable choice and needs no extra
`configuration.nix` support. btrfs would add snapshots/subvolumes (which pair well with NixOS
rollback/impermanence workflows), and zfs adds integrity checking and compression but requires more
setup (e.g. `boot.zfs`, a `networking.hostId`), which is overkill unless this specific image needs
those features. Community discussion: <https://discourse.nixos.org/t/filesystem-recommendations/28486>.

## Booting on Hetzner Cloud (BIOS, UEFI, and snapshots)

Making the snapshot _boot_ at all turned out to be the trickiest part, for reasons that are specific to
how Hetzner Cloud and disk snapshots work. The bootloader itself is declared in the companion
`configuration.nix.template`, not in this script, but the two are tightly coupled: the partition layout
here exists to satisfy what that bootloader needs. The deployed config uses GRUB installed for **both**
firmware modes:

```nix
boot.loader.grub = {
  enable = true;
  device = "/dev/sda";          # BIOS: writes boot code to the MBR + core.img to the bios_grub partition
  efiSupport = true;
  efiInstallAsRemovable = true; # UEFI: writes EFI/BOOT/BOOTX64.EFI (the removable fallback path)
};
boot.loader.efi.canTouchEfiVariables = false;
```

Three non-obvious gotchas drive this design:

### Hetzner Cloud firmware is inconsistent

Some Hetzner Cloud instances boot via **UEFI**, but others still boot via **legacy BIOS** (SeaBIOS).
There is no user-facing toggle, and you cannot rely on one or the other. A snapshot that only installs a
UEFI bootloader (e.g. `systemd-boot`) boots fine on UEFI instances and **hangs on BIOS instances**. The
only safe choice for a reusable image is a bootloader installed for _both_ modes, which is why the disk
carries _both_ a `bios_grub` partition and an ESP. New x86 VMs trending UEFI-only is documented at
<https://github.com/nix-community/srvos/issues/732>; the matching `systemd-boot`-hangs-on-GRUB symptom
at <https://discourse.nixos.org/t/cannot-get-grub-to-boot-replacing-systemd-boot/65446>.

### Stale boot code in the MBR

`parted --script /dev/sda -- mklabel gpt` rewrites the partition table but does **not** wipe the
440-byte boot-code region of the protective MBR. The Debian base image this build starts from has GRUB
boot code there. If the install only writes a UEFI bootloader, that stale stub survives, and a BIOS
firmware will happily run it, printing `GRUB` and then hanging because the `core.img` it points to is
gone. Installing BIOS GRUB to `/dev/sda` (`device = "/dev/sda"`) overwrites the MBR boot code with a
fresh, working chain, which is what clears the hang.

### EFI boot entries do not survive a snapshot

`canTouchEfiVariables = true` records the bootloader as an entry in the firmware **NVRAM**. A Hetzner
snapshot captures only the **disk**, never the NVRAM, so a server cloned from the snapshot comes up
with empty EFI variables and no entry pointing at the bootloader. The fix is to install the UEFI loader
to the **removable media fallback path** `EFI/BOOT/BOOTX64.EFI`, which firmware boots without needing an
NVRAM entry. That is exactly what `efiInstallAsRemovable = true` does, and because it must not touch
NVRAM, it requires `canTouchEfiVariables = false`.

Together: the `bios_grub` partition + ESP in the layout, plus GRUB installed for BIOS (to the MBR) and
UEFI (as removable), produce a single image that boots on either firmware with no dependency on
snapshot-volatile NVRAM.

## `TMPDIR`: keeping heavy temp I/O off the ramdisk

The script redirects temporary files onto the target disk:

```bash
mkdir --parents /mnt/tmp
export TMPDIR="/mnt/tmp"
```

Hetzner's rescue environment runs from RAM (a tmpfs/ramdisk). `nixos-install` and the Nix builds it
drives can write **gigabytes** of intermediate data to `$TMPDIR`. Left on the RAM-backed default
`/tmp`, that would exhaust memory and fail with _no space left on device_. Pointing `TMPDIR` at
`/mnt/tmp`, on the freshly formatted, multi-gigabyte root partition, sends the heavy temporary I/O
to real disk with room to spare. Because that directory is on the target disk, it is emptied at the end
so the scratch data is never captured in the snapshot.

## Seeding the target store, then installing

The next block completes the install:

1. `unsquashfs` extracts the store **a second time**, now into `/mnt/nix/store` on the _target_ disk,
   to give the new system's store a local starting point. Whatever the installed system does not end
   up referencing is removed again by the final garbage collection.
2. `nixos-generate-config --root /mnt` auto-detects hardware (disks, filesystems, kernel modules) and
   writes `/mnt/etc/nixos/hardware-configuration.nix`.
3. The configuration files uploaded by Packer are placed into `/mnt/etc/nixos` (see _The uploaded
   configuration files_ below).
4. `nixos-install --no-root-passwd --root /mnt` builds the system closure and installs the bootloader:
   GRUB, configured for **both** BIOS and UEFI (see _Booting on Hetzner Cloud_ above).
   `--no-root-passwd` leaves root without a password; access comes from the per-server SSH key that
   cloud-init injects from Hetzner metadata at first boot.

### The uploaded configuration files

Before this script runs, the Packer build ([nixos-hetzner.pkr.hcl](nixos-hetzner.pkr.hcl))
uploads several rendered files into `/tmp`. The script reads each path from an overridable environment
variable (each defaulting to a `/tmp/*.nix` location), creates `/mnt/etc/nixos/modules`, and moves the
files into the target's `/etc/nixos` tree:

| Source env var (default) | Destination | Required? |
| --- | --- | --- |
| `NIXOS_CONFIGURATION_FILE` (`/tmp/configuration.nix`) | `/mnt/etc/nixos/configuration.nix` | **Yes**: build fails if missing |
| `NIXOS_NETWORKING_FILE` (`/tmp/networking.nix`) | `/mnt/etc/nixos/modules/networking.nix` | **Yes**: build fails if missing |
| `NIXOS_FLAKE_FILE` (`/tmp/flake.nix`) | `/mnt/etc/nixos/flake.nix` | No: moved only if present |

The two **required** files are each guarded by an existence check that fails the build loudly with a
clear message if the file is absent, surfacing a misconfigured upload rather than silently installing
a default system. `configuration.nix` imports `./modules/networking.nix`, so that module must be in
place for the build to evaluate, which is why it is mandatory rather than optional.

`flake.nix` is moved only when it exists, so the script tolerates builds that omit it. It provides the
bundled flake that lets the deployed system rebuild with
`nixos-rebuild switch --flake /etc/nixos#default` without channel registration.

## Final cleanup

The last lines make the snapshot clean and minimal. Everything here acts on the **target** under
`/mnt`: the rescue system lives in RAM and is discarded with the build server, so cleaning it would
change nothing in the snapshot.

- Remove per-user Nix profile leftovers under `/mnt/root` (`.nix-profile`, `.nix-defexpr`,
  `.nix-channels`).
- `nix-store --store /mnt --gc` collects garbage in the target's store. This is what removes the
  installer store paths seeded from the ISO that the installed system does not reference; without it
  they would be carried in every snapshot.
- Empty `/mnt/tmp` (the build's `TMPDIR`) and `/mnt/var/log`.

The result is a NixOS image with no build scratch, stale logs, installer leftovers, or channel cruft
baked in.

## A note on flag style

The script favours long-form flags (`--options`, `--script`, `--label`, `--parents`,
`--recursive --force`) for readability. A few flags stay short because the tools predate GNU-style
long options and offer no long equivalent: `mkfs.ext4 -L` (`mke2fs`) and `mkfs.fat -F`/`-n`
(`dosfstools`) accept single-letter options only.

## References

- NixOS Manual, Installing from another Linux distribution:
  <https://nixos.org/manual/nixos/stable/#sec-installing-from-other-distro>
- Nix Reference Manual, Multi-User Mode (build users, `build-users-group`):
  <https://nix.dev/manual/nix/2.28/installation/multi-user>
- NixOS Discourse, Filesystem recommendations:
  <https://discourse.nixos.org/t/filesystem-recommendations/28486>
- srvos, New Hetzner x86 VMs seem to be UEFI-only:
  <https://github.com/nix-community/srvos/issues/732>
- NixOS Discourse, Cannot get GRUB to boot (replacing systemd-boot):
  <https://discourse.nixos.org/t/cannot-get-grub-to-boot-replacing-systemd-boot/65446>
- dosfstools `mkfs.fat` source (label rules):
  <https://github.com/dosfstools/dosfstools/blob/master/src/mkfs.fat.c>
- SquashFS (Linux kernel documentation):
  <https://docs.kernel.org/filesystems/squashfs.html>
- Packer:
  <https://www.packer.io/>
- HCL template string escaping:
  <https://developer.hashicorp.com/terraform/language/expressions/strings#escape-sequences>
