# The `office` application set: as close as possible to the work desktop (Debian image, Plasma).
# Differences by design: Xfce instead of Plasma, Thunar instead of Dolphin, Evince for PDFs.
{ config, lib, pkgs, ... }:

let
  cfg = config.windbreak.apps.office;
  # work/element/config.json: the lab's Matrix server, no end-to-end encryption to set up, no
  # analytics, bug reports, integrations or map server.
  elementConfig = pkgs.writeText "element-config.json" (builtins.toJSON {
    default_server_config."m.homeserver" = {
      base_url = "https://matrix.wewindemo.com";
      server_name = "matrix.wewindemo.com";
    };
    disable_custom_urls = true;
    disable_guests = true;
    "io.element.e2ee" = {
      default = false;
      force_disable = true;
    };
    posthog = null;
    bug_report_endpoint_url = null;
    integrations_ui_url = null;
    integrations_rest_url = null;
    integrations_widgets_urls = [ ];
    map_style_url = null;
    update_base_url = null;
    setting_defaults = {
      "RustCrypto.staged_rollout_percent" = 60;
      "UIFeature.feedback" = false;
    };
  });
  # Element runs WITH its sandbox (no --no-sandbox, the Debian image's workaround). No GPU: skip
  # the GPU process, which would only fail and restart.
  element = pkgs.element-desktop.override {
    commandLineArgs = "--disable-gpu --config ${elementConfig}";
  };
  # nixos-26.11 at the flake's pin ships a nextcloud-client that does not compile against Qt 6.12
  # (asyncimageresponse.cpp misses <QFileInfo>); Hydra has no build of it. Drop this override once
  # nixpkgs builds it.
  nextcloud = pkgs.nextcloud-client.overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      sed -i '1i #include <QFileInfo>' src/gui/tray/asyncimageresponse.cpp
    '';
  });
  # Evince keeps a store reference to appstream (a build-time tool) and through it to ImageMagick and
  # its curl program. Nothing uses it at run time: drop it, so the image has no curl in its closure.
  evince = pkgs.evince.overrideAttrs (old: {
    nativeBuildInputs = old.nativeBuildInputs ++ [ pkgs.removeReferencesTo ];
    postFixup = (old.postFixup or "") + ''
      find "$out" -type f -exec remove-references-to -t ${pkgs.appstream} '{}' +
    '';
  });
  # VLC without samba (its smbclient and rpcclient) and without libbluray's Java: no network
  # file-share client in the closure, no JRE for discs.
  vlc = pkgs.vlc.override {
    samba = pkgs.emptyDirectory;
    libbluray-full = pkgs.libbluray;
  };
  libreoffice = pkgs.libreoffice;
  xcuDefaults = pkgs.runCommand "windbreak-xcu-defaults" { } ''
    install -D -m755 ${../../pkgs/windbreak-session/windbreak-xcu-defaults} $out/bin/windbreak-xcu-defaults
    substituteInPlace $out/bin/windbreak-xcu-defaults --replace-fail '#!/usr/bin/env python3' '#!${pkgs.python3}/bin/python3'
  '';
  officeFiles = {
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document" = "writer.desktop";
    "application/msword" = "writer.desktop";
    "application/vnd.oasis.opendocument.text" = "writer.desktop";
    "application/rtf" = "writer.desktop";
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" = "calc.desktop";
    "application/vnd.ms-excel" = "calc.desktop";
    "application/vnd.oasis.opendocument.spreadsheet" = "calc.desktop";
    "text/csv" = "calc.desktop";
    "application/vnd.openxmlformats-officedocument.presentationml.presentation" = "impress.desktop";
    "application/vnd.ms-powerpoint" = "impress.desktop";
    "application/vnd.oasis.opendocument.presentation" = "impress.desktop";
  };
