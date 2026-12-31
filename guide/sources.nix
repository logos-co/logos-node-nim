# The guide for a standalone app (logos-core-nim's docs/STANDALONE-APP.md) holds a whole project in its code blocks:
# a block whose first line is ```LANGUAGE PATH is the file PATH. This reads them while Nix evaluates, so the check
# builds what the guide says and nobody keeps a copy.
{ lib, text }:
let
  lines = lib.splitString "\n" text;
  step =
    s: line:
    if s.file != null then
      if line == "```" then
        s
        // {
          file = null;
          blocks = s.blocks ++ [
            {
              name = s.file;
              value = lib.concatStringsSep "\n" s.body + "\n";
            }
          ];
        }
      else
        s // { body = s.body ++ [ line ]; }
    else if lib.hasPrefix "```" line && line != "```" then
      s
      // {
        file = lib.removePrefix "```" line;
        body = [ ];
      }
    else
      s;
  # `foldl'` alone leaves a chain of unfinished blocks as long as the guide.
  strict = s: builtins.seq (builtins.length s.blocks + builtins.length s.body) s;
  blocks =
    (lib.foldl' (s: line: strict (step s line)) {
      file = null;
      body = [ ];
      blocks = [ ];
    } lines).blocks;
  words = b: lib.splitString " " b.name;
  isFile = b: builtins.length (words b) == 2;
in
{
  # The files of the project, by path.
  files =
    let
      found = map (b: {
        name = lib.last (words b);
        inherit (b) value;
      }) (lib.filter isFile blocks);
      byPath = lib.listToAttrs found;
    in
    lib.throwIf (lib.length (lib.attrNames byPath) != lib.length found) "the guide has a file twice" byPath;

  # What the guide says a program prints: its ```text blocks with a line of `host_app`, in their order.
  outputs = map (b: b.value) (lib.filter (b: b.name == "text" && lib.hasInfix "[host result]" b.value) blocks);
}
