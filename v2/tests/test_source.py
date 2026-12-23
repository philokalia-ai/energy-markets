"""The traps of the real tables, and what is known at the gate."""

import numpy as np
import pandas as pd
import world

from euphemia_v2 import source
from euphemia_v2.source import FUELLED, OUTPUT

HOUR = pd.Timestamp("2024-05-14 10:00")


def read(tmp_path, files, changed, last=world.LAST, **k):
    return source.read(*world.write(tmp_path, changed, files), last, zones=world.ZONES, **k)


def test_arrays_hold_what_was_written(raw):
    w, cal = world.simulate(), raw.calendar
    n = cal.n_hours
    for z, zone in enumerate(raw.zones):
        assert np.allclose(raw.price[z], w["price"][zone][:n], atol=0.006), zone  # and not DE_LU's second auction
    de = raw.zones.index("DE_LU")
    assert np.allclose(raw.output[de, OUTPUT.index("lignite")], w["output"]["Fossil Brown coal/Lignite", "DE_LU"][:n], atol=0.06)
    assert np.allclose(raw.output[de, OUTPUT.index("pumping")], w["pumping"]["DE_LU"][:n], atol=0.06)
    assert np.isnan(raw.output[de, OUTPUT.index("nuclear")]).all()
    fr = raw.zones.index("FR")
    assert np.allclose(raw.net_outside[fr], 100)  # to GB, not counted twice
    assert np.allclose(raw.net_export[fr], -w["flow"]["DE_LU", "FR"][:n], rtol=1e-4, atol=0.5)
    assert raw.links == sorted(raw.links, key=">".join) and len(raw.links) == 2 * len(world.LINKS)
    to_hu = [k for k, (_, b) in enumerate(raw.links) if b == "HU"]
    assert np.nanmin(raw.capacity[to_hu]) > 1  # implicit auctions before explicit ones
    assert np.isnan(raw.capacity[raw.links.index(("GR", "BG"))]).all()


def test_outages_count_only_if_published_by_the_gate(raw):
    out = raw.outage[raw.zones.index("FR"), FUELLED.index("nuclear")]
    day = raw.calendar.index
    assert out[day("2024-06-05")] > 1100 and out[day("2024-06-10")] == 1300 and out[day("2024-06-28")] == 0
    # published on 5 July at 15:00 UTC: after the gate of the 6th, before that of the 7th; rated 900 MW, entered in kW
    assert out[day("2024-07-05")] == out[day("2024-07-06")] == 0 and out[day("2024-07-07")] == 900


def test_gas_is_the_close_of_two_days_before(raw, tables):
    closes = tables["yfinance.ttf_f"].set_index("date").close
    monday = raw.calendar.index("2024-07-08")
    assert raw.gas[monday] == closes["2024-07-05"] and raw.gas_age[monday] == 3


def test_newest_revision_and_finest_resolution(tmp_path, files, tables):
    t = {}
    p = tables["entsoe.energy_prices"]
    row = p[(p.map_code == "FR") & (p.date_time_utc == HOUR)].iloc[[0]]
    quarters = pd.concat(
        [
            row.assign(date_time_utc=HOUR + pd.Timedelta(minutes=15 * k), resolution_code="PT15M", price_currency_mwh=10.0 * k)
            for k in range(4)
        ]
    )
    next_hour = quarters.head(3).assign(date_time_utc=lambda q: q.date_time_utc + pd.Timedelta(hours=1), price_currency_mwh=999.0)
    t["entsoe.energy_prices"] = pd.concat([p, quarters, next_hour])  # three quarters only: the hourly price stays
    load = tables["entsoe.day_ahead_total_load_forecast"]
    row = load[(load.area_map_code == "GR") & (load.date_time_utc == HOUR)]
    t["entsoe.day_ahead_total_load_forecast"] = pd.concat(
        [load, row.assign(total_load_mw=1.0, update_time_utc=pd.Timestamp("2023-12-01")), row.assign(total_load_mw=4321.0, update_time_utc=pd.Timestamp("2024-06-01"))]
    )  # fmt: skip
    s = read(tmp_path, files, t)
    h = s.calendar.hours.get_loc(HOUR)
    fr = s.zones.index("FR")
    assert s.price[fr, h] == 15 and s.price[fr, h + 1] < 500
    assert s.load[s.zones.index("GR"), h] == 4321


def test_repeated_unknown_and_empty_rows_of_our_own_models(tmp_path, files, tables):
    t, clean = {}, tables["live_inputs"]
    day = clean[
        (clean.zone == "FR") & (clean.series == "load") & (clean.date_time_utc.dt.date == pd.Timestamp("2024-07-02").date())
    ]
    other = day.head(1).assign(mw=lambda x: x.mw * 1.1)
    t["live_inputs"] = pd.concat([clean, day, other, day.assign(zone="XX"), day.head(1).assign(zone="NL", mw=np.nan)])
    s = read(tmp_path, files, t)
    fr, h = s.zones.index("FR"), s.calendar.hours.get_loc(day.date_time_utc.iloc[0])
    assert s.repeated.sum() == len(day) and s.repeated[fr, 0, h]
    assert np.isclose(s.load[fr, h], day.mw.iloc[0] * 3.1 / 3)


def test_nothing_unknown_at_the_gate_is_read(tmp_path, files, tables):
    """Every row that is not known at the noon gate of 1 July gets a wrong value; what is read for 2 July stays the same."""
    day, t = (
        pd.Timestamp("2024-07-02"),
        {k: v.copy() for k, v in tables.items() if not k.endswith("generation_units") or "unavailability" in k},
    )
    midnight = lambda days: day - pd.Timedelta(days=days) - pd.Timedelta(hours=2)  # noqa: E731  # local, in summer
    known = {  # days before delivery up to which each table is known
        "entsoe.energy_prices": 1, "entsoe.day_ahead_total_load_forecast": 1, "entsoe.generation_forecasts_for_wind_and_solar": 1,
        "entsoe.aggregated_generation_per_type": 2, "entsoe.physical_flows": 2, "entsoe.offered_transfer_capacities_implicit": 1,
        "entsoe.offered_transfer_capacities_explicit": 1, "live_inputs": 0,
    }  # fmt: skip
    for name, days in known.items():
        value = [c for c in t[name] if c.endswith("mw") or c == "price_currency_mwh"]
        t[name].loc[t[name].date_time_utc >= midnight(days - 1), value] = 12345.0
    gas = t["yfinance.ttf_f"]
    gas.loc[gas.date > day - pd.Timedelta(days=2), "close"] = 12345.0
    m = "entsoe.unavailability_of_production_and_generation_units"
    new = (
        t[m]
        .head(1)
        .assign(version=2, available_capacity_mw=1000.0, version_publication_timestamp_utc=day - pd.Timedelta(hours=13))
    )
    t[m] = pd.concat([t[m], new])
    a = source.read(*files, day, gate_day=day, zones=world.ZONES)
    b = read(tmp_path, files, t, last=day, gate_day=day)
    for name in ("price", "output", "load", "wind", "sun", "net_export", "net_outside", "flow", "capacity", "outage", "gas"):
        x, y = getattr(a, name), getattr(b, name)
        assert np.array_equal(x, y, equal_nan=True), name
        assert np.nanmax(np.abs(x)) != 12345
    last = a.calendar.hours_of(a.calendar.index(day))
    assert np.isfinite(a.load[:, last]).all() and np.isnan(a.price[:, last]).all()
