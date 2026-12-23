import numpy as np
import pandas as pd
import pytest
import world

from euphemia_v2 import shadow as module
from euphemia_v2.bids import GRID
from euphemia_v2.book import Cutter, net_supply_at
from euphemia_v2.market import Market
from euphemia_v2.ranges import price_range

DAY = "2024-07-09"


@pytest.fixture(scope="module")
def written(files):
    return module.shadow(*files, DAY, zones=world.ZONES, workers=1)


def test_a_day_is_complete(written):
    p = written["prices"]
    assert len(p) == 24 * len(world.ZONES) and p.hour_utc.min() == pd.Timestamp("2024-07-08 22:00")
    assert np.isfinite(p[["price", "price_cross", "net_export_mw"]]).all().all()
    assert written["proof"].failure.tolist() == [""] and len(written["days"]) == len(world.ZONES)


def test_the_book_has_v1s_shape_and_crosses_at_the_crossing_price(written):
    b, p = written["book"], written["prices"].set_index(["zone", "hour_utc"])
    assert list(b.columns) == ["market_date", "zone", "ts", "side", "price", "mw", "owner", "strategy", "code_version"]
    assert set(b.side) == {"supply", "demand"} and b.mw.min() > 0 and b.price.between(-500, 4000).all()
    net = net_supply_at(b, p.price_cross).reindex(p.index)
    # the clearing price is exact to 0.1 EUR/MWh, so the MW are exact to what is bid within 0.1 EUR/MWh of it
    near = b[(b.price - b.set_index(["zone", "ts"]).index.map(p.price_cross)).abs() < 5].groupby(["zone", "ts"]).mw.sum()
    assert (np.abs(net - p.net_export_mw) <= 0.1 * near.reindex(p.index) + 1).all()


def test_every_kind_of_order_is_named(written):
    b = written["book"]
    assert set(b.strategy) == {
        "modelled_unit_share", "measured_aggregate", "measured_pumping", "wind_forecast", "solar_forecast", "demand_firm",
        "outside_exchange", "balance_shift", "extra_response",
    }  # fmt: skip
    assert "DE_LU-gas-1" in set(b.owner) and "AGG-DE_LU-Fossil_Gas" in set(b.owner)


def test_steps_keep_the_mw_on_each_side_of_the_crossing():
    rng = np.random.default_rng(3)
    for crossing in (-3.0, 47.3, 333.0):
        mw = np.cumsum(rng.exponential(20, len(GRID)))
        base, rows = Cutter(1.7, crossing)(mw)
        assert base + sum(q for _, q in rows) == pytest.approx(mw[-1])
        below = base + sum(q for p, q in rows if p <= crossing)
        assert below == pytest.approx(np.interp(crossing, GRID + 1.7, mw))
        assert [p for p, _ in rows] == sorted(p for p, _ in rows)


def test_range_holds_eighty_percent_of_ordinary_errors(raw):
    m, rng = Market(raw), np.random.default_rng(4)
    price = m.s.price + rng.normal(0, 10, m.s.price.shape)
    first, last = m.cal.index("2024-05-01"), m.cal.index("2024-06-29")
    low, high = price_range(m, price, first, last)
    q = (m.cal.day >= first) & (m.cal.day <= last)
    inside = (m.s.price >= low) & (m.s.price <= high)
    assert 0.78 < inside[:, q].mean() < 0.82 and np.isnan(low[:, ~q]).all()
    changed = price.copy()
    changed[:, m.cal.day >= last] += 1000  # the day itself and later: not used for its range
    width = price_range(m, changed, last, last)
    i = m.cal.hours_of(last)
    assert np.allclose((width[1] - width[0])[:, i], (high - low)[:, i])


def test_the_command_writes_local_files_only_into_its_folder(tmp_path, monkeypatch, files, written):
    monkeypatch.setattr(module, "shadow", lambda *a, **k: written)
    module.main([str(files[0]), str(files[1]), DAY, str(tmp_path / "out")])
    found = sorted(str(f.relative_to(tmp_path)) for f in tmp_path.rglob("*") if f.is_file())
    assert found == [f"out/{DAY}/{n}.parquet" for n in ("book", "days", "fallbacks", "prices", "proof")]
    assert len(pd.read_parquet(tmp_path / f"out/{DAY}/book.parquet")) == len(written["book"])
