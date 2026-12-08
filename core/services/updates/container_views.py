"""The same update API, backed by container images instead of generations.

A version has an id, a version string, a channel, a revision, a creation date,
and whether it is the one running. On a NixOS host those come from the system
profile; here they come from the image store, and the image reference takes the
place of the store path as the identity.
"""

import hashlib
from datetime import datetime, timezone
from typing import Optional

import container
from api_models import ActivationResponse, GenerationInfo, GenerationsResponse, StatusResponse

# Small enough to stay in a number JavaScript handles exactly.
ID_MODULUS = 2**31


def identifier(reference: str) -> int:
    """A stable number for an image reference."""
    digest = hashlib.sha256(reference.encode()).hexdigest()
    return int(digest[:8], 16) % ID_MODULUS


def info(image: container.Image, running: Optional[container.Running]) -> GenerationInfo:
    """One store image, described the way the frontend reads a generation."""
    is_current = running is not None and (running.image_id == image.id or running.reference in image.references)
    return GenerationInfo(
        generation=identifier(image.primary_reference),
        toplevel=image.primary_reference,
        version=image.version,
        channel=image.channel,
        revision=image.revision,
        created=image.created or datetime.now(timezone.utc),
        current=is_current,
        # Nothing records a known-good image: a rollback re-resolves the tag from
        # the generation's release.json rather than tracking which image ran.
        known_good=False,
        reboot_required=False,
    )


def _current_only(running: container.Running) -> GenerationInfo:
    """A running container whose image the store no longer lists."""
    return GenerationInfo(
        generation=identifier(running.reference),
        toplevel=running.reference,
        version=running.version,
        channel=running.channel,
        revision=running.revision,
        created=running.created or datetime.now(timezone.utc),
        current=True,
        known_good=False,
        reboot_required=False,
    )


async def status() -> StatusResponse:
    running = await container.running()
    if running is None:
        raise container.ContainerError(f"cannot find the {container.CONTAINER_NAME} container this service runs in")

    images = await container.images()
    current = next((info(image, running) for image in images if image.id == running.image_id), None)
    if current is None:
        current = _current_only(running)

    return StatusResponse(
        current=current,
        known_good=None,
        installed=None,
        pending=None,
        reboot_required=False,
        rolled_back_from=None,
        last_switch_log=None,
    )


async def generations() -> GenerationsResponse:
    running = await container.running()
    return GenerationsResponse(generations=[info(image, running) for image in await container.images()])


async def find(identifier_wanted: int) -> container.Image:
    """The store image a listing numbered `identifier_wanted`."""
    for image in await container.images():
        if identifier(image.primary_reference) == identifier_wanted:
            return image
    raise LookupError(f"there is no version {identifier_wanted}")


async def delete(identifier_wanted: int) -> None:
    """Remove a store image, refusing the one that is running.

    The running image is identified by id: the store gives an image several
    names, so removing one would only untag it.
    """
    match = await find(identifier_wanted)
    running = await container.running()
    if running is not None and running.image_id == match.id:
        raise PermissionError(f"version {identifier_wanted} is running")

    await container.remove(match.id)


async def activate(identifier_wanted: int) -> ActivationResponse:
    """Point `current` at a store image and restart BlueOS into it."""
    match = await find(identifier_wanted)

    await container.point_current_at(match.primary_reference)
    await container.restart()

    return ActivationResponse(
        toplevel=match.primary_reference,
        reboot_required=False,
        message=f"Switching to {match.version}.",
        log="",
    )


async def pull_reference(reference: str) -> str:
    """Fetch a reference into the store, returning it."""
    repository, separator, tag = reference.rpartition(":")
    if not separator:
        repository, tag = reference, "latest"

    await container.pull(repository, tag)
    return f"{repository}:{tag}"


def not_available(what: str) -> str:
    return f"{what} is not available in this deployment, which updates by container image."
