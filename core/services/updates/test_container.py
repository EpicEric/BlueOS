# pylint: disable=unused-argument

import sys
from pathlib import Path
from typing import Any, List

import aiodocker
import pytest
from pytest import MonkeyPatch

sys.path.insert(0, str(Path(__file__).resolve().parent))

import container


class FakeImages:
    def __init__(self, images: List[dict[str, Any]], inspections: dict[str, dict[str, Any]]) -> None:
        self._images = images
        self._inspections = inspections
        self.pulls: List[tuple[str, str, str]] = []
        self.tags: List[tuple[str, str, str]] = []
        self.removed: List[str] = []

    async def list(self, **params: Any) -> List[dict[str, Any]]:
        return self._images

    async def inspect(self, name: str) -> dict[str, Any]:
        if name not in self._inspections:
            raise aiodocker.DockerError(404, {"message": f"no such image {name}"})
        return self._inspections[name]

    async def pull(self, name: str, **params: Any) -> None:
        self.pulls.append((name, params.get("repo", ""), params.get("tag", "")))

    async def tag(self, name: str, repo: str, *, tag: str | None = None) -> bool:
        self.tags.append((name, repo, tag or ""))
        return True

    async def delete(self, name: str, **params: Any) -> None:
        self.removed.append(name)


class FakeContainer:
    def __init__(self, details: dict[str, Any]) -> None:
        self._details = details
        self.killed = 0

    async def show(self, **params: Any) -> dict[str, Any]:
        return self._details

    async def kill(self, **params: Any) -> None:
        self.killed += 1


class FakeContainers:
    def __init__(self, running: FakeContainer | None) -> None:
        self._running = running

    async def get(self, name: str, **params: Any) -> FakeContainer:
        if self._running is None:
            raise aiodocker.DockerError(404, {"message": f"no such container {name}"})
        return self._running


class FakeDocker:
    """Stands in for aiodocker.Docker, which is only used as an async context."""

    def __init__(self, images: FakeImages, containers: FakeContainers) -> None:
        self.images = images
        self.containers = containers

    async def __aenter__(self) -> "FakeDocker":
        return self

    async def __aexit__(self, *args: Any) -> None:
        return None


def install(monkeypatch: MonkeyPatch, images: FakeImages, containers: FakeContainers) -> None:
    monkeypatch.setattr(container, "_session", lambda: FakeDocker(images, containers))


def image(config_env: List[str] | None = None, created: Any = 1_700_000_000) -> dict[str, Any]:
    return {"Created": created, "Config": {"Env": config_env or []}}


def entry(image_id: str, tags: List[str] | None = None, created: Any = 1_700_000_000) -> dict[str, Any]:
    return {"Id": image_id, "RepoTags": tags or [], "Created": created}


@pytest.mark.asyncio
async def test_a_git_describe_tag_yields_a_version(monkeypatch: MonkeyPatch) -> None:
    env = ["GIT_DESCRIBE_TAGS=1.5.0-3-gabc1234"]
    images = FakeImages([entry("sha256:aaa", ["repo:1.5.0"])], {"sha256:aaa": image(env)})
    install(monkeypatch, images, FakeContainers(None))

    result = await container.images()

    assert result[0].version == "1.5.0"
    assert result[0].revision == "abc1234"


@pytest.mark.asyncio
async def test_an_image_without_a_version_variable_reads_as_unknown(
    monkeypatch: MonkeyPatch,
) -> None:
    images = FakeImages([entry("sha256:aaa", ["repo:1.5.0"])], {"sha256:aaa": image([])})
    install(monkeypatch, images, FakeContainers(None))

    assert (await container.images())[0].version == "unknown"


@pytest.mark.asyncio
async def test_images_sharing_an_id_are_reported_once(monkeypatch: MonkeyPatch) -> None:
    # The store's read-only record and the writable copy a tag creates, which is
    # what the probe on a Pi 4 showed.
    images = FakeImages(
        [
            entry("sha256:aaa", ["repo:master"]),
            entry("sha256:aaa", ["repo:current"]),
        ],
        {"sha256:aaa": image()},
    )
    install(monkeypatch, images, FakeContainers(None))

    result = await container.images()

    assert len(result) == 1
    assert sorted(result[0].references) == ["repo:current", "repo:master"]


