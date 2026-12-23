"""Which links exist and how much they can carry, as known at the gate: from ENTSO-E flows, prices and published day-ahead
capacities only."""

import numpy as np

from .settings import SETTINGS
from .source import Source

S = SETTINGS.links


class Links:
    def __init__(self, s: Source):
        self.s, self.cal = s, s.calendar
        zone = {z: k for k, z in enumerate(s.zones)}
        self.start = np.array([zone[a] for a, _ in s.links])
        self.stop = np.array([zone[b] for _, b in s.links])
        self.back = np.array([s.links.index((b, a)) for a, b in s.links])  # the same link the other way round
        self.rise = s.price[self.stop] - s.price[self.start]

    def exist(self, d):
        """[link] True if used in either direction in the past year; the list is renewed on the first of each month."""
        month = self.cal.index(self.cal.dates[d].replace(day=1))
        newest = month - SETTINGS.gate.output_lag
        year = (self.cal.day >= newest - S.past_days + 1) & (self.cal.day <= newest)
        used = (self.s.flow[:, year] > S.min_mw).sum(1) >= S.min_hours
        return used | used[self.back]

    def sized(self, d):
        """[block of UTC hours, link] MW, from flows and prices. A flow shows the link's capacity only when the price rose
        across it, i.e. when it was full; otherwise the capacity was at least that flow. The quantile of the capacity
        distribution under such one-sided observations is the Kaplan-Meier estimate."""
        n, blocks = S.sized_days * 24, 24 // S.block_hours
        end = np.searchsorted(self.cal.day, d - SETTINGS.gate.output_lag + 1)
        i = np.arange(end - n, end)
        i = i[np.argsort(self.cal.hours[i].hour // S.block_hours, kind="stable")].reshape(blocks, -1)
        flow = self.s.flow[:, i].transpose(1, 2, 0)  # [block, hour, link]
        full = (self.rise[:, i].transpose(1, 2, 0) > S.full_rise) & ~np.isnan(flow)
        highest = np.nan_to_num(np.fmax.reduce(flow, 1))
        flow = np.where(np.isnan(flow), -1.0, flow)
        order = np.argsort(flow - 0.001 * full, 1, kind="stable")  # at equal flow, full hours first
        flow, full = np.take_along_axis(flow, order, 1), np.take_along_axis(full, order, 1)
        left = np.arange(flow.shape[1], 0, -1)[None, :, None]
        larger = np.cumprod(np.where(full, 1 - 1 / left, 1.0), 1)  # share of hours with a larger capacity
        reached = larger <= 1 - S.sized_quantile + 1e-9
        at = np.take_along_axis(flow, reached.argmax(1)[:, None], 1)[:, 0]
        return np.where(reached.any(1), at, highest)

    def capacity(self, d):
        """[hour of day d, link] MW; 0 for a link that does not exist."""
        i = self.cal.hours_of(d)
        c = np.full((len(self.s.links), i.stop - i.start), np.nan)
        for k in range(SETTINGS.gate.price_lag, S.back_days + 1):
            older = self.s.capacity[:, self.cal.at[d - k, self.cal.hour[i]]]
            c = np.where(np.isnan(c), older, c)
        sized = self.sized(d)[self.cal.hours[i].hour // S.block_hours].T
        c = np.where(np.isnan(c), sized, c)
        c[~self.exist(d)] = 0
        return c.T
