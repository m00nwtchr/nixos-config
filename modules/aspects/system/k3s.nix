# Port of legacy/modules/system/k3s.nix (which imported ./server.nix;
# both are folded here) — k3s server with dual-stack pod/service
# CIDRs, OIDC auth via Kanidm, cri-o runtimes (nvidia, kata),
# tailscale MTU tweak. The host aspect supplies the node ips /
# podCIDRs / externalIPs and (optionally) advertisedRoutes via
# the custom services.k3s.node.* options. The k3s config is
# generated as a YAML file passed via `configPath`, matching the
# nixold original.
{
  __findFile ? __findFile,
  inputs,
  ...
}: {
  den.aspects.system.k3s = {
    nixos = {
      config,
      lib,
      pkgs,
      ...
    }: let
      cfg = config.services.k3s;
      yaml = pkgs.formats.yaml {};

      domain = "naktis.eu";
    in let
      clusterCIDRs = lib.strings.concatStringsSep "," cfg.clusterCIDRs;
      serviceCIDRs = lib.strings.concatStringsSep "," cfg.serviceCIDRs;
      nodeIPs = lib.strings.concatStringsSep "," cfg.node.ips;
      nodeExternalIPs = lib.strings.concatStringsSep "," cfg.node.externalIPs;

      advertisedRoutes = lib.strings.concatStringsSep "," (
        builtins.concatLists [
          cfg.node.podCIDRs
          cfg.node.advertisedRoutes
        ]
      );

      authConfig =
        {
          jwt = [
            {
              issuer.url = "https://idm.${domain}/oauth2/openid/kubernetes";
              issuer.audiences = ["kubernetes"];
              claimMappings = {
                username = {
                  claim = "name";
                  prefix = "oidc:";
                };
                groups = {
                  claim = "groups";
                  prefix = "oidc:";
                };
              };
            }
          ];
          anonymous = {
            enabled = true;
            conditions = [
              {path = "/livez";}
              {path = "/readyz";}
              {path = "/healthz";}
              {path = "/.well-known/openid-configuration";}
              {path = "/openid/v1/jwks";}
            ];
          };
        }
        // cfg.authConfig;

      k3sConfig =
        {
          node-name = cfg.node.name;
          node-ip = nodeIPs;
          # node-external-ip = nodeExternalIPs;

          node-label = cfg.node.labels;
          node-taint = cfg.node.taints;

          container-runtime-endpoint = "unix:///var/run/containerd/containerd.sock";

          kubelet-arg = [
            "make-iptables-util-chains=false"
            "max-pods=250"
          ];
        }
        // (
          if cfg.role == "server"
          then {
            disable = [
              "traefik"
              "metrics-server"
              "servicelb"
              "coredns"
              "local-storage"
            ];

            cluster-cidr = clusterCIDRs;
            service-cidr = serviceCIDRs;

            advertise-address = builtins.elemAt cfg.node.ips 0;

            flannel-backend = "none";
            disable-network-policy = true;
            disable-kube-proxy = true;

            tls-san = ["k8s.${domain}" config.networking.hostName];

            etcd-expose-metrics = true;

            kube-apiserver-arg = let
              authConfigYaml = yaml.generate "k8s-auth-config" authConfig;
            in [
              "authentication-config=${authConfigYaml}"
              "service-account-issuer=https://k8s.${domain}"
              "service-account-jwks-uri=https://k8s.${domain}/openid/v1/jwks"

              "feature-gates=MutatingAdmissionPolicy=true"
              "runtime-config=admissionregistration.k8s.io/v1beta1=true"
            ];
          }
          else {}
        );
    in {
      options.services.k3s = {
        clusterCIDRs = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [
            "2001:cafe:42::/56"
            "10.42.0.0/16"
          ];
        };

        serviceCIDRs = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [
            "2001:cafe:43::/112"
            "10.43.0.0/16"
          ];
        };

        authConfig = lib.mkOption {
          type = lib.types.attrsOf yaml.type;
          default = {
            apiVersion = "apiserver.config.k8s.io/v1";
            kind = "AuthenticationConfiguration";
          };
        };

        node = {
          name = lib.mkOption {
            type = lib.types.str;
            default = config.networking.hostName;
          };

          labels = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [];
          };

          taints = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [];
          };

          podCIDRs = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [];
          };

          advertisedRoutes = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [];
          };

          ips = lib.mkOption {
            type = lib.types.listOf lib.types.str;
          };

          externalIPs = lib.mkOption {
            type = lib.types.listOf lib.types.str;
          };
        };
      };

      config = {
        boot.kernel.sysctl = {
          "net.ipv4.ip_local_reserved_ports" = "30000-32767";
        };

        networking.firewall.enable = lib.mkForce false;

        systemd.services.tailscale-net-tweak = {
          description = "Tailscale performance tuning";
          wantedBy = ["multi-user.target"];
          wants = ["network-online.target"];
          after = ["network-online.target"];

          serviceConfig = {
            Type = "oneshot";
            ExecStart = pkgs.writeShellScript "tailscale-net-tweak" ''
              NETDEV=$(${pkgs.iproute2}/bin/ip -o route show default | ${pkgs.gawk}/bin/awk '{print $5}')
              ${pkgs.ethtool}/bin/ethtool -K $NETDEV rx-udp-gro-forwarding on rx-gro-list off
            '';
          };
        };

        # Work around Cilium BPF FIB MTU accounting on tailscale0.
        # Keep 20 bytes of headroom above the 1280-byte pod MTU.
        # See https://github.com/cilium/cilium/issues/29583
        systemd.services.tailscaled.environment.TS_DEBUG_MTU = "1300";
        services.tailscale = {
          enable = true;
          useRoutingFeatures = "both";

          extraSetFlags = [
            "--advertise-routes=${advertisedRoutes}"
            "--accept-routes"
            "--snat-subnet-routes=false"
          ];
        };

        boot.kernelModules = [
          "ip6_tables"
          "ip6table_mangle"
          "ip6table_raw"
          "ip6table_filter"
        ];

        virtualisation.containers.enable = true;

        virtualisation.cri-o = {
          enable = false;

          storageDriver = config.virtualisation.containers.storage.settings.storage.driver;
          settings = {
            crio.image = {
              short_name_mode = "disabled";
            };
            crio.network.plugin_dirs = ["/opt/cni/bin"];
            crio.runtime.hooks_dir = ["/usr/share/containers/oci/hooks.d"];
          };
        };
        virtualisation.containerd = {
          enable = true;

          settings = lib.mkForce {
            version = 3;

            plugins = {
              "io.containerd.cri.v1.images" = {
                snapshotter =
                  if config.boot.supportedFilesystems.zfs or false
                  then "zfs"
                  else "overlayfs";
              };

              "io.containerd.transfer.v1.local" = {
                unpack_config = [
                  {
                    platform = "linux/amd64";
                    snapshotter =
                      if config.boot.supportedFilesystems.zfs or false
                      then "zfs"
                      else "overlayfs";
                  }
                ];
              };

              "io.containerd.cri.v1.runtime" = {
                cni = {
                  bin_dirs = ["/opt/cni/bin"];
                  conf_dir = "/etc/cni/net.d/";
                };
                containerd = {
                  default_runtime_name = "crun";
                  runtimes.crun = {
                    runtime_type = "io.containerd.runc.v2";
                    options = {
                      BinaryName = "${pkgs.crun}/bin/crun";
                      SystemdCgroup = true;
                    };
                  };
                };
              };
            };
          };
        };

        sops.secrets."k3s/token".sopsFile = "${toString inputs.self}/secrets/k3s.yaml";

        systemd.services.k3s = {
          path = [pkgs.nftables];

          wants = ["tailscaled.service"];
          after = ["tailscaled.service"];
        };

        services.k3s = {
          enable = true;
          package = pkgs.k3s;
          role = lib.mkDefault "server";
          tokenFile = config.sops.secrets."k3s/token".path;

          gracefulNodeShutdown.enable = false;
          configPath = yaml.generate "k3s-config" k3sConfig;
          extraKubeletConfig = {
            memorySwap.swapBehavior = "LimitedSwap";
            imageMaximumGCAge = "12h";

            cgroupDriver = "systemd";
            featureGates = {
              ImageVolume = true;
            };
          };
        };
      };
    };
  };
}