in
{
  options.windbreak.apps.office = {
    enable = lib.mkEnableOption "the office application set";
    autoSaveMinutes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1;
      description = "LibreOffice's AutoRecovery interval, in minutes: what a user can lose of a document they never saved.";
    };
  };

  config = lib.mkIf cfg.enable {
    # The taskbar order the owner fixed: file manager, Firefox, Element, Nextcloud, VLC.
    windbreak.desktop.launchers = [
      "thunar.desktop"
      "firefox-esr.desktop"
      "element-desktop.desktop"
      "com.nextcloud.desktopclient.nextcloud.desktop"
      "vlc.desktop"
    ];
    windbreak.desktop.favorites = config.windbreak.desktop.launchers ++ [
      "writer.desktop"
      "calc.desktop"
      "impress.desktop"
      "org.gnome.Evince.desktop"
      "org.xfce.mousepad.desktop"
      "org.xfce.ristretto.desktop"
    ];
    # Writer, Calc and Impress only: no Base, Draw, Math or Start Center in the menus.
    windbreak.desktop.hiddenLaunchers = map (name: "${libreoffice}/share/applications/${name}.desktop") [
      "base"
      "draw"
      "math"
      "startcenter"
      "xsltfilter"
    ] ++ [ "${evince}/share/applications/org.gnome.Evince-previewer.desktop" ];
    # The panel and menu show a folder, not Thunar's own cabinet logo.
    windbreak.desktop.iconOverrides."thunar.desktop" = {
      source = "${pkgs.thunar}/share/applications/thunar.desktop";
      icon = "folder";
    };
    # What today's image gets from the Nextcloud package: the client starts with the session.
    windbreak.desktop.autostart."com.nextcloud.desktopclient.nextcloud" = ''
      [Desktop Entry]
      Type=Application
      Name=Nextcloud
      Exec=nextcloud --background
      Icon=Nextcloud
      Terminal=false
      X-GNOME-Autostart-enabled=true
    '';

    # No tip of the day and no OpenCL, on a home that has no profile yet. The "Welcome to LibreOffice!"
    # dialog of a new profile is NOT suppressed by these keys (observed): README, known limits.
    # AutoRecovery on, every minute: a document that is open and changed has a recovery copy in the
    # profile (`backup/`) at most a minute old, which the Document Recovery window offers at the
    # next start. Nothing else saves a Writer that is not a session-manager client when the session
    # ends (README, "Unsaved work"). The merge adds what a profile lacks and leaves the user's own
    # choices, so a home from an older image gets it too.
    windbreak.desktop.hooks.preStart = ''
      ${xcuDefaults}/bin/windbreak-xcu-defaults "$HOME/.config/libreoffice/4/user/registrymodifications.xcu" \
        /org.openoffice.Office.Common/Misc:FirstRun=false \
        /org.openoffice.Office.Common/Misc:ShowTipOfTheDay=false \
        /org.openoffice.Setup/Office:ooSetupInstCompleted=true \
        /org.openoffice.Setup/Product:ooSetupLastVersion=${lib.versions.majorMinor libreoffice.version} \
        /org.openoffice.Office.Common/Misc:UseOpenCL=false \
        /org.openoffice.Office.Recovery/AutoSave:Enabled=true \
        /org.openoffice.Office.Recovery/AutoSave:TimeIntervall=${toString cfg.autoSaveMinutes}
    '';

    environment.systemPackages = [
      libreoffice
      element
      nextcloud
      vlc
      evince
    ];

    # work/firefox/policies.json, as the NixOS module's policies.
    programs.firefox = {
      enable = true;
      package = pkgs.firefox-esr;
      policies = {
        Handlers.schemes."io.element.desktop" = {
          action = "useSystemDefault";
          ask = false;
        };
        DisableAppUpdate = true;
        DisableTelemetry = true;
        DisableFirefoxStudies = true;
        DontCheckDefaultBrowser = true;
        CaptivePortal = false;
        NetworkPrediction = false;
        SearchSuggestEnabled = false;
        DNSOverHTTPS = {
          Enabled = false;
          Locked = true;
        };
        OverrideFirstRunPage = "";
        OverridePostUpdatePage = "";
        FirefoxHome = {
          SponsoredTopSites = false;
          SponsoredPocket = false;
          Pocket = false;
          Snippets = false;
          Locked = false;
        };
        UserMessaging = {
          WhatsNew = false;
          ExtensionRecommendations = false;
          FeatureRecommendations = false;
          UrlbarInterventions = false;
          SkipOnboarding = true;
          MoreFromMozilla = false;
          Locked = false;
        };
      };
    };

    xdg.mime.defaultApplications = officeFiles // {
      "application/pdf" = "org.gnome.Evince.desktop";
      "x-scheme-handler/http" = "firefox-esr.desktop";
      "x-scheme-handler/https" = "firefox-esr.desktop";
      "text/html" = "firefox-esr.desktop";
      "inode/directory" = "thunar.desktop";
      "x-scheme-handler/io.element.desktop" = "element-desktop.desktop";
    };
  };
}
