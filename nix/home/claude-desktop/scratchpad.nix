{
  hm,
  sl,
  launcherName,
  ...
}:
{
  # In the /tmp of the host, as for Claude Code outside a sandbox: kept across restarts of the sandbox, not of the host
  permissions.mounts."/tmp/claude-{uid}" = {
    src = "/tmp/agent-sandbox-${hm.home.username}-${(sl.idsOf launcherName).sandbox}";
    rw = true;
    missing = "create";
    mcp = false;
  };
}