@pytest.mark.asyncio
async def test_untagged_images_are_kept(monkeypatch: MonkeyPatch) -> None:
    images = FakeImages([entry("sha256:aaa", ["<none>:<none>"])], {"sha256:aaa": image()})
    install(monkeypatch, images, FakeContainers(None))

    result = await container.images()

    assert result[0].references == []


@pytest.mark.asyncio
async def test_images_are_listed_newest_first(monkeypatch: MonkeyPatch) -> None:
    images = FakeImages(
        [entry("sha256:old", ["repo:old"], created=1), entry("sha256:new", ["repo:new"], created=9)],
        {"sha256:old": image(created=1), "sha256:new": image(created=9)},
    )
    install(monkeypatch, images, FakeContainers(None))

    assert [item.references[0] for item in await container.images()] == ["repo:new", "repo:old"]


@pytest.mark.asyncio
async def test_the_running_container_is_reported(monkeypatch: MonkeyPatch) -> None:
    details = {"Name": "/blueos-core", "Config": {"Image": "repo:current"}, "Image": "sha256:aaa"}
    images = FakeImages([], {"sha256:aaa": image(["GIT_DESCRIBE_TAGS=1.5.0-3-gabc1234"])})
    install(monkeypatch, images, FakeContainers(FakeContainer(details)))

    running = await container.running()

    assert running is not None
    assert running.name == "blueos-core"
    assert running.reference == "repo:current"
    assert running.version == "1.5.0"


@pytest.mark.asyncio
async def test_no_container_reads_as_nothing_running(monkeypatch: MonkeyPatch) -> None:
    install(monkeypatch, FakeImages([], {}), FakeContainers(None))

    assert await container.running() is None


@pytest.mark.asyncio
async def test_listing_reports_an_unreachable_runtime(monkeypatch: MonkeyPatch) -> None:
    class Broken(FakeImages):
        async def list(self, **params: Any) -> List[dict[str, Any]]:
            raise aiodocker.DockerError(500, {"message": "socket gone"})

    install(monkeypatch, Broken([], {}), FakeContainers(None))

    with pytest.raises(container.ContainerError, match="cannot list the local images"):
        await container.images()


@pytest.mark.asyncio
async def test_pointing_current_moves_the_tag(monkeypatch: MonkeyPatch) -> None:
    images = FakeImages([], {})
    install(monkeypatch, images, FakeContainers(None))

    await container.point_current_at("docker.io/bluerobotics/blueos-core:1.5.0")

    assert images.tags == [("docker.io/bluerobotics/blueos-core:1.5.0", "docker.io/bluerobotics/blueos-core", "current")]


@pytest.mark.asyncio
async def test_pointing_current_at_something_untagged_is_refused(monkeypatch: MonkeyPatch) -> None:
    install(monkeypatch, FakeImages([], {}), FakeContainers(None))

    with pytest.raises(container.ContainerError, match="not a repository:tag reference"):
        await container.point_current_at("blueos-core")


@pytest.mark.asyncio
async def test_pulling_names_the_repository_and_tag(monkeypatch: MonkeyPatch) -> None:
    images = FakeImages([], {})
    install(monkeypatch, images, FakeContainers(None))

    await container.pull("bluerobotics/blueos-core", "1.5.0")

    assert images.pulls == [("bluerobotics/blueos-core:1.5.0", "bluerobotics/blueos-core", "1.5.0")]


@pytest.mark.asyncio
async def test_removing_an_image_goes_by_id(monkeypatch: MonkeyPatch) -> None:
    images = FakeImages([], {})
    install(monkeypatch, images, FakeContainers(None))

    await container.remove("sha256:aaa")

    assert images.removed == ["sha256:aaa"]
