{ lib, pkgs, ... }:
let
  inherit (lib) mkOption types;
in
{
  imports = [
    ./permissions-broker.nix
    ./permissions-checks.nix
  ];

  options = {
    permissions = {
      broker.enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Run the permissions broker (`docs/permissions.md`), which grants the sandbox outside access while it runs,
          asking the user each time. Binds its grant directory read-only at `/run/permissions`, with the socket
          requests go to, and adds the `permissions` MCP server to {option}`mcpServers`, which the app hands its agents.
        '';
      };
      broker.totp = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Allow grants with an authenticator code through the permissions MCP server.
          See `docs/permissions.md` for host enrollment and the trust this gives the agent.
        '';
      };
      commands = mkOption {
        type = types.attrsOf (
          types.submodule {
            options = {
              description = mkOption {
                type = types.str;
                description = "What a grant of the capability lets the agent do, for the agent: the descriptions of the MCP tools name it.";
              };
              consent.title = mkOption {
                type = types.str;
                default = "";
                example = "control the Windows VM";
                description = ''
                  For the user: a short phrase completing "<agent> wants to …", which the notification follows with
                  the bounding values and the lease. Required, one line of at most 80 characters.
                '';
              };
              bounding = mkOption {
                type = types.attrsOf (pkgs.formats.json { }).type;
                default = { };
                description = ''
                  Bounding arguments, shared by every command, as JSON Schema (`docs/permissions.md`): a grant fixes
                  their values. One may take `instances`, a glob with one `*` whose matches are its values. Only the
                  keywords of the schema subset of the broker: any other fails an assertion.
                '';
              };
              exclusive = mkOption {
                type = types.bool;
                default = false;
                description = "Whether an instance may be granted to one launcher at a time.";
              };
              commands = mkOption {
                type = types.attrsOf (
                  types.submodule {
                    options = {
                      description = mkOption {
                        type = types.str;
                        description = "What the command does, for the agent: its MCP tool's description.";
                      };
                      consent = mkOption {
                        type = types.str;
                        default = "";
                        example = "Take screenshots";
                        description = ''
                          For the user: what the command lets the agent do, in plain words for someone non-technical,
                          without ranges ("Take screenshots"). The consent shows it on a line, commands with the
                          same phrase on one line, marked unrestricted when a free argument takes any text. Required,
                          one line of at most 80 characters.
                        '';
                      };
                      arguments = mkOption {
                        type = types.attrsOf (pkgs.formats.json { }).type;
                        default = { };
                        description = "Free arguments, as JSON Schema, each with a description: a grant covers any value they allow. Only the keywords of the schema subset of the broker (`docs/permissions.md`): any other fails an assertion.";
                      };
                      result = mkOption {
                        type = types.str;
                        default = "text";
                        description = "What it prints: `text`, or an image MIME type.";
                      };
                      run = mkOption {
                        type = types.listOf types.str;
                        description = "What runs on the host per call, with the call as JSON on stdin.";
                      };
                      timeout = mkOption {
                        type = types.str;
                        default = "PT1M";
                        description = "How long a call may run, as an ISO 8601 duration.";
                      };
                      maxValidity = mkOption {
                        type = types.nullOr types.str;
                        default = null;
                        description = "The longest validity a call is told, for commands issuing credentials.";
                      };
                    };
                  }
                );
                description = "The commands, by name: the agent sees each as the tool `<capability>_<command>`.";
              };
            };
          }
        );
        default = { };
        description = ''
          Host commands (`docs/permissions.md`): scripts run on the host per call, under a grant of their capability
          that the user gives or a standing grant. The `permissions` MCP server lists them from its start.
        '';
      };
      sockets = mkOption {
        type = types.attrsOf (
          types.submodule {
            options = {
              description = mkOption {
                type = types.str;
                description = "What a grant of the socket lets the agent do, for the consent.";
              };
              path = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = "The socket on the host, a clean path from `/`, `$XDG_RUNTIME_DIR` or `~/`, which the broker expands, and with no other variable; null with an instances glob.";
              };
              bounding = mkOption {
                type = types.attrsOf (pkgs.formats.json { }).type;
                default = { };
                description = ''
                  Without `path`, one bounding argument, a described string with `instances`: a glob with one `*`
                  whose matches are the sockets, each an instance reachable at its own address.
                '';
              };
              grantedBy = mkOption {
                type = types.nullOr types.str;
                default = null;
                example = "windows-vm";
                description = ''
                  A capability of `permissions.commands` whose grant also opens the socket, for the same bounding
                  values, for a socket that reaches no more than those commands do. The socket then has no grant of
                  its own, and the bounding arguments of the capability must have the names of those of the socket.
                  A request for the socket asks for that capability, and the grant names the address of the socket.
                '';
              };
            };
          }
        );
        default = { };
        example = lib.literalExpression ''{ ssh-agent = { description = "Sign with the keys in the host's SSH agent"; path = "$XDG_RUNTIME_DIR/ssh-agent.sock"; }; }'';
        description = ''
          Host sockets (`docs/permissions.md`): each reachable inside at `/run/permissions/sockets/<name>` (or
          `sockets/<name>/<instance>`) while a grant covers it, the broker copying bytes to the host socket. The
          service sees the broker as its peer, the host user unsandboxed: declare only sockets that authorize nothing by
          their peer. Never a D-Bus bus, `$XDG_RUNTIME_DIR` as a whole, or the launchers' own sockets.
        '';
      };
      grants = mkOption {
        type = types.attrsOf (
          types.submodule (
            { name, ... }:
            {
              options = {
                enable = mkOption {
                  type = types.bool;
                  default = true;
                  description = "Give the grant.";
                };
                capability = mkOption {
                  type = types.str;
                  default = name;
                  defaultText = lib.literalExpression "<name>";
                  description = "A capability of `permissions.commands` or `permissions.sockets`, or `port`.";
                };
                params = mkOption {
                  type = (pkgs.formats.json { }).type;
                  default = { };
                  description = "Values of the bounding arguments of the capability, by name, each one its schema takes. A request or call with exactly these gets the grant.";
                };
              };
            }
          )
        );
        default = { };
        example = lib.literalExpression ''
          {
            windows-vm.params.vm = "win11";
            dev-server = { capability = "port"; params = { protocol = "tcp"; port = 3000; }; };
          }
        '';
        description = ''
          Standing grants, by a name of your choosing, which is the capability unless `capability` names another. The
          broker grants them at every start, without asking, in the order of their names, and skips one whose
          instance isn't there. A grant the capability doesn't take, or two of the same capability and params, stop
          the broker; an assertion catches both, except a value against a `pattern`. Revoked or released, a standing
          grant stays ended until the broker starts again. Host command calls under it run without asking, told their
          `maxValidity`. A `port` grant (`protocol` `tcp` or `udp`, `port`) lets the host reach that port of the
          sandbox (over UDP only from a connected socket: an unconnected `sendto` gets no reply). No folders: what
          should always be there is a bind (`permissions.mounts`).
        '';
      };
      folders = mkOption {
        type = types.attrsOf (
          types.submodule {
            options = {
              enable = mkOption {
                type = types.bool;
                default = true;
                description = "Let the sandbox ask for the folder.";
              };
              rw = mkOption {
                type = types.bool;
                default = false;
                description = "Whether it may be granted read-write.";
              };
            };
          }
        );
        default = { };
        example = lib.literalExpression ''{ "/home/alice/notes".rw = true; "/home/alice/src/*/docs" = { }; }'';
        description = ''
          Host folders the sandbox may ask for while it runs, keyed by their path, each it or a folder beneath it, as
          the broker's `folders/folder` capability: one is mounted under `/run/permissions` once the user allows it.
          A clean absolute path, which may hold one `*` for any part of one name but a leading dot
          (`/home/alice/src/*/docs`); where two match, the longest match decides `rw`, then one without a `*`, then
          a read-only one.
          Never the launchers' state directories or `$XDG_RUNTIME_DIR`, nor a folder holding one. The broker follows no
          link: one before the last name of the path asked for fails the grant, one at the last name is granted as the
          link, which the sandbox resolves itself.
        '';
      };
    };
  };
}
