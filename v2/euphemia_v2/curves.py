"""Measured curves: the share of its capacity a technology runs at each price, from the past year, renewed monthly."""

import numpy as np

from .calendar import rolling
from .market import PUMPS, Market, reaction_price
from .settings import SETTINGS
from .source import FUELLED, OUTPUT, TECHNOLOGIES

S, W = SETTINGS.curves, SETTINGS.wind_sun


def rising(y, weight):
    """Closest rising sequence to y (pooled adjacent violators)."""
    mean, total, count = [], [], []
    for value, w in zip(y, weight):
        mean.append(value), total.append(w), count.append(1)
        while len(mean) > 1 and mean[-2] > mean[-1]:
            w = total[-1] + total[-2]
            mean[-2] = (mean[-1] * total[-1] + mean[-2] * total[-2]) / w
            total[-2] = w
            count[-2] += count[-1]
            mean.pop(), total.pop(), count.pop()
    return np.repeat(mean, count)


def fit_curve(price, share, bins=S.bins, falling=False):
    """Rising curve through equal-count price bins: (mean price, share) per bin; None from too few hours."""
    given = np.isfinite(price) & np.isfinite(share)
    x, y, sign = price[given], share[given], -1 if falling else 1
    if len(x) < S.min_hours:
        return None
    edges = np.unique(np.quantile(x, np.linspace(0, 1, bins + 1)))
    if len(edges) <= S.min_bins:
        return None
    k = np.clip(np.searchsorted(edges, x, "right") - 1, 0, len(edges) - 2)
    n = np.bincount(k, minlength=len(edges) - 1)
    used = n > 0
    mean = lambda v: np.bincount(k, v, len(edges) - 1)[used] / n[used]  # noqa: E731
    return mean(x), sign * rising(mean(sign * y), n[used])


def trailing(x, days, how):
    """Over the `days` newest days of output known at the gate, if at least half of them are there."""
    return rolling(x, days, SETTINGS.gate.output_lag, how, max(1, int(days * SETTINGS.capacity.window_share)))[0]


def capacity(m: Market, z, t, output):
    """[day] MW a technology can run at. Those with outage messages: what it showed plus what was out, less what is out now."""
    c = SETTINGS.capacity
    peak = m.cal.day_max(output[None])[0]
    top = trailing(peak, S.days, "max")
    if TECHNOLOGIES[t] in FUELLED:
        out = m.s.outage[z, t]
        whole = rolling(peak + out, S.days, SETTINGS.gate.output_lag, "quantile", c.min_days, q=c.quantile)[0]
        now = np.minimum(whole, c.max_ratio * top) - out
        shown = trailing(peak, S.week, "max") - np.maximum(out - trailing(out, S.week, "mean"), 0)
        top = np.fmax(np.fmax(now, shown), c.floor_share * top)
    return np.maximum(top, c.floor_mw)


def zone_curves(m: Market, z):
    """For one zone: curves {(month, technology): (price, share)}, capacity [technology, day], and the share each curve gives
    at the settled price of every hour of its own month [technology, hour]."""
    cal, price, n = m.cal, m.s.price[z], len(TECHNOLOGIES)
    curves, cap, share = {}, np.full((n, cal.n_days), np.nan), np.full((n, cal.n_hours), np.nan)
    for t, technology in enumerate(TECHNOLOGIES):
        raw = m.s.output[z, t].astype(float)
        if not np.isfinite(raw).any():
            continue
        output = np.nan_to_num(raw) if technology in PUMPS else raw  # pumps not reported are idle
        cap[t] = capacity(m, z, t, output)
        used = np.minimum(output / cap[t][cal.day], 1)
        x = reaction_price(technology, price, m.day_price[z][cal.day], m.week_price[z][cal.day], m.gas_cost[cal.day])
        for a, b in m.months:
            year = past_year(cal, a) & (cal.day >= S.skipped_days)
            if np.isfinite(raw[year]).mean() < S.in_use_share or np.nanmean(raw[year]) < S.in_use_mw:
                continue
            f = fit_curve(x[year], used[year], falling=technology == "pumping")
            if f is not None:
                curves[a, t] = f
                month = (cal.day >= a) & (cal.day < b)
                share[t, month] = np.interp(x[month], *f)
    return curves, cap, share


def past_year(cal, a):
    """Hours of the year of output known at the gate of day a, the first of a month."""
    newest = a - SETTINGS.gate.output_lag
    return (cal.day > newest - S.days) & (cal.day <= newest)


def zone_wind_sun(m: Market, z):
    """{(month, 'wind' or 'sun'): (price, share of forecast that runs, mean forecast)} and {month: lowest price of the year}."""
    cal, p, edges = m.cal, m.s.price[z], np.array(W.bins, float)
    n_bins, curves, lowest = len(edges) - 1, {}, {}
    price_bin = np.clip(np.searchsorted(edges, p, "right") - 1, 0, n_bins - 1)
    for a, _ in m.months:
        year = past_year(cal, a)
        lowest[a] = np.nanmin(p[year]) if np.isfinite(p[year]).any() else np.nan
        for kind in ("wind", "sun"):
            made, forecast = m.s.output[z, OUTPUT.index(kind)].astype(float), getattr(m.s, kind)[z]
            peak = np.nanmax(forecast[cal.day <= a - SETTINGS.gate.output_lag])
            q = year & (forecast > W.min_forecast * peak) & np.isfinite(made) & np.isfinite(p)
            if q.sum() < W.min_hours:
                continue
            # normal output at a forecast of this size, at prices where nothing is switched off
            size = np.quantile(forecast[q], np.linspace(0, 1, W.classes + 1))
            k = np.clip(np.searchsorted(size, forecast, "right") - 1, 0, W.classes - 1)
            high = q & (p > W.normal_price)
            normal = np.bincount(k[high], made[high], W.classes) / np.maximum(np.bincount(k[high], minlength=W.classes), 1)
            expected = np.bincount(price_bin[q], normal[k][q], n_bins)
            ran = np.bincount(price_bin[q], made[q], n_bins) / np.maximum(expected, 1)
            hours = np.bincount(price_bin[q], minlength=n_bins)
            g = hours >= W.min_bin_hours
            mean_price = np.bincount(price_bin[q], p[q], n_bins)[g] / hours[g]
            curve = np.clip(rising(ran[g], expected[g]) / max(ran[-1], 1e-9), 0, 1)
            curves[a, kind] = mean_price, curve, np.nanmean(forecast[year])
    return curves, lowest


def wind_sun_curves(m: Market, by_zone):
    """One curve for wind and one for sun for all of Europe, then off just below each zone's own lowest price of the past
    year. {(month, zone, kind): (price, share)}"""
    curves, grid = {}, np.array(W.grid, float)
    for a, _ in m.months:
        for kind in ("wind", "sun"):
            found = [c[a, kind] for c, _ in by_zone if (a, kind) in c]
            if not found:
                continue
            mean = np.average([np.interp(grid, x, y) for x, y, _ in found], 0, weights=[w for _, _, w in found])
            share = np.maximum.accumulate(mean)
            for z, (_, lowest) in enumerate(by_zone):
                off = np.fmax(lowest[a] - W.off_margin, W.off_lowest)
                on = grid > off
                curves[a, z, kind] = (
                    np.r_[off - 1, off, grid[on]],
                    np.r_[0, np.interp(off, grid, share), share[on]],
                )
    return curves
