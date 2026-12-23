"""One technology's curve split over its generating units. The unit curves add up to it exactly, so units never change a price.

Each step of the curve goes to the units in proportion to a weight, up to what each has available:
- coal, gas, lignite: half by recent output, half by the unit's own measured curve against price;
- nuclear and hydro: by recent output.
What ENTSO-E does not report by unit is one more row, AGGREGATE; it also takes what no unit can deliver. These are modelled
shares of a measured curve, not the orders companies sent.
"""

from dataclasses import dataclass

import numpy as np
import pandas as pd

from .bids import GRID, Bids
from .calendar import HOUR, rolling
from .curves import fit_curve
from .market import PUMPS, THERMAL, Market, reaction_price
from .parallel import parallel
from .settings import SETTINGS
from .source import OUTPUT, TECHNOLOGIES, Reader

S = SETTINGS.units
AGGREGATE = "AGG"


@dataclass
class UnitOutput:
    """Output and outages of the units of one zone and technology."""

    names: list
    output: np.ndarray  # [unit, hour] MW
    out: np.ndarray  # [unit, day] MW out as published at the gate of each day; read for the last days only
    lag: np.ndarray  # [unit] days before delivery of the newest complete day of output


def read_units(extract, m: Market, d, threads=4, memory=6):
    """{(zone, technology): UnitOutput} for delivery day d, from the two years of unit output before it: its own curve is
    fitted on one year, and each hour of that year is measured against the unit's highest output in the year before it."""
    cal, date = m.cal, m.cal.dates[d].date()
    r = Reader(extract, None, cal, date, m.zones, threads, memory)
    period = (
        f"date_time_utc >= timestamp '{date}' - interval {2 * (S.days + S.max_lag)} day and {r.period(SETTINGS.gate.output_lag)}"
    )
    types = ("nuclear", "lignite", "coal", "gas", "reservoir", "pumped")
    technology = r.technology.replace("production_type", "generation_unit_type")
    table = f"""x.entsoe.actual_generation_output_per_generation_unit
        where area_map_code in {r.zone_list} and area_type_code like '%BZN%' and actual_generation_output_mw is not null"""
    hourly = r.c.execute(
        f"""select z, t, u, h, arg_max(v, n) mw from (
              select z, t, u, date_trunc('hour', time) h, rc, avg(v) v, count(*) n from (
                select area_map_code z, {technology} t, generation_unit_code u, date_time_utc time, resolution_code rc,
                  greatest(actual_generation_output_mw, 0) v from {table} and {period} and t in {types}
                qualify row_number() over (partition by u, time, rc order by update_time_utc desc) = 1) group by all)
            group by all"""
    ).df()
    # publication lag of each unit, from the newest data in the file: a past day is split with the lag of today, not with none
    newest = r.c.execute(
        "select max(date_time_utc) from x.entsoe.energy_prices where contract_type = 'Day-ahead' and area_type_code like 'BZN%'"
    ).fetchone()[0]
    lags = r.c.execute(
        f"""select u, (date '{pd.Timestamp(newest).date()}' + 1) - max(complete) lag from (
              select generation_unit_code u, date_time_utc::date complete, count(distinct date_trunc('hour', date_time_utc)) n
              from {table} and date_time_utc >= timestamp '{newest}' - interval {S.max_lag} day group by all)
            where n >= {S.lag_hours} group by u"""
    ).fetchall()
    r.outages()
    out = r.c.execute(f"select a u, d, sum(mw) mw from unit_mw where d > date '{date}' - {3 * S.max_lag} group by all").df()
    out["day"] = (pd.to_datetime(out.d) - cal.start).dt.days
    out, lags = {u: g for u, g in out.groupby("u")}, dict(lags)
    hourly["at"] = (hourly.h - cal.start) // HOUR
    hourly = hourly[hourly["at"] >= 0]
    result = {}
    for (zone, tech), rows in hourly.groupby(["z", "t"]):
        mean = rows[rows["at"] >= cal.first[d] - 24 * S.days].groupby("u").mw.mean()  # last year only: closed units drop out
        names = sorted(mean.index[mean > S.min_mw])
        rows = rows[rows.u.isin(names)]
        known = [lags[u] for u in names if u in lags]
        if not names:
            continue
        x = UnitOutput(names, np.full((len(names), cal.n_hours), np.nan), np.zeros((len(names), cal.n_days)), None)
        x.output[rows.u.map({u: k for k, u in enumerate(names)}).values, rows["at"].values] = rows.mw.values
        usual = int(pd.Series(known).mode()[0]) if known else S.max_lag
        x.lag = np.array([max(lags.get(u, usual), SETTINGS.gate.output_lag) for u in names])
        for k, u in enumerate(names):
            if u in out:
                x.out[k, out[u].day.values] = out[u].mw.values
        result[zone, tech] = x
    return result


