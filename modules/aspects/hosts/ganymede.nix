# Host aspect for ganymede. Wires together the aspects that make
# up ganymede's NixOS configuration. Faithful port of the legacy
# nixold/systems/x86_64-linux/ganymede/default.nix.
{
  den,
  __findFile ? __findFile,
  inputs,
  ...
}: {
  den.aspects.ganymede.disk = {
    includes = [
      <system/disk/zfs>
    ];

    nixos = {...}: {
      environment.etc.crypttab = {
        mode = "0600";
        text = ''
          # <volume-name> <encrypted-device> [key-file] [options]
          vault-0 UUID=45507ea6-cda1-4ca3-9c49-008b84b0f10f /root/keys/vault.key
          vault-1 UUID=ba443578-0641-421a-ba9a-f22db66d46fc /root/keys/vault.key
          attic-0 UUID=554fd50d-6aac-41ca-8dfd-82da37c55ba9 /root/keys/attic.key
        '';
      };

      boot.zfs.extraPools = ["rpool" "spark" "vault" "attic"];

      # Hardware-specific disk layout for ganymede. The shared ESP
      # partition and rpool dataset tree are inherited from
      # <system/disk/zfs>. Here we declare the actual disks and
      # override the root partition to be ZFS (instead of the
      # btrfs sub-aspect's default) plus add the spark/vault disks
      # and pool options.
      disko.devices = {
        disk = {
          root = {
            type = "disk";
            device = "/dev/disk/by-id/nvme-Micron_7450_MTFDKBA960TFR_24334AA93946";

            content = {
              type = "gpt";
              partitions.root = {
                size = "100%";
                content = {
                  type = "luks";
                  name = "root";
                  settings = {
                    allowDiscards = true;
                    bypassWorkqueues = true;
                  };
                  content = {
                    type = "zfs";
                    pool = "rpool";
                  };
                };
              };
            };
          };

          spark-0 = {
            type = "disk";
            device = "/dev/disk/by-id/wwn-0x5002538e0996c7bc";

            content = {
              type = "zfs";
              pool = "spark";
            };
          };
          spark-1 = {
            type = "disk";
            device = "/dev/disk/by-id/wwn-0x5002538e0996c831";

            content = {
              type = "zfs";
              pool = "spark";
            };
          };

          vault-0 = {
            type = "disk";
            device = "/dev/disk/by-id/wwn-0x5000c500dbb1344b";

            content = {
              type = "luks";
              name = "vault-0";
              initrdUnlock = false;
              content = {
                type = "zfs";
                pool = "vault";
              };
            };
          };
          vault-1 = {
            type = "disk";
            device = "/dev/disk/by-id/wwn-0x5000c500dbafa36f";

            content = {
              type = "luks";
              name = "vault-1";
              initrdUnlock = false;
              content = {
                type = "zfs";
                pool = "vault";
              };
            };
          };

          attic-0 = {
            type = "disk";
            device = "/dev/disk/by-id/wwn-0x5000c500c49bb447";

            content = {
              type = "luks";
              name = "attic-0";
              initrdUnlock = false;
              content = {
                type = "zfs";
                pool = "attic";
              };
            };
          };
        };

        zpool = {
          rpool = {
            options = {
              autotrim = "on";
              acltype = "posixacl";
              xattr = "sa";
              dnodesize = "auto";
              relatime = "on";
            };
          };

          spark = {
            mode = "mirror";

            options = {
              mountpoint = "/spark";
              autotrim = "on";
              acltype = "posixacl";
              xattr = "sa";
              dnodesize = "auto";
            };

            datasets = {
              data = {
                type = "zfs_fs";
                options = {
                  canmount = "off";
                  mountpoint = "none";
                  atime = "off";
                  compression = "zstd";
                  relatime = "off";
                };
              };
            };
          };

          vault = {
            options = {
              mountpoint = "/vault";
              autotrim = "off";
              acltype = "posixacl";
              xattr = "sa";
            };

            datasets = {
              # storage = {
              #   type = "zfs_fs";
              #   options = {
              #     mountpoint = "none";
              #     canmount = "off";
              #     atime = "off";
              #     compression = "zstd";
              #   };
              # };
            };
          };

          attic = {
            options = {
              mountpoint = "/attic";
              autotrim = "off";
              acltype = "posixacl";
              xattr = "sa";
            };

            datasets = {
              media = {
                type = "zfs_fs";
                options = {
                  mountpoint = "legacy";
                  recordsize = "1M";
                  primarycache = "metadata";
                };
              };
            };
          };
        };
      };
    };
  };

  den.aspects.ganymede = {
    includes = [
      <boot/secureboot>
      <system/server>
      <system/zfs>
      <system/k3s>
      <hardware/ssh-tpm-agent>

      den.aspects.ganymede.disk
    ];

    nixos = {
      config,
      lib,
      pkgs,
      mv,
      ...
    }: {
      networking.hostName = "ganymede";
      system.stateVersion = lib.mkForce "24.11";
      networking.hostId = lib.mkForce "8504e2ee";

      boot.kernelParams = [];
      boot.kernelModules = ["nct6775" "drivetemp"];

      hardware.nvidia = {
        open = false;
        package = config.boot.kernelPackages.nvidiaPackages.legacy_580;
      };
      nixpkgs.config.allowUnfreePredicate = pkg:
        builtins.elem (lib.getName pkg) [
          "nvidia-x11"
          "nvidia-kernel-modules"
        ];

      networking.firewall = {
        allowedTCPPorts = [
          25565
          443
          80
          2049
        ];
        allowedUDPPorts = [
          25565
          443
          2049
        ];
      };

      services.nfs.server.enable = true;
      services.seatd.enable = true;
      services.openiscsi = {
        enable = true;
        name = "iqn.2016-04.com.open-iscsi:bd68ae22efed";
      };

      systemd.network.links."10-lan" = {
        matchConfig.MACAddress = "9c:6b:00:08:bb:03";
        linkConfig.Name = "lan0";
      };

      services.radvd = {
        enable = true;
        config = ''
          interface lan0
          {
              AdvSendAdvert     on;
              MinRtrAdvInterval 30;
              MaxRtrAdvInterval 100;

              AdvManagedFlag     off;
              AdvOtherConfigFlag on;

              prefix 2a02:a313:43e4:7080::/64
              {
                  AdvOnLink       on;
                  AdvAutonomous   on;
                  DeprecatePrefix off;
                  AdvRouterAddr   on;
              };

              # Advertise the ULA prefix on-link + SLAAC
              prefix fd42:78a5:2c09::/64
              {
                  AdvOnLink     on;
                  AdvAutonomous on;
                  AdvRouterAddr on;
              };

              # Tell clients "use me" for DNS
              RDNSS fd42:78a5:2c09::53
              {
              };
          };
        '';
      };

      systemd.network.networks."20-wired" = {
        matchConfig.PermanentMACAddress = "9c:6b:00:08:bb:03";
        DHCP = "no";
        networkConfig = {
          IPv6AcceptRA = "yes";
          IPv6PrivacyExtensions = "no";
          MulticastDNS = "yes";
        };
        address = [
          "192.168.0.10/24"
          "2a02:a313:43e4:7080::7dc5/64"
          "fd42:78a5:2c09::7dc5/64"
        ];
        gateway = ["192.168.0.1"];
      };

      services.resolved.enable = false;
      networking.nameservers = ["127.0.0.1" "::1"];

      services.unbound = {
        enable = true;
        settings = {
          server = {
            interface = ["::1"];
            access-control = ["::1 allow"];

            harden-glue = true;
            harden-dnssec-stripped = true;
            use-caps-for-id = false;
            prefetch = true;
            edns-buffer-size = 1232;

            so-rcvbuf = "1m";

            hide-identity = true;
            hide-version = true;
            prefer-ip6 = true;
          };

          forward-zone = [
            {
              name = ".";
              forward-addr = [
                "9.9.9.9#dns.quad9.net"
                "149.112.112.112#dns.quad9.net"
                "2620:fe::9#dns.quad9.net"
                "2620:fe::fe#dns.quad9.net"
              ];
              forward-tls-upstream = true;
              forward-first = false;
            }
            {
              name = "tail096cd8.ts.net.";
              forward-addr = ["100.100.100.100"];
            }
          ];
        };
      };

      services.openssh.ports = [2222];

      environment.systemPackages = with pkgs; [
        tpm2-tools
        ldns
      ];

      services.sshTpmAgent.enable = lib.mkForce false;
      security.tpm2 = {
        enable = true;
        tctiEnvironment.enable = true;
      };

      programs.gnupg.agent = {
        enable = true;
        pinentryPackage = pkgs.pinentry-curses;
      };

      virtualisation.cri-o = let
        crioPackage = (mv.at "26.05").cri-o.override {
          extraPackages =
            config.virtualisation.cri-o.extraPackages
            ++ lib.optional (config.boot.supportedFilesystems.zfs or false) config.boot.zfs.package;
        };
      in {
        package = crioPackage;
        settings = {
          crio.runtime.runtimes.nvidia = {
            runtime_path = "${pkgs.nvidia-container-toolkit.tools}/bin/nvidia-container-runtime";
            runtime_type = "oci";
          };
          crio.runtime.runtimes.kata = {
            runtime_path = "${pkgs.kata-runtime}/bin/containerd-shim-kata-v2";
            runtime_type = "vm";
            runtime_root = "/run/vc";
            privileged_without_host_devices = true;
          };
          crio.image.image_volumes = "mkdir";
        };
      };

      environment.etc."nvidia-container-runtime/config.toml".text = ''
        [nvidia-container-runtime]
        runtimes = ["${pkgs.crun}/bin/crun"]
      '';

      networking.nftables.tables.tailscale_exit = {
        family = "ip";
        content = ''
          chain postrouting {
            type nat hook postrouting priority srcnat + 1;
            policy accept;

            iifname "tailscale0" oifname "lan0" \
              ip daddr != {
                10.0.0.0/8,
                100.64.0.0/10,
                172.16.0.0/12,
                192.168.0.0/16
              } counter masquerade
          }
        '';
      };

      services.k3s = {
        extraFlags = [
          "--kube-controller-manager-arg=leader-elect=false"
          "--kube-scheduler-arg=leader-elect=false"
          "--kube-cloud-controller-manager-arg=leader-elect=false"
        ];

        node = {
          name = "m00nsrv";

          labels = [
            "naktis.eu/edge=true"
          ];

          podCIDRs = [
            "2001:cafe:42::/64"
            "10.42.0.0/24"
          ];

          advertisedRoutes = [
            "2a02:a313:43e4:7080::7dc5/128"
            "192.168.0.10/32"

            "fd42:78a5:2c09::200/120"
            "192.168.0.192/26"
          ];

          ips = [
            "2a02:a313:43e4:7080::7dc5"
            "192.168.0.10"
          ];

          externalIPs = [
            "2a02:a313:43e4:7080::7dc5"
          ];
        };
      };

      services.tailscale.extraSetFlags = [
        "--accept-dns=false"
      ];
    };
  };
}
