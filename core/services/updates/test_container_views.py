# pylint: disable=unused-argument

import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import List, Optional

import pytest
from pytest import MonkeyPatch

sys.path.insert(0, str(Path(__file__).resolve().parent))

import container
import container_views

CREATED = datetime(2026, 1, 2, 3, 4, 5, tzinfo=timezone.utc)


def image(reference: str, image_id: str = "sha256:aaa", version: str = "1.5.0") -> container.Image:
    return container.Image(
        id=image_id,
        references=[reference],
        created=CREATED,
        version=version,
        channel="stable",
        revision="abc1234",
    )


def running(reference: str = "repo:current", image_id: str = "sha256:aaa") -> container.Running:
    return container.Running(
        name="blueos-core",
        reference=reference,
        image_id=image_id,
        created=CREATED,
        version="1.5.0",
        channel="stable",
        revision="abc1234",
    )


def serving(
    monkeypatch: MonkeyPatch,
    images: List[container.Image],
    running_container: Optional[container.Running],
) -> None:
    async def fake_images() -> List[container.Image]:
        return images

    async def fake_running() -> Optional[container.Running]:
        return running_container

    monkeypatch.setattr(container, "images", fake_images)
    monkeypatch.setattr(container, "running", fake_running)


def test_an_identifier_is_stable_for_a_reference() -> None:
    assert container_views.identifier("repo:1.5.0") == container_views.identifier("repo:1.5.0")


def test_different_references_get_different_identifiers() -> None:
    assert container_views.identifier("repo:1.5.0") != container_views.identifier("repo:1.4.0")


def test_identifiers_stay_within_a_javascript_safe_integer() -> None:
    assert 0 <= container_views.identifier("repo:1.5.0") < 2**31


def test_the_running_image_is_marked_current() -> None:
    described = container_views.info(image("repo:current"), running("repo:current"))

    assert described.current is True


def test_an_image_matching_the_running_id_is_current_even_under_another_name() -> None:
    # The store lists one image under several names; a tag move changes which
    # name the container uses, not which image it is.
    described = container_views.info(image("repo:1.5.0"), running("repo:current", "sha256:aaa"))

    assert described.current is True


def test_a_different_image_is_not_current() -> None:
    described = container_views.info(image("repo:1.4.0", "sha256:bbb"), running("repo:current", "sha256:aaa"))

    assert described.current is False


def test_nothing_running_leaves_every_image_unmarked() -> None:
    assert container_views.info(image("repo:1.5.0"), None).current is False


def test_a_container_never_owes_a_reboot() -> None:
    assert container_views.info(image("repo:1.5.0"), None).reboot_required is False


def test_the_reference_is_the_identity() -> None:
    assert container_views.info(image("repo:1.5.0"), None).toplevel == "repo:1.5.0"


@pytest.mark.asyncio
async def test_status_reports_the_running_image(monkeypatch: MonkeyPatch) -> None:
    serving(monkeypatch, [image("repo:current")], running("repo:current"))

    status = await container_views.status()

    assert status.current is not None
    assert status.current.version == "1.5.0"
    assert status.current.current is True
    assert status.known_good is None
    assert status.installed is None
    assert status.pending is None
    assert status.reboot_required is False


@pytest.mark.asyncio
async def test_status_reports_a_running_image_the_store_no_longer_lists(
    monkeypatch: MonkeyPatch,
) -> None:
    serving(monkeypatch, [image("repo:other", "sha256:bbb")], running("repo:current", "sha256:gone"))

    status = await container_views.status()

    assert status.current is not None
    assert status.current.toplevel == "repo:current"
    assert status.current.current is True


@pytest.mark.asyncio
async def test_status_refuses_to_answer_when_it_cannot_see_its_own_container(
    monkeypatch: MonkeyPatch,
) -> None:
    # This service runs inside that container, so not finding it is a fault
    # rather than a state to render.
    serving(monkeypatch, [image("repo:1.5.0")], None)

    with pytest.raises(container.ContainerError, match="cannot find the blueos-core container"):
        await container_views.status()


