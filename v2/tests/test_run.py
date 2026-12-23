"""Curves, levels, learning, pull and batteries on the made-up market, whose true curves are known."""

import numpy as np
import pytest
import world

from euphemia_v2 import source
from euphemia_v2.battery import Battery
from euphemia_v2.curves import rising
from euphemia_v2.fit import fit
from euphemia_v2.market import Market
from euphemia_v2.run import Clearing, run
from euphemia_v2.settings import SETTINGS
from euphemia_v2.source import TECHNOLOGIES


@pytest.fixture(scope="module")
def market(raw):
    return Market(raw)


@pytest.fixture(scope="module")
def fitted(market):
    return fit(market)


@pytest.fixture(scope="module")
def result(market, fitted):
    return run(market, fitted, "2024-07-04", world.LAST)


def test_rising_is_the_closest_rising_sequence():
    assert np.allclose(rising([1.0, 3, 2, 2, 5], np.ones(5)), [1, 7 / 3, 7 / 3, 7 / 3, 5])
    assert np.allclose(rising([3.0, 1.0], np.array([3, 1])), [2.5, 2.5])


def test_curves_find_the_true_ones(market, fitted):
    """The curve of French nuclear plant: true middle -10, width 25."""
    a, z, t = market.cal.index("2024-07-01"), market.zones.index("FR"), TECHNOLOGIES.index("nuclear")
    price, share = fitted.curves[a, z, t]
    truth = world.share(price, *world.CURVES["Nuclear"][:2])
    assert (np.diff(share) >= 0).all()
    assert np.abs(share / share[-1] - truth / truth[-1]).max() < 0.05
    assert all(0.4 < fitted.slopes[a, TECHNOLOGIES.index(k)] < 1.6 for k in ("nuclear", "reservoir", "other"))


def test_wind_and_sun_are_off_just_below_the_lowest_price_of_the_year(market, fitted):
    a, z = market.cal.index("2024-07-01"), 0
    price, share = fitted.wind_sun[a, z, "wind"]
    year = (market.cal.day <= a - 2) & (market.cal.day > a - 2 - 365)
    assert share[0] == 0 and np.isclose(price[1], market.s.price[z, year].min() - 1) and share[-1] > 0.97


def test_a_known_outage_lowers_the_level(raw):
    s = raw.copy()
    d, z, t = s.calendar.index("2024-07-08"), s.zones.index("DE_LU"), TECHNOLOGIES.index("gas")
    before = fit(Market(s))
    s.outage[z, t, d] = 6000
    after = fit(Market(s))
    noon = s.calendar.at[d, 12]
    lost = 1 - after.level[z, t, noon] / before.level[z, t, noon]
    peak = s.calendar.day_max(s.output[z, [t]])[0, d - 366 : d - 1].max()
    assert 0.5 * 6000 / peak * 0.7 < lost < 0.5 * 6000 / peak * 1.3  # half of it counts
    assert before.capacity[z, t, d] - after.capacity[z, t, d] == pytest.approx(3000, rel=0.2)


def test_prices_are_close_to_the_truth_and_proved(market, result):
    q = (market.cal.day >= result.first) & (market.cal.day <= result.last)
    settled = market.s.price[:, q]
    error = lambda p: np.abs(p[:, q] - settled).mean()  # noqa: E731
    yesterday = market.cal.lag(market.s.price, 1)
    assert np.isfinite(result.price[:, q]).all() and {r[0] for r in result.fallbacks} <= {"flow on a link"}
    assert error(result.price_cross) < 0.6 * error(yesterday)
    for x in result.days:
        assert not x.failure and not x.held and 0 <= x.gap < SETTINGS.clearing.gap_limit * x.traded
        assert np.abs(x.price.mean(0) - x.day_mean).max() < SETTINGS.settle.day_mean


