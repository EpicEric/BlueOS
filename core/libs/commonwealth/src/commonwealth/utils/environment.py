import json
import os
from pathlib import Path
from typing import Any, Dict

import appdirs
from loguru import logger


class EnvironmentManager:
    """Wrapper for managing environment variables that should be persisted
    across reboots."""

    BOOTSTRAP_STARTUP_FILE = Path(appdirs.user_config_dir("bootstrap"), "startup.json")

    # Where the variables are written as an `--env-file` the container runtime
    # can consume. On a Docker install the bootstrap reads startup.json instead,
    # so this is a second home rather than a replacement: the file only matters
    # on a deployment whose container is started by something other than the
    # bootstrap, which has no startup.json to read.
    #
    # The path is overridable because the writer is inside the container and the
    # reader is on the host, so the two see it under different paths.
    ENVIRONMENT_FILE = Path(
        os.environ.get("BLUEOS_ENVIRONMENT_FILE", appdirs.user_config_dir("blueos") + "/environment")
    )

    @staticmethod
    def read_environment_file() -> Dict[str, str]:
        """The persisted variables, as a mapping.

        A missing file reads as no variables, which is what a first boot looks
        like.
        """
        try:
            lines = EnvironmentManager.ENVIRONMENT_FILE.read_text(encoding="utf-8").splitlines()
        except OSError:
            return {}

        variables: Dict[str, str] = {}
        for line in lines:
            key, separator, value = line.partition("=")
            if separator and key and not key.startswith("#"):
                variables[key] = value
        return variables

    @staticmethod
    def write_environment_file(variables: Dict[str, str]) -> None:
        """Writes the `--env-file` the container runtime is pointed at.

        Unquoted KEY=VALUE, which is the format every runtime accepts; anything
        cleverer would be interpreted differently by each of them.
        """
        path = EnvironmentManager.ENVIRONMENT_FILE
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("".join(f"{key}={value}\n" for key, value in sorted(variables.items())), encoding="utf-8")

    @staticmethod
    def set_variable(key: str, value: Any) -> None:
        # The bootstrap keeps the variables inside its own config file on a
        # Docker install. That file is absent when the container is started by
        # the host, so it is updated when present rather than required.
        if EnvironmentManager.BOOTSTRAP_STARTUP_FILE.exists():
            with open(EnvironmentManager.BOOTSTRAP_STARTUP_FILE, "r+", encoding="utf-8") as startup_file:
                settings = json.load(startup_file)
                environment = settings["core"].get("environment", [])
                environment = [variable for variable in environment if not variable.startswith(f"{key}=")]
                environment.append(f"{key}={value}")
                settings["core"]["environment"] = environment

                startup_file.seek(0)
                startup_file.write(json.dumps(settings, indent=2))
                startup_file.truncate()

        variables = EnvironmentManager.read_environment_file()
        variables[key] = str(value)
        EnvironmentManager.write_environment_file(variables)

        logger.info(f"Set environment variable {key}={value}.")
