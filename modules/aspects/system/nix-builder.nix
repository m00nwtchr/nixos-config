{
  den,
  inputs,
  __findFile ? __findFile,
  ...
}: {
  den.aspects.system.nix-cache = {
    nixos = {config, ...}: {
      sops.secrets."attic-pull-token" = {
        sopsFile = inputs.self + "/secrets/attic.yaml";
      };

      sops.templates."nix-netrc" = {
        content = ''
          machine attic.naktis.eu
          password ${config.sops.placeholder."attic-pull-token"}
        '';

        owner = "root";
        mode = "0400";
      };

      nix.settings = {
        extra-substituters = [
          "https://attic.naktis.eu/nixos"
        ];

        extra-trusted-public-keys = [
          "nixos:XloI9fSbKy5fi1VRRXo1in//jGt1lQr0Vp2AYQG1+fw="
        ];

        netrc-file = config.sops.templates."nix-netrc".path;
        builders-use-substitutes = true;
      };
    };
  };

  den.aspects.system.nix-builder = {
    nixos = {
      config,
      lib,
      pkgs,
      ...
    }: let
      atticCache = "naktis:nixos";

      hasSecrets =
        builtins.pathExists
        "${inputs.self}/hosts/nix-builder/secrets/default.yaml";

      # Share the SOPS-rendered Attic configuration between services
      # through systemd credentials.
      attic = pkgs.writeShellApplication {
        name = "attic";
        runtimeInputs = [pkgs.coreutils];

        text = ''
          export XDG_CONFIG_HOME
          XDG_CONFIG_HOME="$(mktemp -d)"
          trap 'rm -rf "$XDG_CONFIG_HOME"' EXIT

          mkdir -p "$XDG_CONFIG_HOME/attic"

          ln -s "$CREDENTIALS_DIRECTORY/attic.toml" \
            "$XDG_CONFIG_HOME/attic/config.toml"

          ${lib.getExe pkgs.attic-client} "$@"
        '';
      };
    in
      lib.mkMerge [
        {
          users.groups.nixbuilder = {};

          users.users.nixbuilder = {
            isSystemUser = true;
            group = "nixbuilder";
            home = "/var/lib/nixbuilder";
            createHome = true;
            shell = pkgs.bashInteractive;

            openssh.authorizedKeys.keyFiles = [
              (toString inputs.self + "/secrets/nix-builder-authorized_keys")
            ];
          };

          nix = {
            distributedBuilds = lib.mkForce false;

            settings = {
              sandbox = true;
              max-jobs = 2;
              cores = 4;
              builders-use-substitutes = true;
              auto-optimise-store = false;

              trusted-users = lib.mkForce [
                "root"
                "nixbuilder"
              ];

              system-features = lib.mkForce [
                "big-parallel"
              ];

              min-free = 10 * 1024 * 1024 * 1024;
              max-free = 30 * 1024 * 1024 * 1024;
            };

            optimise.automatic = false;

            gc = {
              automatic = true;
              dates = "weekly";
              options = "--delete-older-than 14d";
            };
          };

          programs.nh.clean.enable = lib.mkForce false;
          programs.nix-ld.enable = true;

          environment.systemPackages = with pkgs; [
            # Nix
            attic-client
            nix-fast-build
            nix-eval-jobs
            nix-output-monitor
            nix-tree
            nix-diff
            alejandra

            # Secrets
            sops
            age
            ssh-to-age

            # Version control
            git
            git-lfs

            # General utilities
            bashInteractive
            curl
            wget
            openssh
            rsync
            tmux
            jq
            yq-go
            ripgrep
            fd
            tree
            file
            zip
            unzip
            xz
            zstd

            # Diagnostics
            htop
            btop
            strace
            lsof
            procps
            dnsutils
          ];
        }

        # Allow first boot without secrets so the VM can generate
        # its own SSH host key for use as its SOPS age identity.
        (lib.mkIf hasSecrets {
          sops.secrets = {
            "forgejo-runner-token" = {
              restartUnits = ["forgejo-runner-nix.service"];
            };

            "attic-token" = {
              restartUnits = [
                "attic-watch-store.service"
                "forgejo-runner-nix.service"
              ];
            };
          };

          sops.templates."attic.toml" = {
            content = ''
              default-server = "naktis"

              [servers.naktis]
              endpoint = "https://attic.naktis.eu/"
              token = "${config.sops.placeholder."attic-token"}"
            '';

            owner = "root";
            mode = "0400";
          };

          # Publish new store paths independently of CI workflows,
          # including outputs of distributed builds.
          systemd.services.attic-watch-store = {
            description = "Publish Nix store paths to Attic";

            wantedBy = ["multi-user.target"];

            after = [
              "network-online.target"
              "nix-daemon.socket"
              "sops-install-secrets.service"
            ];

            wants = [
              "network-online.target"
              "nix-daemon.socket"
            ];

            path = [config.nix.package];

            unitConfig = {
              RequiresMountsFor = ["/nix/store"];
              StartLimitIntervalSec = 0;
            };

            serviceConfig = {
              Type = "simple";
              User = "root";

              LoadCredential = [
                "attic.toml:${config.sops.templates."attic.toml".path}"
              ];

              ExecStart = ''
                ${lib.getExe attic} watch-store --jobs 2 ${atticCache}
              '';

              Restart = "always";
              RestartSec = "15s";

              CPUWeight = 25;
              IOWeight = 25;

              NoNewPrivileges = true;
              PrivateTmp = true;
              ProtectHome = true;
            };
          };

          services.forgejo-runner.instances.nix = {
            enable = true;
            runtimes.host = true;

            settings = {
              runner = {
                capacity = 1;
                labels = ["nix:host"];
              };

              server.connections.default = {
                url = "https://<forgejo-host>";
                uuid = "50a4b898-2629-42b7-affc-49dad2b8a9c8";
              };
            };

            secrets.server.connections.default.token_url =
              config.sops.secrets."forgejo-runner-token".path;

            hostPackages = lib.mkAfter [
              config.nix.package
              attic

              # Nix
              pkgs.nix-fast-build
              pkgs.nix-eval-jobs
              pkgs.nix-output-monitor
              pkgs.alejandra

              # Workflow runtime
              pkgs.nodejs_22
              pkgs.bashInteractive

              # Version control
              pkgs.git
              pkgs.git-lfs
              pkgs.openssh

              # General utilities
              pkgs.jq
              pkgs.yq-go
              pkgs.rsync
              pkgs.findutils
              pkgs.gnutar
              pkgs.gzip
              pkgs.unzip
              pkgs.xz
              pkgs.zstd
            ];
          };

          systemd.services.forgejo-runner-nix = {
            after = ["sops-install-secrets.service"];

            unitConfig.RequiresMountsFor = ["/nix/store"];

            serviceConfig = {
              LoadCredential = [
                "attic.toml:${config.sops.templates."attic.toml".path}"
              ];

              CPUWeight = 100;
              IOWeight = 100;
              TasksMax = 8192;
            };
          };
        })
      ];
  };

  # Host-side routed TAP.
  den.aspects.system.nix-builder-tap = {
    nixos = {
      systemd.network.networks."10-nix-builder-tap" = {
        matchConfig.Name = "vm-nix-builder";
        address = ["10.203.68.1/30"];
        linkConfig.RequiredForOnline = "no";

        networkConfig = {
          ConfigureWithoutCarrier = true;
          DHCP = "no";
          IPv6AcceptRA = false;
          LinkLocalAddressing = "no";
        };
      };

      networking.nat = {
        enable = true;
        internalInterfaces = ["vm-nix-builder"];
      };

      networking.firewall.filterForward = true;
    };
  };

  den.aspects.nix-builder-vm = {
    includes = [<system/nix-builder>];
    excludes = [den.aspects.vm];

    microvm = {
      autostart = true;
      restartIfChanged = false;
    };

    nixos = {
      config,
      lib,
      ...
    }: {
      microvm = {
        hypervisor = "cloud-hypervisor";
        vcpu = 8;
        mem = 16 * 1024;
        balloon = true;

        # Network-independent administrative access from Kepler.
        vsock = {
          cid = 68;
          ssh.enable = true;
        };

        registerWithMachined = true;

        interfaces = [
          {
            type = "tap";
            id = "vm-nix-builder";
            mac = "02:00:00:00:68:68";
          }
        ];

        # Override the shared host store injected by modules/microvm.nix.
        # The builder must not have access to Kepler's store.
        shares = lib.mkForce [];
        storeOnDisk = true;

        writableStoreOverlay = "/nix/.rw-store";

        volumes = [
          {
            image = "root.img";
            mountPoint = "/";
            label = "nix-builder-root";
            size = 32 * 1024;
            fsType = "ext4";
          }
          {
            image = "nix-overlay.img";
            mountPoint = config.microvm.writableStoreOverlay;
            label = "nix-builder-nix";
            size = 200 * 1024;
            fsType = "ext4";
          }
        ];
      };

      fileSystems."/" = {
        neededForBoot = true;
        options = ["defaults"];
      };

      networking.hostName = lib.mkForce "nix-builder";
      networking.useDHCP = false;

      systemd.network.networks."10-microvm" = {
        matchConfig.MACAddress = "02:00:00:00:68:68";
        address = ["10.203.68.2/30"];
        routes = [{Gateway = "10.203.68.1";}];

        networkConfig = {
          DHCP = "no";
          IPv6AcceptRA = false;
          LinkLocalAddressing = "no";
        };
      };

      services.tailscale = {
        enable = true;
        extraSetFlags = ["--accept-routes=true"];
        useRoutingFeatures = "client";
      };

      networking.firewall.interfaces.tailscale0.allowedTCPPorts = [
        22
      ];

      services.openssh = {
        enable = true;
        openFirewall = false;

        settings = {
          PermitRootLogin = "prohibit-password";
          PasswordAuthentication = false;
          KbdInteractiveAuthentication = false;
        };
      };

      users.users.root.openssh.authorizedKeys.keyFiles = [
        (toString inputs.self + "/secrets/authorized_keys")
      ];
    };
  };

  # Client-side remote building.
  den.aspects.system.nix-remote-builder = {
    nixos = {config, ...}: {
      sops.secrets."nix-builder-key" = {
        owner = "root";
        mode = "0400";
      };

      nix = {
        distributedBuilds = true;

        buildMachines = [
          {
            hostName = "nix-builder";
            protocol = "ssh-ng";
            sshUser = "nixbuilder";
            sshKey = config.sops.secrets."nix-builder-key".path;

            system = "x86_64-linux";
            maxJobs = 2;
            speedFactor = 2;

            supportedFeatures = [
              "big-parallel"
            ];
          }
        ];

        settings.builders-use-substitutes = true;
      };
    };
  };
}
