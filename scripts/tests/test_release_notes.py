"""Tests for scripts/release_notes.py and the pins it reads."""

from __future__ import annotations

import re
import sys
import tomllib
from pathlib import Path

import pytest

SCRIPTS = Path(__file__).resolve().parents[1]
ROOT = SCRIPTS.parent
sys.path.insert(0, str(SCRIPTS))

import build_xcframeworks  # noqa: E402
import release_notes  # noqa: E402

CHANGELOG = """# Changelog

## [Unreleased]

## [1.2.0]

### Added

- New thing.

## [1.1.0]

- Old thing.
"""


def pins() -> dict[str, str]:
    return tomllib.loads((SCRIPTS / "versions.toml").read_text())


def run(tmp_path: Path, version: str, changelog: str = CHANGELOG) -> tuple[int, Path]:
    log = tmp_path / "CHANGELOG.md"
    log.write_text(changelog)
    out = tmp_path / "notes.md"
    code = release_notes.main(
        [version, "--changelog", str(log), "--output", str(out), "--versions", str(SCRIPTS / "versions.toml")]
    )
    return code, out


def test_extracts_only_the_named_section(tmp_path: Path) -> None:
    code, out = run(tmp_path, "1.2.0")
    text = out.read_text()
    assert code == 0
    assert text.startswith("## Changes since the last Release\n\n### Added\n\n- New thing.\n")
    assert "Old thing" not in text


def test_dots_in_version_are_literal(tmp_path: Path) -> None:
    code, out = run(tmp_path, "1x2.0")
    assert code == 2
    assert not out.exists()


def test_falls_back_to_unreleased(tmp_path: Path) -> None:
    changelog = "## [Unreleased]\n\n- Pending.\n\n## [1.1.0]\n\n- Old.\n"
    code, out = run(tmp_path, "9.9.9", changelog)
    assert code == 0
    assert "- Pending." in out.read_text()


def test_lists_every_upstream_with_its_pin(tmp_path: Path) -> None:
    _, out = run(tmp_path, "1.2.0")
    text = out.read_text()
    for key, name, repo in release_notes.UPSTREAMS:
        tag = pins()[key]
        assert f"- {name}: [{tag}](https://github.com/{repo}/releases/tag/{tag})" in text


def makefile_var(name: str) -> str:
    match = re.search(rf"^{name} := (\S+)$", (ROOT / "Makefile").read_text(), re.MULTILINE)
    assert match, f"{name} not in Makefile"
    return match.group(1)


@pytest.mark.parametrize(
    ("key", "expected"),
    [
        ("ggml_stack", lambda: makefile_var("STACK_VERSION")),
        ("sqlitevec", lambda: makefile_var("SQLITEVEC_TAG")),
        ("ggml_stack", lambda: build_xcframeworks.DEFAULT_STACK_VERSION),
        ("llama_cpp", lambda: build_xcframeworks.DEFAULT_LLAMA_VERSION),
        ("whisper_cpp", lambda: build_xcframeworks.DEFAULT_WHISPER_VERSION),
        ("stable_diffusion_cpp", lambda: build_xcframeworks.DEFAULT_SD_VERSION),
    ],
)
def test_pins_match_the_build(key: str, expected) -> None:
    assert pins()[key] == expected()
