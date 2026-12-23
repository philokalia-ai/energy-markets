"""Added batteries, for scenarios: a fleet given by its power and energy, bidding into the clearing.

It sells more the further the price is above an upper threshold and buys more the further it is below a lower one. The two are
set for each day so that the energy sold is the energy bought less losses, at most its energy, and the spread pays the losses.
Whether it charges before it discharges is not enforced.
"""

from dataclasses import dataclass

import numpy as np

from .settings import SETTINGS

S = SETTINGS.battery


@dataclass
class Battery:
    zone: str
    mw: float
    mwh: float

    def energy_at(self, prices, threshold, width):
        return self.mw * np.clip((prices - threshold) / width + 0.5, 0, 1).sum()

    def threshold(self, prices, energy, width):
        """Threshold above which it sells `energy` over the day."""
        low, high = prices.min() - width, prices.max() + width
        for _ in range(40):  # halving: exact to rounding
            middle = (low + high) / 2
            low, high = (middle, high) if self.energy_at(prices, middle, width) > energy else (low, middle)
        return (low + high) / 2

    def thresholds(self, prices):
        """(sell above, buy below, ramp width) for the day's prices."""
        ordered, n = np.sort(prices), S.range_hours
        width = max(S.ramp * (ordered[-n:].mean() - ordered[:n].mean()), S.min_ramp)
        sell = lambda e: self.threshold(prices, e, width)  # noqa: E731
        buy = lambda e: -self.threshold(-prices, e / S.round_trip, width)  # noqa: E731
        low, high = 0.0, min(self.mwh, S.max_use * self.mw * len(prices) * S.round_trip / (1 + S.round_trip))
        if S.round_trip * sell(high) >= buy(high):
            low = high
        else:
            for _ in range(20):
                middle = (low + high) / 2
                low, high = (middle, high) if S.round_trip * sell(middle) >= buy(middle) else (low, middle)
        return np.array([sell(low), buy(low), width])

    def net_supply(self, price, thresholds):
        sell, buy, width = thresholds
        ramp = lambda x: np.clip(x / width + 0.5, 0, 1)  # noqa: E731
        return self.mw * (ramp(price - sell) - ramp(buy - price))
