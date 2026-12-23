import pytest
import world

from euphemia_v2 import source


@pytest.fixture(scope="session")
def tables():
    return world.tables(world.simulate())


@pytest.fixture(scope="session")
def files(tables, tmp_path_factory):
    return world.write(tmp_path_factory.mktemp("world"), tables)


@pytest.fixture(scope="session")
def raw(files):
    """The made-up market as read, before any check."""
    return source.read(*files, world.LAST, zones=world.ZONES)
