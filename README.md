# NixOS snapshot for Hetzner Cloud

Builds a custom NixOS snapshot with Packer, using the Hetzner rescue system.

The build boots a throwaway server into rescue mode, installs NixOS onto its
disk from there, and captures the disk as a snapshot. The install script is
explained step by step in [nixos.bash.md](nixos.bash.md).

The image targets **x86_64** servers only: the bundled flake, the bootloader
configuration and the `/dev/sda` disk layout all assume it.

## Size considerations

A Hetzner Cloud snapshot inherits the **disk size** of the server it was built on,
and servers created from it must have a disk **≥** that size (disks resize up only).
To keep the snapshot deployable on cheap server types:

- `server_type = "cx23"`: smallest x86 type with a 40 GB disk. This defines the
  snapshot's minimum disk, so it can be deployed on `cx23` and anything larger.
- `upgrade_server_type = "ccx33"`: raises CPU/RAM for the duration of the build
  only, **without changing the disk size** (per the hcloud builder docs).
  `ccx33` itself has a 240 GB disk; preserving the base 40 GB disk is what keeps
  the snapshot small while giving the build enough RAM for the rescue system's
  tmpfs root.

When a server is created from the snapshot onto a **larger** disk, the root
partition and its ext4 filesystem grow to fill the disk on first boot. Root is
the last partition on the disk for this reason, and the image enables
`boot.growPartition` and `fileSystems."/".autoResize`.

## Prerequisites

