{ config, lib, ... }:

let
  net = config.networking;
in
{
  # This image delegates all interface / route / DNS setup to cloud-init, which
  # renders systemd-networkd config at first boot from Hetzner metadata
  # (169.254.169.254/hetzner/v1/). NixOS and cloud-init must not both drive the
  # same link, so NixOS-side networking is suppressed here and the assertions
  # below fail `nixos-rebuild` if it is reintroduced. The assertions are a
  # guardrail, not a hard lock: anyone editing /etc/nixos can drop this import.
  services.cloud-init.network.enable = true;

  # useDHCP defaults to true and would emit a matchall DHCP .network that races
  # cloud-init's renderer; force it off (the default is the unsafe value here).
  networking.useDHCP = lib.mkForce false;

  assertions = [
    {
      assertion = config.services.cloud-init.enable;
      message = "modules/networking.nix delegates networking to cloud-init, but services.cloud-init.enable is false.";
    }
    {
      assertion = !net.networkmanager.enable;
      message = "cloud-init owns networking on this image: do not enable networking.networkmanager.";
    }
    {
      assertion = builtins.attrNames net.interfaces == [ ];
      message = "cloud-init owns networking: do not configure networking.interfaces.*; set IPs/DHCP via Hetzner metadata instead.";
    }
    {
      assertion = net.defaultGateway == null && net.defaultGateway6 == null;
      message = "cloud-init owns routing: do not set networking.defaultGateway / defaultGateway6.";
    }
    {
      assertion = net.nameservers == [ ];
      message = "cloud-init (resolv_conf module) owns DNS: do not set networking.nameservers.";
    }
    {
      assertion =
        builtins.attrNames net.bridges == [ ]
        && builtins.attrNames net.bonds == [ ]
        && builtins.attrNames net.vlans == [ ];
      message = "cloud-init owns link topology: do not set networking.bridges / bonds / vlans.";
    }
  ];
}
