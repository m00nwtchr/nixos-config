{
  config,
  self,
  lib,
  pkgs,
  ...
}: {
  den.aspects.home.shell = {
    homeManager = {
      pkgs,
      config,
      osConfig,
      ...
    }: let
      scriptsDir = "${self}/home/m00n/zsh/scripts";
      functionsDir = "${self}/home/m00n/zsh/site-functions";

      regularFiles = dir:
        lib.filterAttrs
        (name: type: type == "regular" && !lib.hasPrefix "." name)
        (builtins.readDir dir);

      hasCompletions = content:
        lib.any
        (line:
          builtins.match
          "[[:space:]]*completions[[:space:]]*\\(\\)[[:space:]]*\\{.*"
          line
          != null)
        (lib.splitString "\n" content);

      scripts =
        lib.mapAttrsToList
        (filename: _: let
          name = lib.removeSuffix ".sh" (
            lib.removeSuffix ".zsh" filename
          );

          source = scriptsDir + "/${filename}";
          content = builtins.readFile source;
          lines = lib.splitString "\n" content;

          isNixScript =
            lib.hasPrefix
            "#!/usr/bin/env nix"
            (builtins.head lines);

          nixHeader =
            if isNixScript
            then
              builtins.match
              "#! nix shell (.*) --command (bash|zsh)"
              (lib.elemAt lines 1)
            else null;

          interpreter =
            if nixHeader != null
            then pkgs.${lib.elemAt nixHeader 1}
            else null;

          runtimeDeps =
            if nixHeader != null
            then
              map
              (ref:
                if lib.hasPrefix "nixpkgs#" ref
                then
                  lib.attrByPath
                  (lib.splitString "." (lib.removePrefix "nixpkgs#" ref))
                  (throw "Unknown package: ${ref}")
                  pkgs
                else throw "Unsupported package reference: ${ref}")
              (lib.filter
                (s: s != "")
                (lib.splitString " " (lib.elemAt nixHeader 0)))
            else [];
        in
          assert lib.assertMsg
          (!isNixScript || nixHeader != null)
          "Invalid Nix shebang in ${filename}";
            pkgs.runCommand name {
              nativeBuildInputs =
                (with pkgs; [
                  installShellFiles
                  makeWrapper
                  bash
                  zsh
                ])
                ++ runtimeDeps;
            } ''
              install -Dm755 ${source} "$out/bin/${name}"

              ${
                if isNixScript
                then ''
                  sed -i '1c\#!${lib.getExe interpreter}' "$out/bin/${name}"
                  sed -i '2d' "$out/bin/${name}"
                ''
                else ''
                  patchShebangs "$out/bin"
                ''
              }

              ${lib.optionalString (hasCompletions content) ''
                "$out/bin/${name}" --completions zsh > completion.zsh
                test -s completion.zsh

                installShellCompletion \
                  --cmd ${lib.escapeShellArg name} \
                  --zsh completion.zsh
              ''}

              ${lib.optionalString isNixScript ''
                wrapProgram "$out/bin/${name}" \
                  --prefix PATH : ${lib.makeBinPath runtimeDeps}
              ''}
            '')
        (regularFiles scriptsDir);

      siteFunctions =
        lib.mapAttrs'
        (name: _:
          lib.nameValuePair
          (lib.removeSuffix ".zsh" name)
          (builtins.readFile (functionsDir + "/${name}")))
        (regularFiles functionsDir);
    in {
      home.packages = with pkgs;
        [
          zsh-powerlevel10k

          sops

          ripgrep
          jq
          yq-go

          zip
          unzip
          xz
          p7zip
          gnutar
          zstd

          ldns
          socat
          nmap

          file
          which
          tree
          gnused
          gawk

          nix-output-monitor

          strace
          ltrace
          lsof

          fastfetch
          htop
          iotop
          iftop
          powertop

          sysstat
          lm_sensors
          ethtool
          pciutils
          usbutils
        ]
        ++ scripts;

      programs.zsh = {
        enable = true;
        dotDir = "${config.xdg.configHome}/zsh";
        enableCompletion = true;
        autosuggestion.enable = true;
        syntaxHighlighting.enable = true;

        history = {
          size = 10000;
          path = "${config.xdg.stateHome}/zsh/history";
        };

        initContent = let
          p10k = builtins.path {
            path = ../../../home/m00n/zsh/p10k.zsh;
            name = "p10k.zsh";
          };
        in
          lib.mkMerge [
            (lib.mkBefore
              ''
                (cat ${config.xdg.cacheHome}/wallust/sequences &)

                eval "$(${lib.getExe pkgs.devenv} hook zsh)"

                if [[ -r "${config.xdg.cacheHome}/p10k-instant-prompt-${config.home.username}.zsh" ]]; then
                  source "${config.xdg.cacheHome}/p10k-instant-prompt-${config.home.username}.zsh"
                fi
              '')

            ''
              function set_window_title() {
                print -Pn "\e]0;$TERM - %n@%m: %~\a"
              }

              autoload -Uz add-zsh-hook
              add-zsh-hook chpwd set_window_title
              set_window_title
            ''

            ''
              source ${pkgs.zsh-powerlevel10k}/share/zsh-powerlevel10k/powerlevel10k.zsh-theme
              source ${p10k}
            ''
          ];

        completionInit = ''
          zstyle :compinstall filename "$ZDOTDIR/zshrc"
          zstyle ':completion:*' cache-path "${config.xdg.cacheHome}/zsh/zcompcache"
          autoload -U compinit && compinit -d "${config.xdg.cacheHome}/zsh/zcompdump-$ZSH_VERSION"
        '';

        shellAliases = {
          ll = "ls -l";
          update = "nh os switch";
          k9s = "sofka";
        };

        inherit siteFunctions;
      };

      programs.direnv = {
        enable = true;
        nix-direnv.enable = true;
        enableZshIntegration = false;
      };

      programs.atuin = {
        enable = true;
        settings = {
          auto_sync = true;
          sync_frequency = "5m";
          sync_address = "https://atuin.m00nlit.dev";
          search_mode = "fuzzy";

          key_path = osConfig.sops.secrets."atuin_key".path;
          session_path = osConfig.sops.secrets."atuin/session".path;
        };
      };
    };
  };
}
