"""Each of the 30 injected faults through the whole model: it never stops, says what it did, and prices stay near the truth."""

import numpy as np
import pytest
from faults import FAULTS, LAST, inject

from euphemia_v2.fit import fit
from euphemia_v2.market import Market
from euphemia_v2.run import run


def prices(raw):
    m = Market(raw)
    r = run(m, fit(m), LAST, LAST)
    return m, r, r.price_cross[:, m.cal.hours_of(r.first)]


@pytest.fixture(scope="module")
def clean(raw):
    return prices(raw)[2]


@pytest.mark.parametrize("fault", FAULTS, ids=lambda f: f.name)
def test_no_fault_stops_the_run(raw, clean, fault):
    m, r, price = prices(inject(raw, fault))
    assert np.isfinite(price).all() and not any(x.failure for x in r.days)
    moved = dict(zip(m.zones, np.abs(price - clean).mean(1).round(1)))
    assert max(moved.values()) < 12, moved
    assert r.fallbacks
    if fault.name == "load_never":
        assert ("zone", "no usable curve", "held at last week's net export", "BG", 24) in r.fallbacks
