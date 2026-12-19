# The first launch of a sandbox whose state is where it was kept before, $XDG_DATA_HOME/<sandbox>. Pulled in by paseo.nix
# ahead of the first launch of paseo-work, whose helpers it uses, and leaves that sandbox stopped.
{ nodes, ... }:
let
  conf = nodes.workstation.home-manager.users.alice.agent-sandbox.paseo.launchers.work.build.launcherConfig;
  old = "${dirOf (dirOf conf.stateDir)}/${baseNameOf conf.stateDir}";
in
''
  with subtest("A first launch moves the state from where it was kept before, home and store with it, and removes tmp-scratchpad"):
      old, new = "${old}", "${conf.stateDir}"
      workstation.fail(f"test -e {new}")
      as_alice("/run/current-system/sw/bin/sh -c " + shlex.quote(
          f"set -e; mkdir -p {old}/home {old}/nix/store; echo before >{old}/home/legacy-state"
          f"; echo kept >{old}/nix/legacy-state; stat -c %d:%i {old}/nix/store >{old}/nix-store.id"
          f"; mkdir -p {old}/tmp-scratchpad/session; echo gone >{old}/tmp-scratchpad/session/f"
      ))
      store_id = workstation.succeed(f"cat {old}/nix-store.id").strip()
      paseo_launch("paseo-work", "${conf.home}")
      workstation.fail(f"test -e {old}")
      assert workstation.succeed(f"cat {new}/home/legacy-state") == "before\n"
      # The sync deletes nix/ whole unless the record matches the store directory
      assert workstation.succeed(f"cat {new}/nix-store.id").strip() == store_id
      assert workstation.succeed(f"stat -c %d:%i {new}/nix/store").strip() == store_id
      workstation.succeed(f"test -s {new}/nix/legacy-state")
      workstation.fail(f"test -e {new}/tmp-scratchpad")
      moved = f"The state of the sandbox moved from {old} to {new}."
      wait_journal("${conf.journal}", moved)
      warned = [l for l in journal("${conf.journal}").splitlines() if "The start goes on with a warning" in l and moved in l]
      assert warned, journal("${conf.journal}")
      seen = in_paseo("sh -c " + shlex.quote('cat "$HOME/legacy-state"'), "paseo-work")
      assert seen == "before\n", seen
      paseo_stop("paseo-work", "${conf.home}")
''