def share_out(mw, weight, given, available):
    """Hand out mw [hour] to the rows in proportion to `weight` [row, hour] on top of `given`, none above what it has
    available; what is left goes to the last row, AGGREGATE."""
    for _ in range(4):  # rows fill up: the rest is handed out again
        room = np.maximum(available - given, 0)
        w = weight * (room > 1e-9)
        total = w.sum(0)
        part = np.minimum(np.where(total > 0, mw * w / np.maximum(total, 1e-12), 0), room)
        given, mw = given + part, mw - part.sum(0)
        weight = np.where((weight * (available - given > 1e-9)).sum(0) > 0, weight, available - given)
    given[-1] += mw
    return given


def shares(weight):
    return weight / np.maximum(weight.sum(0), 1e-12)


def split(bids: Bids, z, technology, d, day_price, curve, x: UnitOutput):
    """curve [hour, GRID] MW -> names and [row, hour, GRID] MW, the last row AGGREGATE."""
    m, cal, i = bids.m, bids.cal, bids.cal.hours_of(d)
    total = m.s.output[z, OUTPUT.index(technology)].astype(float)
    total = np.nan_to_num(total) if technology in PUMPS else total
    reported = np.isfinite(x.output).any(0)
    rest = np.where(reported, np.maximum(total - np.nansum(x.output, 0), 0), np.nan)
    output = np.vstack([x.output, rest])
    out, lag = np.vstack([x.out, np.zeros(cal.n_days)]), np.r_[x.lag, x.lag.max()]
    n, hours = len(output), i.stop - i.start
    recent, available, own = np.zeros((n, hours)), np.zeros((n, hours)), None
    if technology in THERMAL:
        own = np.zeros((n, hours, len(GRID)))
        settled = reaction_price(technology, m.s.price[z], m.day_price[z][cal.day], None, m.gas_cost[cal.day])
        at_grid = reaction_price(technology, GRID, day_price, None, m.gas_cost[d])
    a = m.month_of(d)
    for k in range(n):
        y, days = output[k], range(lag[k], lag[k] + S.level_days)
        peak = rolling(cal.day_max(y[None]), S.days, lag[k], "max", S.days // 2)[0]
        peak = np.nan_to_num(np.fmax(peak, SETTINGS.capacity.floor_mw), nan=SETTINGS.capacity.floor_mw)
        free = np.clip(peak - out[k], 0, None)
        usual = np.nan_to_num(cal.lag_mean(free[cal.day], days))[i]
        # recent output, scaled when more or less of the unit is out than on those days
        scale = np.clip(free[d] / np.maximum(usual, S.min_free * peak[d]), 0, S.max_scale)
        recent[k] = np.minimum(np.nan_to_num(cal.lag_mean(y, days))[i] * scale, free[d])
        available[k] = free[d]
        if own is None:
            continue
        year = (cal.day >= a - S.days - 1) & (cal.day <= a - lag[k])
        f = fit_curve(settled[year], np.minimum(y / peak[cal.day], 1)[year], S.bins)
        if f is None:
            own[k] = recent[k][:, None]
            continue
        then = np.where(np.isfinite(settled), np.interp(settled, *f), np.nan)
        then = np.nan_to_num(cal.lag_mean(then, days))[i][:, None]
        now = np.interp(at_grid, *f)[None]
        level = np.nan_to_num(cal.lag_mean(y, days))[i][:, None] * scale[:, None]
        back = (usual < S.min_free * peak[d])[:, None]  # was out all week: by its curve alone
        own[k] = np.clip(np.where(back, now * free[d], level + peak[d] * (now - then)), 0, free[d])
        own[k] = np.maximum.accumulate(own[k], -1)
    by_output, result = shares(recent + 1e-6), np.zeros((n, hours, len(GRID)))
    given, step = np.zeros((n, hours)), np.diff(curve, axis=1, prepend=0)
    for g in range(len(GRID)):
        weight = by_output
        if own is not None:
            rise = own[:, :, 0] + 1e-6 if g == 0 else own[:, :, g] - own[:, :, g - 1] + 1e-9
            weight = (1 - S.own_curve) * by_output + S.own_curve * shares(rise)
        given = share_out(step[:, g], weight, given, available)
        result[:, :, g] = given
    return x.names + [AGGREGATE], result


def split_all(bids: Bids, d, day_mean, units, workers=1):
    """{(zone, technology): (names, [row, hour, GRID])} for every curve with units."""

    def one(key):
        z, t = bids.m.zones.index(key[0]), TECHNOLOGIES.index(key[1])
        curve = bids.technology(z, t, d, day_mean[z])
        return None if curve is None else split(bids, z, key[1], d, day_mean[z], np.asarray(curve), units[key])

    return {key: r for key, r in zip(units, parallel(one, list(units), workers)) if r is not None}
