"""A made-up power market of eight zones, written into a DuckDB file shaped like the extract. No real data: exchange prices
may not be free to republish. Each technology follows a smooth rising curve, one price clears all zones, and flows run on a
tree of links, so every balance adds up. The rows also hold the traps of the real tables (revisions, resolutions, units)."""

import shutil

import duckdb
import numpy as np
import pandas as pd

START, LAST = "2023-01-01", "2024-07-10"
ZONES = ["GR", "BG", "HU", "AT", "DE_LU", "FR", "NL", "PL"]
LINKS = [("GR", "BG"), ("BG", "HU"), ("HU", "AT"), ("AT", "DE_LU"), ("DE_LU", "FR"), ("DE_LU", "NL"), ("DE_LU", "PL")]
LOAD = dict(GR=6000, BG=4500, HU=5000, AT=7000, DE_LU=55000, FR=52000, NL=13000, PL=19000)
# entsoe name: (middle of the curve, EUR/MWh; its width; {zone: MW})
CURVES = {
    "Nuclear": (-10, 25, dict(FR=42000, HU=1900, BG=2000)),
    "Fossil Brown coal/Lignite": (45, 18, dict(GR=1200, BG=2500, DE_LU=15000, PL=7000, HU=600)),
    "Fossil Hard coal": (65, 15, dict(DE_LU=12000, PL=14000, NL=3000)),
    "Fossil Gas": (85, 18, dict(GR=5000, BG=600, HU=3500, AT=4000, DE_LU=24000, FR=10000, NL=12000, PL=3500)),
    "Hydro Water Reservoir": (75, 25, dict(GR=2000, AT=2500, FR=8000)),
    "Hydro Pumped Storage": (95, 12, dict(AT=2500, DE_LU=6000, FR=3000)),
    "Hydro Run-of-river and pondage": (-60, 20, dict(AT=3500, FR=5000, DE_LU=1500)),
    "Biomass": (-30, 30, dict(DE_LU=5000, FR=900, PL=700, NL=700, AT=400, GR=80, HU=250, BG=100)),
}
WIND = dict(GR=4000, BG=700, HU=300, AT=3500, DE_LU=60000, FR=20000, NL=9000, PL=9000)
SUN = dict(GR=6000, BG=2500, HU=5000, AT=4000, DE_LU=70000, FR=18000, NL=18000, PL=14000)
PUMPING = dict(AT=2000, DE_LU=5000, FR=2500)


def share(price, middle, width):
    return 1 / (1 + np.exp(-(price - middle) / width))


def series(rng, n, hours_back):
    """Smooth noise around 0."""
    x = rng.normal(size=n + 10 * hours_back)
    k = np.exp(-np.arange(10 * hours_back) / hours_back)
    x = np.convolve(x, k, "full")[10 * hours_back : 10 * hours_back + n]
    return x / x.std()


def simulate(seed=1):
    rng = np.random.default_rng(seed)
    end = pd.Timestamp(LAST) + pd.Timedelta(days=1)
    h = pd.date_range(START, end, freq="h", inclusive="left")
    n, hour, doy = len(h), h.hour.values, h.day_of_year.values
    weekend = (h.day_of_week.values >= 5) * 1.0
    daily = 1 + 0.13 * np.sin((hour - 7) / 24 * 2 * np.pi) + 0.06 * np.sin((hour - 4) / 12 * 2 * np.pi)
    season = 1 + 0.12 * np.cos((doy - 20) / 365 * 2 * np.pi)
    front = series(rng, n, 40)
    load, wind, sun = {}, {}, {}
    for z in ZONES:
        load[z] = LOAD[z] * daily * season * (1 - 0.12 * weekend) * (1 + 0.03 * series(rng, n, 24))
        wind[z] = WIND[z] * share(0.7 * front + 0.7 * series(rng, n, 30), 1.0, 0.6)
        light = np.clip(np.sin((hour - 5) / 14 * np.pi), 0, None) * (hour >= 5) * (hour <= 19)
        sun[z] = (
            SUN[z] * light * (0.45 - 0.3 * np.cos((doy + 10) / 365 * 2 * np.pi)) * (0.8 + 0.15 * series(rng, n, 24)).clip(0.2)
        )
    # a French nuclear unit of 1,300 MW is out for three weeks in June 2024
    out = {"Nuclear": {"FR": np.where((h >= "2024-06-05") & (h < "2024-06-26"), 1300.0, 0.0)}}
    drift = {(t, z): 1 + 0.05 * series(rng, n, 200) for t, (_, _, caps) in CURVES.items() for z in caps}
    size = {(t, z): (caps[z] - out.get(t, {}).get(z, 0)) * drift[t, z] for t, (_, _, caps) in CURVES.items() for z in caps}
    grid = np.linspace(-150, 350, 201)
    surplus = np.zeros((n, len(grid)))
    for (t, z), s in size.items():
        surplus += s[:, None] * share(grid, *CURVES[t][:2])
    for z in PUMPING:
        surplus -= PUMPING[z] * share(-grid, -35, 10)
    surplus += sum(wind[z] + sun[z] for z in ZONES)[:, None] * share(grid, -12, 3) - sum(load.values())[:, None]
    common = np.array([np.interp(0, surplus[i], grid) for i in range(n)])
    price = {z: common + 1.0 * series(rng, n, 6) for z in ZONES}
    output = {(t, z): s * share(common, *CURVES[t][:2]) for (t, z), s in size.items()}
    pumping = {z: PUMPING[z] * share(-common, -35, 10) for z in PUMPING}
    for z in ZONES:
        output["Wind Onshore", z], output["Solar", z] = wind[z] * share(common, -12, 3), sun[z] * share(common, -12, 3)
    net = {z: sum(v for (_, y), v in output.items() if y == z) - pumping.get(z, 0) - load[z] for z in ZONES}
    flow = {}
    for a, b in LINKS:  # cut the tree at this link: what the far side needs flows over it
        far, grew = {b}, True
        while grew:
            more = {y for x in LINKS if x != (a, b) for y in x if set(x) & far} - far
            grew, far = bool(more), far | more
        flow[a, b] = -sum(net[z] for z in far)
    return dict(h=h, load=load, wind=wind, sun=sun, price=price, output=output, pumping=pumping, flow=flow)


