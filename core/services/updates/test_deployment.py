import sys
from pathlib import Path

import pytest
from pytest import MonkeyPatch

sys.path.insert(0, str(Path(__file__).resolve().parent))

import deployment


def test_a_host_is_the_default(monkeypatch: MonkeyPatch) -> None:
    monkeypatch.delenv(deployment.DEPLOYMENT_VARIABLE, raising=False)

    assert deployment.kind() == deployment.NATIVE
    assert deployment.is_container() is False


def test_the_variable_selects_the_container(monkeypatch: MonkeyPatch) -> None:
    monkeypatch.setenv(deployment.DEPLOYMENT_VARIABLE, deployment.CONTAINER)

    assert deployment.kind() == deployment.CONTAINER
    assert deployment.is_container() is True


@pytest.mark.parametrize("value", ["", "native", "docker", "CONTAINER"])
def test_anything_else_is_a_host(monkeypatch: MonkeyPatch, value: str) -> None:
    monkeypatch.setenv(deployment.DEPLOYMENT_VARIABLE, value)

    assert deployment.is_container() is False


def test_an_image_without_a_nixos_host_is_debian(monkeypatch: MonkeyPatch, tmp_path: Path) -> None:
    monkeypatch.delenv(deployment.DEPLOYMENT_VARIABLE, raising=False)
    monkeypatch.setattr(deployment, "SYSTEM_PROFILE", str(tmp_path / "missing"))

    assert deployment.system() == deployment.DEBIAN


def test_the_profile_a_native_deployment_manages_is_nixos(monkeypatch: MonkeyPatch, tmp_path: Path) -> None:
    monkeypatch.delenv(deployment.DEPLOYMENT_VARIABLE, raising=False)
    profile = tmp_path / "system"
    profile.write_text("")
    monkeypatch.setattr(deployment, "SYSTEM_PROFILE", str(profile))

    assert deployment.system() == deployment.NIXOS


def test_a_guest_answers_from_its_marker(monkeypatch: MonkeyPatch, tmp_path: Path) -> None:
    # A guest cannot see the host's /nix, so the absence of a profile there says
    # nothing; the variable the unit sets is the only honest signal.
    monkeypatch.setattr(deployment, "SYSTEM_PROFILE", str(tmp_path / "missing"))
    monkeypatch.setenv(deployment.DEPLOYMENT_VARIABLE, deployment.CONTAINER)

    assert deployment.system() == deployment.NIXOS