- [Packer](https://developer.hashicorp.com/packer) installed.
- `HCLOUD_TOKEN` exported (Hetzner Cloud API token with read and write access).
- `SSH_PUBLIC_KEY_FILE` is **optional**. The image does not bake in a primary
  access key: per-server keys are injected by cloud-init at first boot (see
  [SSH access](#ssh-access)). Set `SSH_PUBLIC_KEY_FILE` (or
  `-var ssh_public_key_file=...`) only to bake a **break-glass** key into
  `root`'s authorized keys as a lockout fallback; leave it unset to ship a
  key-free image.

## Usage

```sh
packer init .
packer validate .
packer build .
```

Override defaults as needed:

```sh
packer build \
  -var server_type=cx23 \
  -var upgrade_server_type=ccx33 \
  -var nixos_version=26.05 \
  -var nixpkgs_ref=refs/heads/release-26.05 \
  .
```

`nixpkgs_ref` is any ref under `github.com/NixOS/nixpkgs/archive/<ref>.zip`
(branch, tag, or commit). Newer releases use the `release-NN.MM` branch; the
`branch-off-NN.MM` tag convention was discontinued after 24.11.

The default ref is a branch, so two builds on different days can produce
different package sets. Pass a commit hash as `nixpkgs_ref` to make the build
repeatable.

The bundled `/etc/nixos/flake.nix` follows `release-${nixos_version}`, the same
branch the image is built from by default. It ships without a `flake.lock`, so
the first `nixos-rebuild` on a server resolves the branch head at that moment,
which can be newer than the revision in the image.

## What is in the image

The image is a small base system with an opinionated set of command-line tools
(`git`, `gh`, `jq`, `ripgrep`, `tmux`, `vim` and similar), `direnv`, and a
`/usr/libexec/platform-python` symlink so Ansible can manage the host. The full
list is `environment.systemPackages` in
[configuration.nix.template](configuration.nix.template); edit it to taste before
building.

## SSH access

The snapshot ships with no provisioning key (Packer connects to the Hetzner
**rescue** system with its own throwaway keypair, which never lands in the
image). At first boot, cloud-init's `Hetzner` datasource reads the public keys
attached to the server from metadata and writes them to `root`'s
`authorized_keys`. Attach a key per server in Terraform via
`hcloud_server.ssh_keys` (see [Consuming the snapshot](#consuming-the-snapshot-in-terraform)).

cloud-init writes `~/.ssh/authorized_keys` imperatively; NixOS declarative keys
go to `/etc/ssh/authorized_keys.d/%u`. sshd reads both, so injected keys work,
but a later `nixos-rebuild` will not manage or remove the cloud-init-written
ones. The optional break-glass key (above) is the only key under Nix's control.

Root login is key-only: password authentication is disabled and root has no
password.

## Networking

Networking is delegated to cloud-init, which renders systemd-networkd config at
boot from Hetzner metadata (this also configures the assigned IPv6 /64).
`modules/networking.nix` suppresses the NixOS side (no NetworkManager, no
declarative DHCP) and carries assertions that fail `nixos-rebuild` if
declarative networking (`networking.interfaces`, gateways, nameservers, bridges,
bonds, VLANs) is reintroduced, because the two stacks must not both drive the
same link. The assertions are a guardrail, not a hard lock: removing the
`./modules/networking.nix` import from `configuration.nix` disables them.

## Hostname

The image does not bake in a hostname. `configuration.nix` sets
`networking.hostName = lib.mkDefault ""`, leaving it empty so that cloud-init
can name the machine, and `preserve_hostname = false` lets cloud-init's
`update_hostname` module set the hostname from Hetzner metadata at first boot,
that is, to the **server name** you gave the instance (the `name` field of
`hcloud_server`). A server created as `web-1` therefore comes up as `web-1`,
with no per-image configuration.

The rationale is to keep the snapshot generic: one image yields correctly-named
hosts, each identifying itself from its own server name rather than from a
baked-in placeholder that would otherwise have to be renamed on every deploy.

To pin the hostname declaratively instead, set a non-empty `networking.hostName`
(it overrides the `mkDefault`) **and** set
`services.cloud-init.settings.preserve_hostname = true` so cloud-init stops
re-asserting the metadata name on each boot. The two settings together make
NixOS the sole authority over the hostname.

## Private flake access (GitHub token)

The image bakes the following into `configuration.nix`, which appends to
`/etc/nix/nix.conf`:

```nix
nix.extraOptions = ''
  !include /etc/nix/access-tokens.conf
'';
```

This lets Nix authenticate fetches of **private** `github:` flakes (for example
a private repository holding your system configurations) with a token read from
`/etc/nix/access-tokens.conf`. The leading `!` makes the include **optional**:
while the file is absent Nix silently ignores it, so public and local flakes are
unaffected and only authenticated private fetches fail. This keeps the image
buildable and bootable before any token exists.

That file is **not** part of the image and is **not** in the Nix store or git.
The image does not create it: provision it yourself per server, `0600` and owned
by `root`, with contents:

```ini
access-tokens = github.com=github_pat_...
```

One way is cloud-init user-data passed to the server at creation:

```yaml
#cloud-config
write_files:
  - path: /etc/nix/access-tokens.conf
    owner: root:root
    permissions: "0600"
    content: |
      access-tokens = github.com=github_pat_...
```

Use a minimal, rotatable credential, such as a fine-grained PAT scoped read-only
to the contents of that one repository. user-data is readable from the instance
metadata service and persists on disk, so treat the token as low-sensitivity and
cheap to rotate.

## Consuming the snapshot in Terraform

```hcl
data "hcloud_image" "nixos" {
  with_selector     = "nixos_major=26"
  with_architecture = "x86"
  most_recent       = true
}

resource "hcloud_ssh_key" "me" {
  name       = "me"
  public_key = file(pathexpand("~/.ssh/id_ed25519.pub"))
}

resource "hcloud_server" "example" {
  name        = "nixos-example"
  image       = data.hcloud_image.nixos.id
  server_type = "cx23"
  location    = "nbg1"

  # cloud-init injects these keys into root's authorized_keys at first boot.
  ssh_keys = [hcloud_ssh_key.me.id]

  # Optional cloud-init user-data, surfaced at .../hetzner/v1/userdata:
  # user_data = file("${path.module}/user-data.yml")
}
```

## Operating a deployed server

### SSH host key changed after a rebuild

Each fresh server gets its own host keys, so reusing an IP (rebuilding, or
recreating from a newer snapshot) trips SSH's known-host check:

```text
@@@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @@@
...
Host key verification failed.
```

Remove the stale entry, then reconnect and accept the new key:

```sh
ssh-keygen -R "${SERVER_IP}" -f "${HOME}/.ssh/known_hosts"
ssh -i "${SSH_PRIVATE_KEY_FILE}" "root@${SERVER_IP}"
```

This is expected when you have just rebuilt or recreated the server: the machine
genuinely has a new identity.

### Rebuilding with the bundled flake

The image ships a flake at `/etc/nixos/flake.nix` next to `configuration.nix`
and the generated `hardware-configuration.nix`, and enables flakes via
`nix.settings.experimental-features`. No channel registration is needed: the
flake follows the `release-NN.MM` branch for the image's NixOS version.

Edit `/etc/nixos/configuration.nix` as usual, then apply the bundled
configuration **by its attribute name**, `default`:

```sh
nixos-rebuild switch --flake /etc/nixos#default
```

The output is named `default` rather than a hostname so the bundled config is
self-contained on any host: it builds without matching the (cloud-init-assigned)
hostname and without any other repository. The attribute must be explicit,
though: a bare `--flake /etc/nixos` makes `nixos-rebuild` select
`nixosConfigurations.<running-hostname>`, and `nixos-rebuild` has no fallback to
`default`. The first run resolves `nixpkgs` and writes `/etc/nixos/flake.lock`,
so it needs network access; later runs build against that lock.

Because the bundled config keeps `networking.hostName = ""`, a `#default`
rebuild does not touch the hostname, so the cloud-init-assigned name survives.

### Pinning or changing the hostname

By default the hostname follows the Hetzner server name (see
[Hostname](#hostname)), so renaming the instance in Hetzner is enough to rename
the host on its next boot. To make the hostname independent of the server name,
pin it in the bundled config:

```sh
export NEW_HOSTNAME="web-1"
```

1. In `/etc/nixos/configuration.nix`, set
   `networking.hostName = "${NEW_HOSTNAME}";` and
   `services.cloud-init.settings.preserve_hostname = true;` (so cloud-init stops
   re-asserting the server name).
2. Apply it by attribute: `nixos-rebuild switch --flake /etc/nixos#default`.

If you also want the bare `nixos-rebuild switch --flake /etc/nixos` (no `#`) to
resolve, rename the flake's `nixosConfigurations.default` output to
`nixosConfigurations.${NEW_HOSTNAME}` so it matches the running hostname.

## Authors

**Andre Silva** - [@andreswebs](https://github.com/andreswebs)

## License

This project is licensed under the [Unlicense](UNLICENSE).
