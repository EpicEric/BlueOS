# The BlueOS containers a guest image ships.
#
# Both archives are fixed-output derivations, so the tag, the digest and the
# hash together name one published image even when the tag itself moves. Moving
# to another image means bumping all three; running the build with a stale hash
# reports the new one.
#
#   nix build --impure --expr 'let f = builtins.getFlake (toString ./.); pkgs =
#     f.inputs.nixpkgs.legacyPackages.aarch64-linux; in pkgs.dockerTools.pullImage
#     { imageName = "bluerobotics/blueos-core"; finalImageTag = "master";
#       imageDigest = "sha256:..."; arch = "arm64"; os = "linux";
#       outputHash = pkgs.lib.fakeHash; outputHashAlgo = "sha256"; }'
#
# The digest is the one the tag resolves to in the multi-arch manifest; the
# per-architecture digests listed inside it name different objects. Only arm64
# is fetched, since the guest images are for Pis.
#
# The tag is a single attribute because the two images of a release have to
# agree: bootstrap starts `blueos-core:<tag>` and the version chooser switches
# both together.
#
# `master` rather than a release: no published tag carries
# 5bcc07cba (navigator: accept NixOS serials on RPi4), and without it a Pi 4
# Navigator reports the Bullseye ttyAMA1-3, which do not exist on the NixOS
# host, so every firmware install fails validation.
#
# It also has to carry #4830 (0c6cf7044). The dns patch decided whether the
# host already had its resolv conf bind by requiring a link count above one,
# which a managed symlink does not have, so it reapplied on every boot and made
# each boot happen twice. Move this to a tag once one contains both.
{
  dockerTools,
  lib,
}:
let
  tag = "master";

  pull = imageName: imageDigest: outputHash: {
    image = "${imageName}:${tag}";
    archive = dockerTools.pullImage {
      inherit imageName imageDigest outputHash;
      finalImageTag = tag;
      outputHashAlgo = "sha256";
      os = "linux";
      arch = "arm64";
    };
  };

  core =
    pull "bluerobotics/blueos-core"
      "sha256:7226a9aef3703ee5054f0f9e6232af1484b357b2660e2f1172a7d4b506dbfa14"
      "sha256-wu5vAbCHJ/WZse7gsxkWMM1e0khy35+LU3GxBHky1QU=";

  bootstrap =
    pull "bluerobotics/blueos-bootstrap"
      "sha256:af291fddbc43c16bbc3d1ad5ddcdba71a4fd4e215f16de5b54eb35f72315f29a"
      "sha256-FInt1uEzTpwPRq9RNO5BFiWUZ52N/BhpxAjIvdA0C7I=";
in
{
  # A single attribute, because the two images of a release have to agree:
  # bootstrap starts `blueos-core:<tag>` and the version chooser switches both
  # together.
  inherit
    tag
    core
    bootstrap
    ;

  # What an offline guest ships: the core, and the bootstrap that starts it
  images = [
    core
    bootstrap
  ];

  meta = {
    description = "BlueOS ${tag} core and bootstrap images, for offline installation";
    homepage = "https://github.com/BlueRobotics/BlueOS";
    license = lib.licenses.agpl3Plus;
    platforms = [ "aarch64-linux" ];
  };
}
