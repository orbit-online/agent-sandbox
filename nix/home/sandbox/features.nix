{
  lib,
  config,
  sl,
  launcherName,
  ...
}:
let
  inherit (lib) mkOption types;
  ids = sl.idsOf launcherName;
  on = lib.filterAttrs (_: f: f.enable) config.features;
  # The window, the environment doc and the memo store show it on one line
  line = s: builtins.match ".*[[:cntrl:]].*" s == null;
in
{
  options.features = mkOption {
    type = types.submodule { freeformType = types.attrsOf (types.submodule sl.feature); };
    default = { };
    example = lib.literalExpression ''
      {
        kvm.enable = true;
        notes = {
          enable = true;
          description = "The notes folder, read-only, and its sync socket on request";
          permissions = {
            mounts."/home/alice/notes" = { };
            sockets.notes-sync = { description = "Sync the notes"; path = "$XDG_RUNTIME_DIR/notes-sync.sock"; };
          };
        };
      }
    '';
    description = ''
      Features: each bundles entries of `permissions` behind `enable`, with a `description` and a `note` that the
      Permissions window and the environment doc of the sandbox (`/etc/claude/environment.md` for Claude Desktop) show
      while it is on. The module brings `notifications` and `open-uri`, which follow `permissions.network.enable`
      unless set, and `kvm`, `audio`, `gpu`, `cuda`, `tray`, `keep-awake` and `request-send`, which are off by default.
      Add your own by name, with a body of `permissions` options of the launcher.

      `open-uri` lets the sandbox call the OpenURI portal. `xdg-open` and the links of the app go through it, and the
      host opens the URI, a link in its browser. Any process in the sandbox can choose that URI, so the feature is a
      way to send data out, with the network off too. While it is off, `xdg-open` fails and says why.

      `notifications` lets the sandbox call the notification portal, which the notifications of the app and
      `notify-send` go through. Any process in the sandbox can choose what a notification contains, and the
      notification server of the host may fetch what it refers to: another way to send data out. While it is off,
      posting a notification is refused.

      `tray` is a way to send data out as well: the desktop shows what the tray item of the app hands it, and no rule
      of the D-Bus proxy filters that.

      Turning `open-uri`, `notifications` or `tray` on with `permissions.network.enable` off leaves that way out open
      on a launcher that otherwise has no network.

      `gpu` binds `/dev/dri`, primary and render nodes, and where they exist `/dev/nvidiactl`, `/dev/nvidia0` and
      `/dev/nvidia-modeset`: the ioctl interfaces of the GPU drivers of the host, among the largest in the kernel,
      within reach of everything in the sandbox, so a driver bug is a way out. Without it the app renders in software,
      with no WebGL. For less, leave it off and list the nodes you want in `permissions.devices`.

      `cuda` adds `/dev/nvidia-uvm` where it exists, which CUDA opens at `cuInit` beside the nodes `gpu` binds, and
      needs `gpu` on: the ioctl interface of the unified memory driver, one more way out.
    '';
  };
  options.build.features = mkOption {
    type = types.raw;
    internal = true;
    visible = false;
    readOnly = true;
    default = lib.mapAttrsToList (name: f: {
      inherit name;
      inherit (f) description note;
    }) on;
  };

  config = {
    features = {
      kvm = {
        description = "/dev/kvm, for VMs and NixOS tests in the sandbox";
        note = "Exposes the KVM interface of the host kernel: a KVM bug is a way out of the sandbox.";
        permissions.devices."/dev/kvm" = { };
      };
      # /dev/dri and the drivers come with the gpu of nixpak
      gpu = {
        description = "/dev/dri and the host's graphics drivers, and NVIDIA's device nodes where they exist";
        note = "Exposes the ioctl interfaces of the host's GPU drivers: a driver bug is a way out of the sandbox.";
        permissions.devices = {
          "/dev/nvidiactl" = { };
          "/dev/nvidia0" = { };
          "/dev/nvidia-modeset" = { };
        };
      };
      # Without nvidia-uvm, cuInit fails (CUDA_ERROR_UNKNOWN). nvidia-uvm-tools serves only the unified memory
      # counters of profilers
      cuda = {
        description = "NVIDIA's /dev/nvidia-uvm where it exists, for CUDA beside the gpu feature";
        note = "Exposes the ioctl interface of NVIDIA's unified memory driver: a driver bug is a way out of the sandbox.";
        permissions.devices."/dev/nvidia-uvm" = { };
      };
      # No body: its sockets are in $XDG_RUNTIME_DIR, which is known at launch alone, so nixpak binds them
      audio = {
        description = "The PipeWire and PulseAudio sockets of the session, and /etc/alsa";
        note = "Unmediated access: microphone, camera and screen-cast streams included.";
      };
      keep-awake = {
        description = "Lets the app keep the machine awake while a session works, through PowerManagement's Inhibit on the session bus";
        # PowerDevil (Plasma 6.6, daemon/powerdevilpolicyagent.cpp) releases any cookie for any caller, from one
        # counter. The proxy filters by method and path and tracks no cookies
        note = "UnInhibit takes a cookie, and Plasma releases any cookie for any caller: a process in the sandbox can drop the holds of other apps.";
        # All that the power save blocker of Chromium calls
        permissions.bus."org.freedesktop.PowerManagement".call = [
          "org.freedesktop.PowerManagement.Inhibit.Inhibit@/org/freedesktop/PowerManagement/Inhibit"
          "org.freedesktop.PowerManagement.Inhibit.UnInhibit@/org/freedesktop/PowerManagement/Inhibit"
        ];
      };
    };
    permissions = lib.mkMerge (
      lib.mapAttrsToList (_: f: lib.mkIf f.enable f.permissions) config.features
    );
    build.assertions = [
      {
        assertion = !config.features.cuda.enable || config.features.gpu.enable;
        message = "${ids.opt}features.cuda: needs features.gpu, which brings the drivers and NVIDIA's nodes CUDA opens";
      }
    ]
    ++ lib.mapAttrsToList (name: f: {
      assertion =
        builtins.match "[A-Za-z0-9][A-Za-z0-9-]*" name != null
        && builtins.match "[[:space:]]*" f.description == null
        && line f.description
        && line f.note;
      message = "${ids.opt}features.${name}: a name of letters, digits and -, a description of one line, and a note of one line or none";
    }) on;
  };
}
