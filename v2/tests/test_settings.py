import re
import tomllib
from pathlib import Path

import pytest

from euphemia_v2 import settings

PACKAGE = Path(settings.__file__).parent


def test_every_number_has_a_reason_and_is_used():
    code = "\n".join(f.read_text() for f in PACKAGE.glob("*.py"))
    for section, entries in tomllib.loads(settings.FILE.read_text()).items():
        for name, entry in entries.items():
            assert set(entry) == {"value", "why"} and len(entry["why"]) > 10, f"{section}.{name}"
            assert re.search(rf"\b([A-Za-z]|SETTINGS\.{section})\.{name}\b", code), f"{section}.{name} is not used"


def test_a_number_without_a_reason_is_refused(tmp_path):
    (tmp_path / "s.toml").write_text("[a]\nb = { value = 1 }\n")
    with pytest.raises(ValueError, match="a.b"):
        settings.load(tmp_path / "s.toml")
