{
  lib,
  pkgs,
  config,
  osConfig,
  sl,
  launcherName,
  ...
}:
let
  ids = sl.idsOf launcherName;
  app = sl.app.name;
  mode = config.permissions.journal;
  inside = mode != "host";
  sockets = "${app}-journald.socket ${app}-journald-dev-log.socket";
in
{
  options.permissions.journal = lib.mkOption {
    type = lib.types.enum [
      "host"
      "sandbox"
      "volatile"
    ];
    default = "host";
    description = ''
      The journal of the sandbox.

      - `host`: the journald namespace `<app>[-<name>]_sandbox` of the host takes what the sandbox logs and the output
        of the app. The sandbox reads it, and the namespace of the launcher, `<app>[-<name>]`, which it can't write.
        journald of the host stamps every entry with the hostname, machine id and boot id of the host.
      - `sandbox`: a journald in the sandbox, the unit `${app}-journald` of the systemd --user there, keeps it in
        `journal/` of the state dir, mounted at `/var/log/journal`. The sandbox writes those files as it likes: read
        them on the host as you would any file it wrote. No journal of the host reaches the sandbox. The output of the
        app goes there as `<app>[-<name>]`, copied by `app-log` in the sandbox, which holds up to 256 KiB that
        journald hasn't taken yet, what the app prints before it listens among it, and leaves out what comes beyond.
      - `volatile`: as `sandbox`, with the journal in the `/run` of the sandbox, gone when it ends.

      The journald of `sandbox` and `volatile` bounds its size by `/etc/systemd/journald.conf.d/size.conf`, an entry of
      `files` to replace or extend by its path (journald.conf(5)).

      The launcher logs to `<app>[-<name>]` in every mode.
    '';
  };

  config = lib.mkMerge [
    {
      build.sandboxJournal = if mode == "host" then ids.sandboxJournal else null;
      build.appLog = inside;
    }
    (lib.mkIf (mode == "host") {
      build.nixpak = [
        {
          # After the /dev of nixpak
          bubblewrap.bind.dev = [
            [
              "/run/systemd/journal.${ids.sandboxJournal}/dev-log"
              "/dev/log"
            ]
          ];
          # Where sd-journal and systemd-cat look. None of the sockets of the host-side journal
          bubblewrap.bind.ro = [
            [
              "/run/systemd/journal.${ids.sandboxJournal}/socket"
              "/run/systemd/journal/socket"
            ]
            [
              "/run/systemd/journal.${ids.sandboxJournal}/stdout"
              "/run/systemd/journal/stdout"
            ]
          ];
        }
      ];
    })
    (lib.mkIf inside {
      files."/etc/systemd/journald.conf".text = ''
        [Journal]
        Storage=${if mode == "sandbox" then "persistent" else "volatile"}
      '';
      files."/etc/systemd/journald.conf.d/size.conf".text = lib.mkDefault ''
        [Journal]
        SystemMaxUse=128M
        RuntimeMaxUse=16M
      '';
      build.userUnits = {
        "${app}-journald.socket" = ''
          [Unit]
          Description=Journal sockets of the sandbox
          [Socket]
          ListenDatagram=/run/systemd/journal/socket
          ListenStream=/run/systemd/journal/stdout
          SocketMode=0666
          PassCredentials=yes
          Timestamping=us
          Service=${app}-journald.service
        '';
        "${app}-journald-dev-log.socket" = ''
          [Unit]
          Description=Syslog socket of the journal of the sandbox
          [Socket]
          ListenDatagram=/run/systemd/journal/dev-log
          SocketMode=0666
          PassCredentials=yes
          Timestamping=us
          Symlinks=/dev/log
          Service=${app}-journald.service
        '';
        # journald moves from /run to /var/log/journal only when asked, and the call for it, FlushToVar, takes uid 0
        "${app}-journald.service" = ''
          [Unit]
          Description=Journal of the sandbox
          Requires=${sockets}
          After=${sockets}
          [Service]
          Type=notify
          Sockets=${sockets}
          ExecStart=${osConfig.systemd.package}/lib/systemd/systemd-journald
        ''
        + lib.optionalString (mode == "sandbox") ''
          ExecStartPost=${lib.getExe' pkgs.coreutils "kill"} -USR1 $MAINPID
        '';
      };
    })
    (lib.mkIf (mode == "sandbox") {
      permissions.mounts."/var/log/journal" = {
        src = lib.mkDefault "${ids.stateDir}/journal";
        rw = lib.mkDefault true;
        missing = lib.mkDefault "create";
      };
      build.coreMounts = [ "/var/log/journal" ];
    })
  ];
}
