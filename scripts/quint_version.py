"""Read the checkout's Quint version pin."""

from pathlib import Path
import tomllib


def pinned_quint_version(root: Path) -> str:
    with (root / "mise.toml").open("rb") as config:
        return tomllib.load(config)["tools"]["github:quint-co/quint"]["version"]