# units reported one by one: (zone, technology): share of the output, EUR/MWh by which each runs earlier, days until published
UNITS = {
    ("DE_LU", "gas"): "Fossil Gas",
    ("PL", "coal"): "Fossil Hard coal",
    ("FR", "nuclear"): "Nuclear",
    ("AT", "reservoir"): "Hydro Water Reservoir",
}
UNIT_PARTS = [(0.45, 25, 3), (0.3, 0, 3), (0.15, -25, 7)]  # the rest, a tenth, is not reported by unit


def unit_rows(w):
    """Hourly output per unit from May 2023 on, up to each unit's newest published day before 11 July 2024."""
    h, common, rows = w["h"], np.mean(list(w["price"].values()), 0), []
    for (zone, short), name in UNITS.items():
        total = w["output"][name, zone]
        pull = np.array([p * share(common + early, *CURVES[name][:2]) for p, early, _ in UNIT_PARTS])
        for k, (_, _, lag) in enumerate(UNIT_PARTS):
            known = (h >= "2023-05-01") & (h < pd.Timestamp(LAST) + pd.Timedelta(days=2 - lag))
            mw = (0.9 * total * pull[k] / pull.sum(0)).round(1)
            code = "U1" if (zone, k) == ("FR", 0) else f"{zone}-{short}-{k + 1}"
            rows.append(pd.DataFrame(dict(date_time_utc=h[known], area_map_code=zone, generation_unit_code=code,
                                          generation_unit_type=name, actual_generation_output_mw=mw[known])))  # fmt: skip
    closed = h[(h >= "2023-05-01") & (h < "2023-07-01")]  # a unit that stopped more than a year before the days tested
    rows.append(
        rows[0]
        .iloc[: len(closed)]
        .assign(date_time_utc=closed, generation_unit_code="DE_LU-gas-closed", actual_generation_output_mw=100.0)
    )
    return pd.concat(rows).assign(resolution_code="PT60M", area_type_code="BZN", update_time_utc=pd.Timestamp("2024-01-01"))


def zone_rows(h, values, column, **extra):
    """{zone: series} -> long table with the columns common to the ENTSO-E tables."""
    parts = [pd.DataFrame({"date_time_utc": h, "area_map_code": z, column: v} | extra) for z, v in values.items()]
    return pd.concat(parts).assign(resolution_code="PT60M", area_type_code="BZN", update_time_utc=pd.Timestamp("2024-01-01"))