@pytest.mark.asyncio
async def test_generations_lists_every_image(monkeypatch: MonkeyPatch) -> None:
    serving(monkeypatch, [image("repo:1.5.0"), image("repo:1.4.0", "sha256:bbb")], running())

    listed = await container_views.generations()

    assert [item.toplevel for item in listed.generations] == ["repo:1.5.0", "repo:1.4.0"]


@pytest.mark.asyncio
async def test_finding_an_unknown_version_raises(monkeypatch: MonkeyPatch) -> None:
    serving(monkeypatch, [image("repo:1.5.0")], running())

    with pytest.raises(LookupError):
        await container_views.find(12345)


@pytest.mark.asyncio
async def test_finding_a_version_returns_its_image(monkeypatch: MonkeyPatch) -> None:
    serving(monkeypatch, [image("repo:1.5.0")], running())

    found = await container_views.find(container_views.identifier("repo:1.5.0"))

    assert found.primary_reference == "repo:1.5.0"


@pytest.mark.asyncio
async def test_activating_points_current_and_restarts(monkeypatch: MonkeyPatch) -> None:
    serving(monkeypatch, [image("repo:1.5.0")], running())
    pointed: List[str] = []
    restarted: List[bool] = []

    async def fake_point(reference: str) -> None:
        pointed.append(reference)

    async def fake_restart() -> None:
        restarted.append(True)

    monkeypatch.setattr(container, "point_current_at", fake_point)
    monkeypatch.setattr(container, "restart", fake_restart)

    response = await container_views.activate(container_views.identifier("repo:1.5.0"))

    assert pointed == ["repo:1.5.0"]
    assert restarted == [True]
    assert response.reboot_required is False
    assert "1.5.0" in response.message


@pytest.mark.asyncio
async def test_activating_an_unknown_version_is_refused_before_anything_moves(
    monkeypatch: MonkeyPatch,
) -> None:
    serving(monkeypatch, [image("repo:1.5.0")], running())
    pointed: List[str] = []

    async def fake_point(reference: str) -> None:
        pointed.append(reference)

    monkeypatch.setattr(container, "point_current_at", fake_point)

    with pytest.raises(LookupError):
        await container_views.activate(999)

    assert pointed == []


@pytest.mark.asyncio
async def test_deleting_the_running_image_is_refused(monkeypatch: MonkeyPatch) -> None:
    serving(monkeypatch, [image("repo:current")], running("repo:current", "sha256:aaa"))

    with pytest.raises(PermissionError, match="is running"):
        await container_views.delete(container_views.identifier("repo:current"))


@pytest.mark.asyncio
async def test_deleting_another_image_removes_it_by_id(monkeypatch: MonkeyPatch) -> None:
    serving(monkeypatch, [image("repo:1.4.0", "sha256:bbb")], running())
    removed: List[str] = []

    async def fake_remove(image_id: str) -> None:
        removed.append(image_id)

    monkeypatch.setattr(container, "remove", fake_remove)

    await container_views.delete(container_views.identifier("repo:1.4.0"))

    assert removed == ["sha256:bbb"]


@pytest.mark.asyncio
async def test_a_pull_splits_the_reference(monkeypatch: MonkeyPatch) -> None:
    pulls: List[tuple[str, str]] = []

    async def fake_pull(repository: str, tag: str) -> None:
        pulls.append((repository, tag))

    monkeypatch.setattr(container, "pull", fake_pull)

    result = await container_views.pull_reference("repo:1.5.0")

    assert pulls == [("repo", "1.5.0")]
    assert result == "repo:1.5.0"


@pytest.mark.asyncio
async def test_a_pull_without_a_tag_defaults_to_latest(monkeypatch: MonkeyPatch) -> None:
    pulls: List[tuple[str, str]] = []

    async def fake_pull(repository: str, tag: str) -> None:
        pulls.append((repository, tag))

    monkeypatch.setattr(container, "pull", fake_pull)

    result = await container_views.pull_reference("bluerobotics/blueos-core")

    assert pulls == [("bluerobotics/blueos-core", "latest")]
    assert result == "bluerobotics/blueos-core:latest"
