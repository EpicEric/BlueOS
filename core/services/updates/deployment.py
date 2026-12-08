"""Which kind of deployment this service is running in.

The same image serves both. On a NixOS host the services run directly and a
version is a system generation; in the guest BlueOS runs as a container and a
version is an image. The API keeps one shape for both, but what the fields mean
differs, so the two are told apart once here rather than guessed at per endpoint.
"""

import os

# Set by the unit that starts the container. Explicit rather than probed,
# because the guest has the Docker socket bound for other reasons too and a
# probe would misread a host that merely has one.
DEPLOYMENT_VARIABLE = "BLUEOS_DEPLOYMENT"
CONTAINER = "container"
NATIVE = "native"

NIXOS = "nixos"
DEBIAN = "debian"

SYSTEM_PROFILE = "/nix/var/nix/profiles/system"


def kind() -> str:
    return CONTAINER if os.environ.get(DEPLOYMENT_VARIABLE) == CONTAINER else NATIVE


def is_container() -> bool:
    return kind() == CONTAINER


def system() -> str:
    if is_container() or os.path.exists(SYSTEM_PROFILE):
        return NIXOS
    return DEBIAN
