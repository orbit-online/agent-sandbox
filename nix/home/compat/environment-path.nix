# The path of the environment doc before it moved beside the memo stores, which a CLAUDE.md of the user may still import
{ sl, ... }:
{
  build.fhsBwrapArgs = [ "--symlink ${sl.environmentPath} /etc/claude/environment.md" ];
}
