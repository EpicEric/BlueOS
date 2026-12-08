"""The BlueOS container, for the deployment where BlueOS runs in one.

Everything here goes through the Docker-compatible API Podman serves on
/var/run/docker.sock.
"""

import asyncio
import os
from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import Any, Dict, List, Optional

import aiodocker
from loguru import logger

CONTAINER_NAME = os.environ.get("BLUEOS_CORE_CONTAINER", "blueos-core")
DOCKER_URL = os.environ.get("BLUEOS_DOCKER_URL", "unix:///var/run/docker.sock")

CURRENT_TAG = "current"

VERSION_VARIABLE = "GIT_DESCRIBE_TAGS"

# Long enough for the response that asked for the restart to leave.
RESTART_GRACE_SECONDS = 1.0

EPOCH = datetime.min.replace(tzinfo=timezone.utc)


class ContainerError(Exception):
    """The container runtime could not be reached, or answered unexpectedly."""


@dataclass(frozen=True)
class Image:
    id: str
    references: List[str] = field(default_factory=list)
    created: Optional[datetime] = None
    version: str = "unknown"
    channel: str = ""
    revision: str = ""

    @property
    def primary_reference(self) -> str:
        return self.references[0] if self.references else self.id


@dataclass(frozen=True)
class Running:
    name: str
    reference: str
    image_id: str
    created: Optional[datetime]
    version: str
    channel: str
    revision: str


def _session() -> aiodocker.Docker:
    return aiodocker.Docker(url=DOCKER_URL)


def _created(raw: Any) -> Optional[datetime]:
    """Podman reports seconds since the epoch here, Docker an ISO timestamp."""
    if isinstance(raw, int | float):
        return datetime.fromtimestamp(raw, tz=timezone.utc)
    if isinstance(raw, str) and raw:
        try:
            return datetime.fromisoformat(raw.replace("Z", "+00:00"))
        except ValueError:
            return None
    return None


def describe(env: List[str]) -> Dict[str, str]:
    """Version metadata out of an image's environment."""
    variables: Dict[str, str] = {}
    for entry in env:
        key, separator, value = entry.partition("=")
        if separator:
            variables[key] = value

    describe_tag = variables.get(VERSION_VARIABLE, "")
    return {
        "version": (describe_tag.rsplit("-", 2)[0] or "unknown") if describe_tag else "unknown",
        "channel": variables.get("BLUEOS_CHANNEL", ""),
        "revision": describe_tag.rsplit("-", 1)[-1].removeprefix("g") if describe_tag else "",
    }


async def _metadata(docker: aiodocker.Docker, reference: str) -> Dict[str, str]:
    try:
        details = await docker.images.inspect(reference)
    except aiodocker.DockerError as error:
        logger.debug(f"cannot inspect {reference}: {error}")
        return {"version": "unknown", "channel": "", "revision": ""}
    return describe(details.get("Config", {}).get("Env") or [])


async def running() -> Optional[Running]:
    async with _session() as docker:
        try:
            container = await docker.containers.get(CONTAINER_NAME)
            details = await container.show()
        except aiodocker.DockerError as error:
            logger.debug(f"no {CONTAINER_NAME} container: {error}")
            return None

        reference = details.get("Config", {}).get("Image", "")
        image_id = details.get("Image", "")

        # The container's start time says nothing about the image it runs.
        created: Optional[datetime] = None
        try:
            image = await docker.images.inspect(image_id or reference)
            created = _created(image.get("Created"))
        except aiodocker.DockerError:
            pass

        return Running(
            name=str(details.get("Name", CONTAINER_NAME)).lstrip("/"),
            reference=reference,
            image_id=image_id,
            created=created,
            **await _metadata(docker, image_id or reference),
        )


async def images() -> List[Image]:
    """Every image in the store, one entry per id.

    Tagging a read-only-store image creates a writable record beside it with the
    same id, and both are listed, so grouping by id is what stops a version
    appearing twice.
    """
    async with _session() as docker:
        try:
            entries = await docker.images.list()
        except aiodocker.DockerError as error:
            raise ContainerError(f"cannot list the local images: {error}") from error

        grouped: Dict[str, Dict[str, Any]] = {}
        for entry in entries:
            image_id = entry.get("Id", "")
            if not image_id:
                continue
            seen = grouped.setdefault(image_id, {"created": entry.get("Created"), "references": []})
            for reference in entry.get("RepoTags") or []:
                if reference and reference != "<none>:<none>" and reference not in seen["references"]:
                    seen["references"].append(reference)

        result: List[Image] = []
        for image_id, seen in grouped.items():
            result.append(
                Image(
                    id=image_id,
                    references=sorted(seen["references"]),
                    created=_created(seen["created"]),
                    **await _metadata(docker, image_id),
                )
            )

    result.sort(key=lambda image: image.created or EPOCH, reverse=True)
    return result


async def restart() -> None:
    """End the container BlueOS runs in, so systemd starts it again."""

    async def stop_soon() -> None:
        await asyncio.sleep(RESTART_GRACE_SECONDS)
        async with _session() as docker:
            try:
                container = await docker.containers.get(CONTAINER_NAME)
                await container.kill()
            except aiodocker.DockerError as error:
                logger.error(f"could not restart {CONTAINER_NAME}: {error}")

    asyncio.create_task(stop_soon())


async def pull(repository: str, tag: str) -> None:
    """Fetch an image into the local store."""
    async with _session() as docker:
        try:
            await docker.images.pull(f"{repository}:{tag}", repo=repository, tag=tag)
        except aiodocker.DockerError as error:
            raise ContainerError(f"cannot pull {repository}:{tag}: {error}") from error


async def remove(image_id: str) -> None:
    """Delete an image by id, which is the only name it is guaranteed to have."""
    async with _session() as docker:
        try:
            await docker.images.delete(image_id, force=True)
        except aiodocker.DockerError as error:
            raise ContainerError(f"cannot remove {image_id}: {error}") from error


async def point_current_at(reference: str) -> None:
    """Move the `current` tag onto `reference`, which is what a deploy does."""
    repository, _, tag = reference.rpartition(":")
    if not repository:
        raise ContainerError(f"{reference} is not a repository:tag reference")

    async with _session() as docker:
        try:
            await docker.images.tag(reference, repository, tag=CURRENT_TAG)
        except aiodocker.DockerError as error:
            raise ContainerError(f"cannot point {CURRENT_TAG} at {reference}: {error}") from error
        logger.info(f"pointed {repository}:{CURRENT_TAG} at {reference}")