def tables(w):
    h, rng, noon = w["h"], np.random.default_rng(2), pd.Timestamp("2024-01-01")
    noisy = lambda x, s: {z: np.maximum(v * (1 + s * series(rng, len(h), 12)), 0) for z, v in x.items()}  # noqa: E731
    load, wind, sun = noisy(w["load"], 0.015), noisy(w["wind"], 0.08), noisy(w["sun"], 0.05)
    t = {}
    price = pd.concat(
        [pd.DataFrame(dict(date_time_utc=h, map_code=z, price_currency_mwh=p.round(2))) for z, p in w["price"].items()]
    ).assign(
        sequence="",
        resolution_code="PT60M",
        contract_type="Day-ahead",
        area_type_code="BZN",
        currency="EUR",
        update_time_utc=noon,
    )
    price.loc[price.map_code.isin(["AT", "DE_LU"]), "sequence"] = "1"
    other = price[price.map_code == "DE_LU"].assign(sequence="2", price_currency_mwh=777.0)  # a second auction
    t["entsoe.energy_prices"] = pd.concat([price, other])
    t["entsoe.day_ahead_total_load_forecast"] = zone_rows(h, load, "total_load_mw")
    t["entsoe.generation_forecasts_for_wind_and_solar"] = pd.concat(
        [
            zone_rows(h, x, "day_ahead_generation_forecast_mw", production_type=k)
            for k, x in (("Wind Onshore", wind), ("Solar", sun))
        ]
    )
    made = [zone_rows(h, {z: v.round(1)}, "actual_generation_output_mw", production_type=k) for (k, z), v in w["output"].items()]
    made += [
        zone_rows(h, {z: v.round(1)}, "actual_consumption_mw", production_type="Hydro Pumped Storage")
        for z, v in w["pumping"].items()
    ]
    t["entsoe.aggregated_generation_per_type"] = pd.concat(made)
    ends = lambda a, b, x: dict(out_area_map_code=a, in_area_map_code=b, flow_mw=np.maximum(x, 0))  # noqa: E731
    flows = [
        pd.DataFrame(dict(date_time_utc=h) | ends(*p, s * f))
        for (a, b), f in w["flow"].items()
        for p, s in (((a, b), 1), ((b, a), -1))
    ]
    small = [
        pd.DataFrame(dict(date_time_utc=h) | ends("FR", g, np.full(len(h), 100.0))) for g in ("GB", "GB_IFA")
    ]  # GB_IFA repeats GB
    t["entsoe.actual_generation_output_per_generation_unit"] = unit_rows(w)
    t["entsoe.physical_flows"] = pd.concat(flows + small).assign(
        resolution_code="PT60M", out_area_type_code="BZN", in_area_type_code="BZN", update_time_utc=noon
    )
    summer = h[h >= "2024-06-01"]
    caps = [
        pd.DataFrame(dict(date_time_utc=summer, out_map_code=x, in_map_code=y, capacity_mw=float(np.abs(f).max().round() + 500)))
        for (a, b), f in w["flow"].items() for x, y in ((a, b), (b, a)) if (a, b) != ("GR", "BG")  # GR-BG: sized from flows
    ]  # fmt: skip
    caps = pd.concat(caps).assign(contract_type="Day-ahead")
    t["entsoe.offered_transfer_capacities_implicit"] = caps
    t["entsoe.offered_transfer_capacities_explicit"] = caps[caps.in_map_code == "HU"].assign(
        capacity_mw=1.0
    )  # implicit goes first
    ts = pd.Timestamp
    message = dict(
        instance_code="FR-1", version=1, status="Active", area_map_code="FR", area_type_code="BZN", asset_code="U1", production_type="Nuclear",
        start_time_series_utc=ts("2024-06-05"), end_time_series_utc=ts("2024-06-26"), start_outage_utc=ts("2024-06-05"),
        end_outage_utc=ts("2024-06-26"), available_capacity_mw=0.0, version_publication_timestamp_utc=ts("2024-06-01 08:00"),
    )  # fmt: skip
    late = message | dict(instance_code="FR-2", asset_code="U2", start_time_series_utc=ts("2024-07-05"), end_time_series_utc=ts("2024-07-09"),
                          start_outage_utc=ts("2024-07-05"), end_outage_utc=ts("2024-07-09"), version_publication_timestamp_utc=ts("2024-07-05 15:00"))  # fmt: skip
    t["entsoe.unavailability_of_production_and_generation_units"] = pd.DataFrame([message, late])
    t["entsoe.production_and_generation_units"] = pd.DataFrame(
        dict(generation_unit_code=["U1", "U2"], generation_unit_installed_capacity_mw=[1300.0, 900000.0],  # U2 was entered in kW
             production_unit_code=["P1", "P2"], production_unit_installed_capacity_mw=[1300.0, 900.0])
    )  # fmt: skip
    days = pd.bdate_range("2022-12-20", LAST)
    t["yfinance.ttf_f"] = pd.DataFrame(dict(date=days, close=(35 + 3 * series(rng, len(days), 20)).round(2)))
    recent = h >= "2024-06-15"
    ws = {z: wind[z] + sun[z] for z in ZONES}
    t["live_inputs"] = pd.concat(
        [pd.DataFrame(dict(zone=z, series=k, date_time_utc=h[recent], mw=x[z][recent]))
         for k, x in (("load", load), ("wind_and_sun", ws), ("sun", sun)) for z in ZONES]
    )  # fmt: skip
    return t


def write(folder, tables, base=None):
    """Two DuckDB files: the extract, and our own models' forecasts. `base` = files to copy, of which `tables` replace some."""
    paths = folder / "extract.duckdb", folder / "live.duckdb"
    for k, path in enumerate(paths):
        if base:
            shutil.copy(base[k], path)
        with duckdb.connect(str(path)) as c:
            c.execute("set threads=2; create schema if not exists entsoe; create schema if not exists yfinance")
            for name, rows in tables.items():
                if (name == "live_inputs") == (path == paths[1]):
                    c.register("rows", rows)
                    c.execute(f"create or replace table {name} as select * from rows")
                    c.unregister("rows")
    return paths
