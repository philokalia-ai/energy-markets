"""The chosen numbers of settings.toml as attributes: SETTINGS.links.min_mw. Every number must state its reason."""

import tomllib
from pathlib import Path
from types import SimpleNamespace

FILE = Path(__file__).with_name("settings.toml")


def load(path=FILE):
    sections = tomllib.loads(Path(path).read_text())
    for section, entries in sections.items():
        for name, entry in entries.items():
            if set(entry) != {"value", "why"} or not entry["why"]:
                raise ValueError(f"{section}.{name}: needs exactly a value and a reason")
    return SimpleNamespace(
        **{s: SimpleNamespace(**{n: e["value"] for n, e in entries.items()}) for s, entries in sections.items()}
    )


SETTINGS = load()
