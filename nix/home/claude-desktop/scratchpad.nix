{
  hm,
  sl,
  launcherName,
  ...
}:
{
  permissions.mounts."/tmp/claude-{uid}" = {
    src = "/tmp/agent-sandbox-${hm.home.username}-${(sl.idsOf launcherName).sandbox}";
    rw = true;
    missing = "create";
    mcp = false;
  };
}
