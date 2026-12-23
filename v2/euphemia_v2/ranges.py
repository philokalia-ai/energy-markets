"""An 80% range around the published price, from recent errors: no extra clearing.

The 10% and 90% quantiles of the last 90 days' errors, per zone and four-hour block of the day, added to the price. It holds
78% of hours. When the settled price is above 200 EUR/MWh it is far too narrow: it held 34% of such hours on the tuning year and
26% on the test year. Say so wherever it is shown.
"""

import numpy as np

from .market import Market
from .settings import SETTINGS

S = SETTINGS.ranges


def price_range(m: Market, price, first, last):
    """price [zone, hour] published, on days first..last and before -> low, high [zone, hour]; NaN with too few past days."""
    cal = m.cal
    low, high = np.full(price.shape, np.nan), np.full(price.shape, np.nan)
    error, block = m.s.price - price, cal.hour // S.block_hours
    for d in range(first, last + 1):
        past = (cal.day >= d - S.days) & (cal.day < d)  # settled prices are known to the day before delivery
        for b in range(24 // S.block_hours):
            e, now = error[:, past & (block == b)], (cal.day == d) & (block == b)
            enough = np.isfinite(e).sum(1) >= S.min_days * S.block_hours
            if enough.any() and now.any():
                q = np.nanquantile(e[enough], [S.low, S.high], axis=1)
                low[np.ix_(enough, now)] = price[np.ix_(enough, now)] + q[0][:, None]
                high[np.ix_(enough, now)] = price[np.ix_(enough, now)] + q[1][:, None]
    return low, high
