import json
from pathlib import Path

import pytest

from commonwealth.utils.environment import EnvironmentManager


@pytest.fixture(name="environment_file")
def fixture_environment_file(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """Points both the writer and the reader at a temporary file."""
    path = tmp_path / "environment"
    monkeypatch.setattr(EnvironmentManager, "ENVIRONMENT_FILE", path)
    return path


@pytest.fixture(name="startup_file")
def fixture_startup_file(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """A bootstrap startup.json, as a Docker install has."""
    path = tmp_path / "startup.json"
    path.write_text(json.dumps({"core": {"image": "bluerobotics/blueos-core", "binds": {}}}), encoding="utf-8")
    monkeypatch.setattr(EnvironmentManager, "BOOTSTRAP_STARTUP_FILE", path)
    return path


@pytest.fixture(name="no_startup_file")
def fixture_no_startup_file(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """No startup.json at all, as a deployment that starts the container itself."""
    path = tmp_path / "absent" / "startup.json"
    monkeypatch.setattr(EnvironmentManager, "BOOTSTRAP_STARTUP_FILE", path)
    return path


def test_a_missing_environment_file_reads_as_no_variables(environment_file: Path) -> None:
    assert EnvironmentManager.read_environment_file() == {}


def test_a_set_variable_is_readable_back(environment_file: Path, no_startup_file: Path) -> None:
    EnvironmentManager.set_variable("MAV_SYSTEM_ID", 7)

    assert EnvironmentManager.read_environment_file() == {"MAV_SYSTEM_ID": "7"}


def test_setting_a_variable_twice_replaces_it(environment_file: Path, no_startup_file: Path) -> None:
    EnvironmentManager.set_variable("MAV_SYSTEM_ID", 7)
    EnvironmentManager.set_variable("MAV_SYSTEM_ID", 9)

    assert EnvironmentManager.read_environment_file() == {"MAV_SYSTEM_ID": "9"}


def test_other_variables_are_kept(environment_file: Path, no_startup_file: Path) -> None:
    EnvironmentManager.set_variable("MAV_SYSTEM_ID", 7)
    EnvironmentManager.set_variable("SOMETHING_ELSE", "x")

    assert EnvironmentManager.read_environment_file() == {"MAV_SYSTEM_ID": "7", "SOMETHING_ELSE": "x"}


def test_a_value_containing_an_equals_sign_is_kept_whole(environment_file: Path, no_startup_file: Path) -> None:
    EnvironmentManager.set_variable("QUERY", "a=b")

    assert EnvironmentManager.read_environment_file() == {"QUERY": "a=b"}


def test_the_file_is_the_key_value_format_a_runtime_reads(environment_file: Path, no_startup_file: Path) -> None:
    EnvironmentManager.set_variable("MAV_SYSTEM_ID", 7)
    EnvironmentManager.set_variable("SECOND", "two")

    assert environment_file.read_text(encoding="utf-8").splitlines() == ["MAV_SYSTEM_ID=7", "SECOND=two"]


def test_the_startup_file_is_still_updated_when_it_exists(
    environment_file: Path, startup_file: Path
) -> None:
    EnvironmentManager.set_variable("MAV_SYSTEM_ID", 7)

    settings = json.loads(startup_file.read_text(encoding="utf-8"))
    assert settings["core"]["environment"] == ["MAV_SYSTEM_ID=7"]


def test_a_missing_startup_file_is_not_an_error(environment_file: Path, no_startup_file: Path) -> None:
    EnvironmentManager.set_variable("MAV_SYSTEM_ID", 7)

    assert not no_startup_file.exists()
    assert EnvironmentManager.read_environment_file() == {"MAV_SYSTEM_ID": "7"}


def test_the_environment_file_is_written_even_with_a_startup_file(
    environment_file: Path, startup_file: Path
) -> None:
    EnvironmentManager.set_variable("MAV_SYSTEM_ID", 7)

    assert EnvironmentManager.read_environment_file() == {"MAV_SYSTEM_ID": "7"}


def test_comment_and_blank_lines_are_ignored(environment_file: Path) -> None:
    environment_file.parent.mkdir(parents=True, exist_ok=True)
    environment_file.write_text("# a comment\n\nKEY=value\n", encoding="utf-8")

    assert EnvironmentManager.read_environment_file() == {"KEY": "value"}


def test_the_file_is_created_with_its_parent_directory(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    path = tmp_path / "nested" / "deeper" / "environment"
    monkeypatch.setattr(EnvironmentManager, "ENVIRONMENT_FILE", path)

    assert not path.parent.exists()

    EnvironmentManager.set_variable("MAV_SYSTEM_ID", 7)

    assert path.exists()
