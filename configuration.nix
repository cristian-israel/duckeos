{ config, pkgs, lib, inputs, ... }:

let
  local = config.ducke.local;
  wacli = pkgs.callPackage ./pkgs/wacli.nix {};
  # Fones sem volume de hardware não publicam volumeStep. O Quickshell 0.3.1
  # só grava o volume do aparelho quando esse passo existe, então a barra
  # mexe e o som do fone fica igual.
  qsBase = inputs.quickshell.packages.${pkgs.stdenv.hostPlatform.system}.default.override {
    withX11 = false;
    withI3 = false;
  };
  qsUnwrapped = qsBase.passthru.unwrapped.overrideAttrs (old: {
    patches = (old.patches or []) ++ [
      ./patches/quickshell-bluez-volume.patch
    ];
  });
  quickshell = qsBase.overrideAttrs (old: {
    installPhase = ''
      mkdir -p $out
      cp -r ${qsUnwrapped}/* $out
    '';
    passthru = old.passthru // {
      unwrapped = qsUnwrapped;
      withModules = modules: quickshell.overrideAttrs (prev: {
        buildInputs = prev.buildInputs ++ modules;
      });
    };
  });
  caelestiaCli = inputs.caelestia-cli.packages.${pkgs.stdenv.hostPlatform.system}.default.overrideAttrs (old: {
    env = (old.env or {}) // {
      SETUPTOOLS_SCM_PRETEND_VERSION_FOR_CAELESTIA = "1.0.0";
    };
    preBuild = (old.preBuild or "") + ''
      export SETUPTOOLS_SCM_PRETEND_VERSION="1.0.0"
      export SETUPTOOLS_SCM_PRETEND_VERSION_FOR_CAELESTIA="1.0.0"
    '';
  });
  caelestiaShell = (inputs.caelestia-shell.packages.${pkgs.stdenv.hostPlatform.system}.with-cli.override {
    inherit quickshell;
    caelestia-cli = caelestiaCli;
  }).overrideAttrs (old: {
    patches = (old.patches or []) ++ [
      ./patches/caelestia-shell-mru.patch
      ./patches/caelestia-shell-settings-search.patch
      ./patches/caelestia-shell-lock-privacy.patch
    ];
  });
in
{
  imports = [
    ./modules/local-settings.nix
    ./modules/gpu.nix
    ./modules/auto-sync.nix
    ./modules/sunshine.nix
  ];

  boot.loader.systemd-boot.enable = true;
  boot.loader.systemd-boot.configurationLimit = 3;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.supportedFilesystems = [ "ntfs" ];

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  networking.hostName = lib.mkDefault "ducke";
  networking.networkmanager.enable = true;
  networking.firewall = {
    enable = true;
    checkReversePath = "loose";
    trustedInterfaces = [ "tailscale0" ];
    allowedTCPPorts = [ 21118 7110 8090 8189 ];
    allowedUDPPorts = [ 21118 8189 ];
  };

  # Habilita o serviço Tailscale
  services.tailscale.enable = true;
  time.timeZone = local.timeZone;

  # Habilita execução de binários não-nix pré-compilados
  programs.nix-ld.enable = true;

  i18n.defaultLocale = local.locale;
  i18n.extraLocaleSettings = lib.genAttrs [
    "LC_ADDRESS"
    "LC_IDENTIFICATION"
    "LC_MEASUREMENT"
    "LC_MONETARY"
    "LC_NAME"
    "LC_NUMERIC"
    "LC_PAPER"
    "LC_TELEPHONE"
    "LC_TIME"
  ] (_: local.locale);

  services.xserver.xkb.layout = local.xkbLayout;
  console.keyMap = local.consoleKeyMap;

  # Ativa o NumLock nos TTYs/consoles virtuais durante a inicialização
  systemd.services.numLockOnTty = {
    description = "Ativar NumLock nos TTYs";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = pkgs.writeShellScript "numlock-on-tty" ''
        for tty in /dev/tty[1-6]; do
          ${pkgs.kbd}/bin/setleds -D +num < "$tty" 2>/dev/null || true
        done
      '';
      Type = "oneshot";
    };
  };

  users.users = lib.listToAttrs (map (account: {
    name = account.username;
    value = {
      isNormalUser = true;
      description = account.fullName;
      home = account.homeDirectory;
      extraGroups =
        (if account.primary then
          [ "networkmanager" "wheel" "i2c" "docker" "uinput" "input" "libvirtd" "kvm" ]
        else
          [ "input" "uinput" ])
        ++ account.extraGroups;
      shell = pkgs.fish;
    } // lib.optionalAttrs account.passwordless {
      hashedPassword = "";
    } // lib.optionalAttrs (account.passwordFile != null) {
      hashedPasswordFile = account.passwordFile;
    };
  }) local.accounts);

  programs.fish.enable = true;

  nixpkgs.config.allowUnfree = true;
  nix = {
    settings = {
      experimental-features = [ "nix-command" "flakes" ];
      auto-optimise-store = true;
    };
    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 7d";
    };
  };

  # Sessão Wayland com integração systemd; o Caelestia é iniciado pelo Hyprland.
  programs.hyprland = {
    enable = true;
    withUWSM = true;
    xwayland.enable = true;
  };
  programs.hyprlock.enable = true;

  # Evita que a terminação de um processo filho por OOM encerre toda a sessão do Hyprland
  systemd.user.services."wayland-wm@" = {
    serviceConfig = {
      OOMPolicy = "continue";
    };
  };

  # Swap comprimido em RAM (zram) com 100% do tamanho da memória RAM
  zramSwap = {
    enable = true;
    memoryPercent = 100;
    algorithm = "zstd";
    priority = 10;
  };

  programs.dconf.enable = true;
  programs.steam = {
    enable = true;
    remotePlay.openFirewall = true;
    dedicatedServer.openFirewall = true;
    localNetworkGameTransfers.openFirewall = true;
  };
  # Perfil de desempenho e telemetria para jogos (Steam/Proton).
  programs.gamemode.enable = true;

  # Gravador de tela acelerado por GPU (utilizado pelo Caelestia Shell)
  # Configura wrappers com cap_sys_admin para capturar a tela via KMS sem necessitar de root/pkexec
  programs.gpu-screen-recorder.enable = true;

  security.polkit.enable = true;
  services.gvfs.enable = true;
  services.udisks2.enable = true;
  services.upower.enable = true;
  services.power-profiles-daemon.enable = true;

  # Habilita o daemon GNOME Keyring e integração PAM para desbloqueio automático no login
  services.gnome.gnome-keyring.enable = true;
  programs.seahorse.enable = true;
  security.pam.services.sddm.enableGnomeKeyring = true;
  security.pam.services.login.enableGnomeKeyring = true;
  security.pam.services.hyprlock.enableGnomeKeyring = true;
  services.pipewire = {
    enable = true;
    pulse.enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
  };
  hardware.i2c.enable = true;

  # Virtualização, KVM/QEMU, Libvirt e Docker
  virtualisation = {
    docker = {
      enable = true;
      autoPrune = {
        enable = true;
        dates = "weekly";
      };
    };
    libvirtd = {
      enable = true;
      qemu = {
        package = pkgs.qemu_kvm;
        runAsRoot = true;
        swtpm.enable = true;
      };
    };
    spiceUSBRedirection.enable = true;
  };

  programs.virt-manager.enable = true;

  # Desativação completa de suspensão, hibernação e sleep no nível do sistema
  systemd.targets.sleep.enable = false;
  systemd.targets.suspend.enable = false;
  systemd.targets.hibernate.enable = false;
  systemd.targets.hybrid-sleep.enable = false;

  # Desativa ações automáticas de economia de energia e suspensão do systemd-logind
  services.logind.settings.Login = {
    HandleSuspendKey = "ignore";
    HandleHibernateKey = "ignore";
    HandleLidSwitch = "ignore";
    HandleLidSwitchExternalPower = "ignore";
    HandleLidSwitchDocked = "ignore";
    IdleAction = "ignore";
  };

  # Habilita suporte a Bluetooth
  hardware.bluetooth = {
    enable = true;
    powerOnBoot = true;
    settings = {
      General = {
        Experimental = true;
        FastConnectable = true;
      };
      Policy = {
        AutoEnable = "true";
      };
    };
  };
  services.blueman.enable = true;

  # Servidor OpenSSH (sshd) — acessível apenas via Tailscale (tailscale0 em trustedInterfaces)
  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = true;
      PermitRootLogin = "no";
    };
    openFirewall = false;
  };


  xdg.portal = {
    enable = true;
    extraPortals = [
      pkgs.kdePackages.xdg-desktop-portal-kde
      pkgs.xdg-desktop-portal-gtk
    ];
    config = {
      common = {
        default = [ "gtk" ];
      };
      hyprland = {
        default = [ "hyprland" "gtk" ];
        "org.freedesktop.impl.portal.FileChooser" = [ "kde" ];
      };
    };
  };

  services.displayManager = {
    sddm = {
      enable = true;
      # GPU NVIDIA pura sobrescreve para false em modules/gpu.nix (greeter X11).
      wayland.enable = lib.mkDefault true;
      theme = "sddm-astronaut-theme";
      extraPackages = with pkgs.kdePackages; [
        qtsvg
        qtmultimedia
        qtvirtualkeyboard
      ];
    };
    autoLogin = {
      enable = lib.length local.accounts < 2;
      user = local.username;
    };
    defaultSession = "hyprland-uwsm";
  };

  # Conta sem senha entra no SDDM. SSH, su e sudo seguem recusando senha vazia.
  security.pam.services.sddm.allowNullPassword =
    lib.any (account: account.passwordless) local.accounts;

  environment.systemPackages = with pkgs; [
    wacli
    hyprpolkitagent
    mangohud
    gitFull
    gh
    libsecret
    wget
    curl
    efibootmgr
    docker-compose
    kitty
    fish
    fastfetch
    wl-clipboard
    fuzzel
    grim
    slurp
    swappy
    pavucontrol
    brightnessctl
    ddcutil
    playerctl
    networkmanagerapplet
    material-symbols
    nerd-fonts.caskaydia-cove
    bibata-cursors
    sddm-astronaut
    cloudflared
    android-tools
    virt-viewer
    spice
    spice-gtk
    spice-protocol
    virtio-win
    qbittorrent
    caelestiaShell
    # Os atalhos Super+L e Super+Space usam o executável `caelestia`.
    # `with-cli` fornece o shell, mas não instala esse cliente de controle.
    caelestiaCli
    (pkgs.writeShellScriptBin "rebuild" ''
      if [ ! -f "''${DUCKE_REPO:-}/flake.nix" ] && [ -f "$HOME/duckeos/flake.nix" ]; then
        export DUCKE_REPO="$HOME/duckeos"
      fi
      for p in "$DUCKE_REPO/scripts/rebuild.sh" "$HOME/duckeos/scripts/rebuild.sh" "$HOME/ducke/scripts/rebuild.sh" "$HOME/DuckeOS/scripts/rebuild.sh" "$HOME/nixos/scripts/rebuild.sh" "$HOME/.config/scripts/rebuild.sh"; do
        if [ -f "$p" ]; then
          exec bash "$p" "$@"
        fi
      done
      echo "❌ Script de rebuild não encontrado; confira ducke.local.repositoryDirectory." >&2
      exit 1
    '')
    (pkgs.writeShellScriptBin "ducke" ''
      export PATH="${lib.makeBinPath [ pkgs.gum pkgs.jq pkgs.mkpasswd pkgs.nix ]}:$PATH"
      if [ ! -f "''${DUCKE_REPO:-}/flake.nix" ] && [ -f "$HOME/duckeos/flake.nix" ]; then
        export DUCKE_REPO="$HOME/duckeos"
      fi
      for p in "$DUCKE_REPO/scripts/ducke-user.sh" "$HOME/duckeos/scripts/ducke-user.sh" "$HOME/ducke/scripts/ducke-user.sh" "$HOME/DuckeOS/scripts/ducke-user.sh" "$HOME/nixos/scripts/ducke-user.sh" "$HOME/.config/scripts/ducke-user.sh"; do
        if [ -f "$p" ]; then
          exec bash "$p" "$@"
        fi
      done
      echo "Script de contas não encontrado; confira ducke.local.repositoryDirectory." >&2
      exit 1
    '')
  ];

  # Serviço do Cloudflare Tunnel (Inicia automaticamente apenas se o arquivo de token existir)
  systemd.services.cloudflared = {
    description = "Cloudflare Tunnel Daemon";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    unitConfig = {
      ConditionPathExists = [
        "|/etc/cloudflared.env"
        "|${local.homeDirectory}/.config/cloudflared/tunnel.env"
      ];
    };
    serviceConfig = {
      EnvironmentFile = [
        "-/etc/cloudflared.env"
        "-${local.homeDirectory}/.config/cloudflared/tunnel.env"
      ];
      ExecStart = "${pkgs.cloudflared}/bin/cloudflared tunnel --no-autoupdate run";
      Restart = "always";
      RestartSec = "10s";
    };
  };

  fonts = {
    packages = with pkgs; [
      material-symbols
      nerd-fonts.caskaydia-cove
      inputs.apple-fonts.packages.${pkgs.stdenv.hostPlatform.system}.sf-pro
      inputs.apple-fonts.packages.${pkgs.stdenv.hostPlatform.system}.sf-mono-nerd
    ];
    fontconfig = {
      enable = true;
      defaultFonts = {
        sansSerif = [ "SF Pro Display" "SF Pro Text" "DejaVu Sans" ];
        serif = [ "New York" "DejaVu Serif" ];
        monospace = [ "SF Mono" "CaskaydiaCove Nerd Font" "monospace" ];
        emoji = [ "Noto Color Emoji" ];
      };
    };
  };

  environment.sessionVariables = {
    XCURSOR_THEME = "Bibata-Modern-Ice";
    XCURSOR_SIZE = "24";
    HYPRCURSOR_THEME = "Bibata-Modern-Ice";
    HYPRCURSOR_SIZE = "24";
    TERMINAL = "kitty";
    DUCKE_REPO = local.repositoryDirectory;
    NIXOS_OZONE_WL = "1";
    ELECTRON_OZONE_PLATFORM_HINT = "auto";
  };

  system.stateVersion = "26.05";
}
