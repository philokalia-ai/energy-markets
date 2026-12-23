"""The bid curves of one delivery day: net supply of every zone and hour at the prices of GRID."""

import numpy as np

from .calendar import nanmean, rolling
from .fit import Fit
from .market import Market, reaction_price
from .settings import SETTINGS
from .source import TECHNOLOGIES

S = SETTINGS.bids
GRID = np.r_[S.grid_low, np.arange(*S.grid_middle), np.arange(*S.grid_upper), S.grid_high].astype(float)


class Bids:
    def __init__(self, m: Market, fit: Fit):
        self.m, self.fit, self.cal = m, fit, m.cal
        lag = SETTINGS.gate.output_lag
        mean_load = rolling(self.cal.day_mean(m.s.load), S.response_days, lag, "mean", S.response_min_days)
        self.response = S.response * mean_load  # [zone, day] MW per EUR/MWh
        self.recent_price = self.cal.lag_mean(m.s.price, m.level_days)
        self.outside = np.nan_to_num(self.cal.lag(m.s.net_outside, lag))

    def technology(self, z, t, d, day_price):
        """[hour, GRID] MW: recent output + slope x capacity x (share at this price - share at recent prices).
        None if the zone does not use it. Pumping is positive here."""
        a, i = self.m.month_of(d), self.cal.hours_of(d)
        if (a, z, t) not in self.fit.curves:
            return None
        level = np.nan_to_num(self.fit.level[z, t, i]).astype(float)[:, None]
        capacity = self.fit.capacity[z, t, d]
        if not np.isfinite(capacity):
            return np.broadcast_to(level, (len(level), len(GRID)))
        x = reaction_price(TECHNOLOGIES[t], GRID, day_price, self.m.week_price[z, d], self.m.gas_cost[d])
        recent = self.fit.recent_share[z, t, i].astype(float)
        recent = np.where(np.isfinite(recent), recent, np.clip(level[:, 0] / capacity, 0, 1))[:, None]
        change = self.fit.slopes[a, t] * capacity * (np.interp(x, *self.fit.curves[a, z, t])[None] - recent)
        return np.clip(level + change, 0, np.maximum(capacity, level.max()))

    def technologies(self, d, day_price):
        """[hour, zone, GRID], for given day mean prices [zone]."""
        i = self.cal.hours_of(d)
        total = np.zeros((i.stop - i.start, len(self.m.zones), len(GRID)))
        for t, name in enumerate(TECHNOLOGIES):
            for z in range(len(self.m.zones)):
                mw = self.technology(z, t, d, day_price[z])
                if mw is not None:
                    total[:, z] += -mw if name == "pumping" else mw
        return total

    def wind_or_sun(self, kind, z, d):
        a, forecast = self.m.month_of(d), getattr(self.m.s, kind)[z, self.cal.hours_of(d)][:, None]
        curve = self.fit.wind_sun.get((a, z, kind))
        return forecast * (np.ones(len(GRID)) if curve is None else np.interp(GRID, *curve))

    def rest(self, d):
        """[hour, zone, GRID] what does not depend on the day's mean price: wind, sun, load, outside exchange of two days
        before, balance shift, and a small response around last week's price."""
        i = self.cal.hours_of(d)
        total = np.zeros((i.stop - i.start, len(self.m.zones), len(GRID)))
        for kind in ("wind", "sun"):
            for z in range(len(self.m.zones)):
                total[:, z] += self.wind_or_sun(kind, z, d)
        fixed = np.nan_to_num(self.fit.shift[:, i]) - self.m.s.load[:, i] - self.outside[:, i]
        response = self.response[None, :, d, None] * (GRID - self.recent_price[:, i].T[..., None])
        return total + (fixed.T[..., None] + response)

    def last_price(self, d):
        """[zone, hour of d] the newest settled price at the same hour, else the mean of all zones."""
        i, price = self.cal.hours_of(d), self.m.s.price
        p = np.full((len(self.m.zones), i.stop - i.start), np.nan)
        for k in range(1, S.hold_price_days + 1):
            p = np.where(np.isnan(p), price[:, self.cal.at[max(d - k, 0), self.cal.hour[i]]], p)
        return np.where(np.isfinite(p), p, np.nan_to_num(nanmean(p, 0)))

    def held(self, z, d):
        """[hour, GRID] a zone whose curve cannot be built: last week's net export, almost fixed, around its newest price."""
        i = self.cal.hours_of(d)
        export = np.nan_to_num(self.cal.lag_mean(self.m.s.net_export, self.m.level_days)[z, i])
        load = np.fmax(nanmean(self.m.s.load[z]), S.hold_load)
        return export[:, None] + S.response * load * (GRID[None] - self.last_price(d)[z][:, None])
