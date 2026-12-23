import numpy as np
import pytest
import world

from euphemia_v2.bids import GRID, Bids
from euphemia_v2.fit import fit
from euphemia_v2.market import Market
from euphemia_v2.source import read
from euphemia_v2.units import AGGREGATE, read_units, share_out, split

DAY = "2024-07-09"


@pytest.fixture(scope="module")
def bids(raw):
    m = Market(raw)
    return Bids(m, fit(m))


@pytest.fixture(scope="module")
def units(files, bids):
    return read_units(files[0], bids.m, bids.cal.index(DAY))


def ladder(bids, units, zone, technology, day_price=70.0):
    from euphemia_v2.source import TECHNOLOGIES

    z, d = bids.m.zones.index(zone), bids.cal.index(DAY)
    curve = np.asarray(bids.technology(z, TECHNOLOGIES.index(technology), d, day_price))
    return curve, *split(bids, z, technology, d, day_price, curve, units[zone, technology])


def test_units_are_read_with_their_own_publication_lag(units):
    gas = units["DE_LU", "gas"]
    assert gas.names == ["DE_LU-gas-1", "DE_LU-gas-2", "DE_LU-gas-3"]
    assert gas.lag.tolist() == [3, 3, 7]  # days, from the newest rows in the file


def test_the_whole_fitted_year_has_a_year_of_output_before_it(bids, units):
    """With less, the early hours of the fit have no highest output to be measured against."""
    known = np.isfinite(units["DE_LU", "gas"].output).any(0)
    assert known[bids.cal.hours_of(bids.cal.index("2023-05-02"))].all()  # the first full day of unit output in the file


@pytest.mark.parametrize("curve", [("DE_LU", "gas"), ("PL", "coal"), ("FR", "nuclear")], ids="-".join)
def test_unit_curves_add_up_rise_and_stay_within_what_is_available(bids, units, curve):
    total, names, mw = ladder(bids, units, *curve)
    assert names[-1] == AGGREGATE and len(names) == 4
    assert np.allclose(mw.sum(0), total, atol=1e-6)
    assert np.diff(mw, axis=-1).min() > -1e-9
    assert (mw[:-1].max((1, 2)) <= units[curve].output.max(1, initial=0, where=np.isfinite(units[curve].output)) + 1e-6).all()


def test_a_unit_that_is_out_offers_nothing(bids, units):
    z, d = "FR", bids.cal.index(DAY)
    x = units[z, "nuclear"]
    normal = ladder(bids, units, z, "nuclear")[2]
    x.out[0, d] = 1e6
    out = ladder(bids, units, z, "nuclear")[2]
    x.out[0, d] = 0
    assert normal[0].max() > 1000 and out[0].max() < 1e-6 and out[1:].sum() > normal[1:].sum()


def test_a_cheap_unit_comes_first(bids, units):
    """Unit 1 of the made-up gas fleet runs at lower prices than unit 3; half of its own curve shows."""
    _, _, mw = ladder(bids, units, "DE_LU", "gas")
    part = mw.mean(1) / mw.mean(1)[:, -1:]
    low = np.searchsorted(GRID, 60)
    assert part[0, low] > part[2, low]


def test_what_no_unit_can_deliver_goes_to_the_aggregate():
    available, weight = np.array([[10.0], [20.0], [1e9]]), np.array([[1.0], [1.0], [0.0]])
    given = share_out(np.array([50.0]), weight, np.zeros((3, 1)), available)
    assert np.allclose(given[:, 0], [10, 20, 20])


def test_reading_units_uses_nothing_newer_than_the_gate(files, bids, units):
    m = Market(read(*files, DAY, gate_day=DAY, zones=world.ZONES))
    d = m.cal.index(DAY)
    cut = read_units(files[0], m, d)["DE_LU", "gas"]
    assert np.isnan(cut.output[:, m.cal.day > d - 2]).all() and np.isfinite(cut.output[:, m.cal.day == d - 4]).any()
