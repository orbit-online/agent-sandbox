# The path of the environment doc before it moved beside the memo stores, which a CLAUDE.md of the user may still import
{ sl, ... }:
{
  build.fhsSymlinks."/etc/claude/environment.md" = sl.environmentPath;
}
