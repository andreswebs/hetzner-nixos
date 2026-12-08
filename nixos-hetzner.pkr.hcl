packer {
  required_plugins {
    hcloud = {
      version = ">= 1.6.0, < 2.0.0"
      source  = "github.com/hetznercloud/hcloud"
    }
  }
}

variable "hcloud_token" {
  type      = string
  sensitive = true
  default   = env("HCLOUD_TOKEN")
}

variable "ssh_public_key_file" {
  type        = string
  default     = env("SSH_PUBLIC_KEY_FILE")
  description = "Optional break-glass SSH public key file baked into root's authorized_keys as a lockout fallback. Leave unset to ship a key-free image relying on cloud-init metadata injection."
}

variable "location" {
  type    = string
  default = "nbg1"
}

variable "server_type" {
  type    = string
  default = "cx23"
}

variable "upgrade_server_type" {
  type    = string
  default = "ccx33"
}

variable "nixos_version" {
  type    = string
  default = "26.05"
}

variable "nixpkgs_ref" {
  type    = string
  default = "refs/heads/release-26.05"
}

locals {
  timestamp      = regex_replace(timestamp(), "[- TZ:]", "")
  ssh_public_key = var.ssh_public_key_file != "" ? trimspace(file(pathexpand(var.ssh_public_key_file))) : ""
  nixos_major    = regex_replace(var.nixos_version, "\\..*", "")
}

source "hcloud" "nixos" {
  image               = "debian-13"
  rescue              = "linux64"
  location            = var.location
  server_type         = var.server_type
  upgrade_server_type = var.upgrade_server_type
  snapshot_name       = "nixos-${var.nixos_version}-${local.timestamp}"
  snapshot_labels = {
    os          = "nixos"
    nixos       = var.nixos_version
    nixos_major = local.nixos_major
    timestamp   = local.timestamp
  }
  ssh_username = "root"
  token        = var.hcloud_token
}

build {
  sources = ["source.hcloud.nixos"]

  provisioner "file" {
    content = templatefile("${path.root}/configuration.nix.template", {
      nixos_version  = var.nixos_version
      ssh_public_key = local.ssh_public_key
    })
    destination = "/tmp/configuration.nix"
    direction   = "upload"
  }

  provisioner "file" {
    content = templatefile("${path.root}/flake.nix.template", {
      nixos_version = var.nixos_version
    })
    destination = "/tmp/flake.nix"
    direction   = "upload"
  }

  provisioner "file" {
    content     = file("${path.root}/modules/networking.nix")
    destination = "/tmp/networking.nix"
    direction   = "upload"
  }

  provisioner "file" {
    content = templatefile("${path.root}/nixos.bash.template", {
      nixos_version = var.nixos_version
      nixpkgs_ref   = var.nixpkgs_ref
    })
    destination = "/tmp/nixos.bash"
    direction   = "upload"
  }

  provisioner "shell" {
    inline = [
      "chmod +x /tmp/nixos.bash",
      "/tmp/nixos.bash",
    ]
  }

  provisioner "shell" {
    inline = ["sync"]
  }
}
