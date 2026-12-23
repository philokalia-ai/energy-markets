"""One factor per technology: does its output move as the curve says when the price moves for outside reasons?

Price and output move together for many reasons, so the plain curve can be too steep or too flat. The factor is estimated by
two-stage least squares on deviations from the mean of the last two weeks. What moves the price from outside: the zone's own
load less wind and sun, and the wind, sun and load of all other zones.
"""

import numpy as np

from .market import PUMPS, Market
from .settings import SETTINGS
from .source import TECHNOLOGIES

S = SETTINGS.slope
# columns: 0 output, 1 what the curve says, 2 one, 3 weekend, 4 own net load, 5-7 other zones' wind, sun, load
CAUSES, OUTSIDE = [1, 2, 3], [2, 3, 4, 5, 6, 7]


def moments(m: Market, z, capacity, share, deviation, total):
    """{technology: [day, 8, 8]} sums of products of the columns, day by day, so that any window can be added up."""
    cal, s = m.cal, m.s
    load = np.nan_to_num(s.load[z])
    shocks = [deviation(s.load[z] - s.wind[z] - s.sun[z])]
    shocks += [t - deviation(own) for t, own in zip(total, (s.wind[z], s.sun[z], load))]
    weekend = (cal.dates.day_of_week.values >= 5)[cal.day] * 1.0
    result = {}
    for t, technology in enumerate(TECHNOLOGIES):
        y = s.output[z, t].astype(float)
        if not np.isfinite(y).any():
            continue
        y = np.nan_to_num(y) if technology in PUMPS else y
        x = np.stack([deviation(y), capacity[t][cal.day] * deviation(share[t]), np.ones(len(y)), weekend, *shocks], 1)
        x = np.where(np.isfinite(x).all(1)[:, None], x, 0)
        x = x / np.r_[1, 1, 1, 1, x[:, 4:].std(0) + 1e-9]
        products = np.zeros((cal.n_days, 8, 8))
        for i in range(8):
            for j in range(i, 8):
                products[:, i, j] = products[:, j, i] = np.bincount(cal.day, x[:, i] * x[:, j], cal.n_days)
        result[t] = products
    return result


def two_stage(g):
    first = g[np.ix_(CAUSES, OUTSIDE)] @ np.linalg.pinv(g[np.ix_(OUTSIDE, OUTSIDE)])
    return (np.linalg.pinv(first @ g[np.ix_(OUTSIDE, CAUSES)]) @ (first @ g[OUTSIDE, 0]))[0]


def slopes(m: Market, by_zone):
    """{(month, technology): factor}: the zones' own estimates, weighted by how much the curve moved there."""
    result = {}
    for a in m.month_starts:
        if a < m.cal.index(S.first_month):
            continue
        end = a - SETTINGS.gate.output_lag + 1
        begin = max(end - SETTINGS.curves.days, m.cal.index(S.history_from))
        for t in range(len(TECHNOLOGIES)):
            g = [zone[t][begin:end].sum(0) for zone in by_zone if t in zone]
            if g:
                weight = np.array([x[1, 1] for x in g])
                mean = weight @ np.array([two_stage(x) for x in g]) / max(weight.sum(), 1e-9)
                result[a, t] = float(np.clip(mean, S.low, S.high))
    return result