def test_bids_move_by_part_of_yesterdays_miss(market, result):
    d = market.cal.index("2024-07-08")
    i, before = market.cal.hours_of(d), market.cal.hours_of(d - 1)
    miss = market.s.price[:, before] - result.price_unlearned[:, before]
    assert np.allclose(result.move[:, i], SETTINGS.learning.share * miss)


def test_published_price_lies_between_the_crossing_and_yesterdays(market, result):
    q = (market.cal.day >= result.first) & (market.cal.day <= result.last)
    yesterday = market.cal.lag(market.s.price, 1)
    weight = result.pull[:, market.cal.day]
    assert (weight >= 0).all() and (weight < 1).all()
    assert np.allclose(result.price[:, q], ((1 - weight) * result.price_cross + weight * yesterday)[:, q])


def test_the_bids_can_be_rebuilt_from_the_day_mean_and_the_move(market, fitted, result):
    from euphemia_v2.bids import GRID

    d, clearing = market.cal.index("2024-07-09"), Clearing(market, fitted)
    i = market.cal.hours_of(d)
    mw = np.maximum.accumulate(clearing.bids.rest(d) + clearing.bids.technologies(d, result.day_mean[:, d]), -1)
    for z in range(len(market.zones)):
        for k, h in enumerate(range(i.start, i.stop)):
            at = lambda p: np.interp(p, GRID + result.move[z, h], mw[k, z])  # noqa: B023, E731
            p, x = result.price_cross[z, h], result.net_export[z, h]
            assert at(p - 0.1) - 1e-6 <= x <= at(p + 0.1) + 1e-6


def test_nothing_unknown_at_the_gate_changes_a_price(files, market, fitted):
    """The same day from a source cut at its gate: identical price, learning included."""
    day = "2024-07-06"
    cut = Market(source.read(*files, day, gate_day=day, zones=world.ZONES))
    a, b = run(cut, fit(cut), day, day), run(market, fitted, day, day)
    i = market.cal.hours_of(market.cal.index(day))
    assert np.allclose(a.price[:, i], b.price[:, i], atol=1e-6, rtol=0) and np.isfinite(a.price[:, i]).all()


def test_a_day_that_cannot_be_cleared_takes_yesterdays_prices(market, fitted, monkeypatch):
    clearing, d = Clearing(market, fitted), market.cal.index("2024-07-08")
    monkeypatch.setattr(clearing.links, "capacity", lambda d: 1 / 0)
    x = clearing.day(d)
    assert "ZeroDivisionError" in x.failure and np.isnan(x.net_export).all()
    assert np.allclose(x.price.T, market.s.price[:, market.cal.hours_of(d - 1)])


def test_a_battery_narrows_the_day_and_settles(market, fitted):
    clearing, d = Clearing(market, fitted), market.cal.index("2024-07-08")
    without, fleet = clearing.day(d), Battery("GR", 1500, 3000)
    x = clearing.day(d, batteries=[fleet])
    z = market.zones.index("GR")
    width = lambda p: np.ptp(p[:, z])  # noqa: E731
    assert not x.failure and x.passes < SETTINGS.settle.passes_battery and width(x.price) < width(without.price) - 0.5
    assert np.array_equal(clearing.day(d).price, without.price)


def test_a_battery_buys_what_it_sells_and_loses():
    p = np.r_[np.full(8, 20.0), np.full(8, 60.0), np.full(8, 120.0)] + np.arange(24) * 0.1
    fleet = Battery("GR", 100, 400)
    net = fleet.net_supply(p, fleet.thresholds(p))
    sold, bought = net[net > 0].sum(), -net[net < 0].sum()
    assert sold == pytest.approx(400, abs=1) and bought == pytest.approx(sold / SETTINGS.battery.round_trip, abs=1)
    flat = fleet.net_supply(np.full(24, 50.0), fleet.thresholds(np.full(24, 50.0)))
    assert np.abs(flat).max() < 1  # no spread, no trade
