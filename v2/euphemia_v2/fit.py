"""Everything the bids of a day are made of, from past data only: curves, slope factors, recent output, balance shift."""

from dataclasses import dataclass

import numpy as np

from .calendar import nanmean
from .curves import wind_sun_curves, zone_curves, zone_wind_sun
from .market import THERMAL, Market, reaction_price
from .parallel import parallel
from .settings import SETTINGS
from .slopes import moments, slopes
from .source import FUELLED, TECHNOLOGIES

S = SETTINGS.level


@dataclass
class Fit:
    """m = month, given by its first day; z = zone; t = technology; h = hour; d = day."""

    curves: dict  # (m, z, t) -> (price, share of capacity)
    wind_sun: dict  # (m, z, 'wind' or 'sun') -> (price, share of the forecast)
    slopes: dict  # (m, t) -> factor
    capacity: np.ndarray  # [z, t, d] MW
    level: np.ndarray  # [z, t, h] recent output at this hour
    recent_share: np.ndarray  # [z, t, h] what the curve gives at the prices of those same days
    shift: np.ndarray  # [z, h] recent balance minus everything the model knows


def outage_strength(technology):
    return S.nuclear_outage if technology == "nuclear" else S.thermal_outage


def levels(m: Market, z, curves, wind_sun, capacity):
    """Level, recent share and balance shift of one zone."""
    cal, s, days, n = m.cal, m.s, m.level_days, len(TECHNOLOGIES)
    output, price = s.output[z, :n].astype(float), s.price[z]
    balance = s.net_export[z] + s.net_outside[z] + s.load[z]
    # an hour in which the zone reported nothing is left out everywhere; one technology not reported counts as 0
    seen = np.isfinite(output).any(0) & np.isfinite(s.net_export[z] + price + s.load[z])
    output = np.where(seen, np.nan_to_num(output), np.nan)
    level = np.full((n, cal.n_hours), np.nan)
    recent_share, shift = level.copy(), level[0].copy()
    for t, technology in enumerate(TECHNOLOGIES):
        if np.isfinite(capacity[t]).any():
            level[t] = cal.lag_mean(output[t], days)
            if technology in FUELLED:
                usual = cal.lag_mean(capacity[t][cal.day], days)
                now = usual + outage_strength(technology) * (capacity[t][cal.day] - usual)
                level[t] *= np.clip(now / usual, 0, S.max_scale)
    for a, b in m.months:
        # the month's own curves, also for the days before it that its first levels are taken from
        window, month = (cal.day >= a - S.last_day - 1) & (cal.day < b), (cal.day >= a) & (cal.day < b)
        p, d = price[window], cal.day[window]
        rest = balance[window].astype(float)
        for kind in ("wind", "sun"):
            rest = rest - getattr(s, kind)[z][window] * (np.interp(p, *wind_sun[a, z, kind]) if (a, z, kind) in wind_sun else 1.0)
        for t, technology in enumerate(TECHNOLOGIES):
            if (a, z, t) not in curves:
                continue
            rest = rest - (-1 if technology == "pumping" else 1) * output[t][window]
            x = reaction_price(technology, p, m.day_price[z][d], m.week_price[z][d], m.gas_cost[d])
            share = np.full(cal.n_hours, np.nan)
            share[window] = np.where(seen[window], np.interp(x, *curves[a, z, t]), np.nan)
            recent_share[t, month] = cal.lag_mean(share, days)[month]
        r = np.full(cal.n_hours, np.nan)
        r[window] = rest
        shift[month] = cal.lag_mean(r, days)[month]
    # nothing reported in the whole window: the last known level, share and shift of this hour
    for d in range(cal.index(S.kept_from), cal.n_days):
        i = np.arange(cal.first[d], cal.end[d])[~np.isfinite(shift[cal.hours_of(d)])]
        before = cal.at[d - 1, cal.hour[i]]
        level[:, i], recent_share[:, i], shift[i] = level[:, before], recent_share[:, before], shift[before]
    return level.astype("f4"), recent_share.astype("f4"), shift


def capacity_now(m: Market, capacity):
    """Capacity of coal, gas and lignite: that of the level's days, moved by the part of a known outage that counts."""
    capacity = capacity.copy()
    for t in map(TECHNOLOGIES.index, THERMAL):
        usual = nanmean([np.pad(capacity[:, t], ((0, 0), (k, 0)), constant_values=np.nan)[:, :-k] for k in m.level_days], 0)
        capacity[:, t] = usual + S.thermal_outage * (capacity[:, t] - usual)
    return capacity


def fit(m: Market, workers=1):
    zones = range(len(m.zones))
    by_zone = parallel(lambda z: zone_curves(m, z), zones, workers)
    curves = {(a, z, t): f for z, (c, _, _) in enumerate(by_zone) for (a, t), f in c.items()}
    wind_sun = wind_sun_curves(m, parallel(lambda z: zone_wind_sun(m, z), zones, workers))
    capacity, share = np.stack([c for _, c, _ in by_zone]), [s for _, _, s in by_zone]

    two_weeks = range(SETTINGS.slope.first_day, SETTINGS.slope.last_day + 1)
    deviation = lambda x: x - m.cal.lag_mean(x, two_weeks)  # noqa: E731
    total = [deviation(x.sum(0)) for x in (m.s.wind, m.s.sun, np.nan_to_num(m.s.load))]
    factors = slopes(m, parallel(lambda z: moments(m, z, capacity[z], share[z], deviation, total), zones, workers))

    found = parallel(lambda z: levels(m, z, curves, wind_sun, capacity[z]), zones, workers)
    level, recent_share, shift = (np.stack(x) for x in zip(*found))
    return Fit(curves, wind_sun, factors, capacity_now(m, capacity), level, recent_share, shift)
