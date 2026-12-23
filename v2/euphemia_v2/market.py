"""Checked inputs with what follows from them directly: mean prices, fuel cost, months, the days a level is taken from."""

import numpy as np
import pandas as pd

from .calendar import rolling
from .checks import check
from .settings import SETTINGS
from .source import Source

S = SETTINGS.curves
THERMAL = ("lignite", "coal", "gas")
PUMPS = ("pumped", "pumping")


class Market:
    def __init__(self, raw: Source):
        self.s, self.notes = check(raw)
        self.cal, self.zones = self.s.calendar, self.s.zones
        s, cal = self.s, self.cal
        self.day_price = cal.day_mean(s.price)  # [zone, day]
        self.known_day_price = pd.DataFrame(self.day_price.T).ffill().values.T
        week = rolling(self.day_price, S.week, 1, "mean", S.week_min_days)  # the week before each day
        self.week_price = pd.DataFrame(week.T).ffill().values.T
        self.gas_cost = s.gas / S.gas_efficiency
        self.level_days = range(SETTINGS.level.first_day, SETTINGS.level.last_day + 1)
        self.month_starts = [cal.index(d) for d in pd.date_range(S.first_month, cal.dates[-1], freq="MS")]
        self.months = list(zip(self.month_starts, self.month_starts[1:] + [cal.n_days]))  # first day, last + 1

    def month_of(self, d):
        return max(m for m in self.month_starts if m <= d)


def reaction_price(technology, price, day_price, week_price, gas_cost):
    """The price a technology reacts to: its curve is a function of this."""
    if technology in THERMAL:
        return S.half_day * price + (1 - S.half_day) * day_price - (gas_cost if technology == "gas" else 0)
    if technology in PUMPS:
        return price - day_price
    if technology == "reservoir":
        return price / np.maximum(week_price, S.reservoir_floor)
    return price
