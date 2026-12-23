"""Prices of delivery days: clear without learning, move each zone's bids by part of yesterday's miss, clear again, and publish
a price pulled part of the way to yesterday's."""

from dataclasses import dataclass, field

import numpy as np

from .bids import GRID, Bids
from .calendar import nanmean
from .checks import summary
from .clearing import clear, duality_gap
from .fit import Fit
from .links import Links
from .market import Market
from .parallel import parallel
from .settings import SETTINGS

S, L = SETTINGS.settle, SETTINGS.learning


@dataclass
class Day:
    day: int
    price: np.ndarray  # [hour, zone] where the bids cross
    net_export: np.ndarray  # [hour, zone]
    day_mean: np.ndarray  # [zone] mean price used in the last pass: with it the bids can be rebuilt exactly
    passes: int = 0
    gap: float = 0.0  # EUR: duality gap of the last pass, summed over the day
    held: list = field(default_factory=list)  # zones without a usable curve, held at last week's net export
    failure: str = ""  # why the day could not be cleared; its prices are then yesterday's

    @property
    def traded(self):
        """MWh traded between zones: net exports, which equal the net imports."""
        return np.abs(self.net_export).sum() / 2


class Clearing:
    def __init__(self, m: Market, fit: Fit):
        self.m, self.bids, self.links, self.cal = m, Bids(m, fit), Links(m.s), m.cal

    def day(self, d, move=None, start=None, batteries=()):
        """Clear day d. move [zone, hour of d] = EUR/MWh by which all bids of a zone are moved; start [zone] = first guess of
        the day's mean price. A day that cannot be cleared takes yesterday's prices and says why."""
        i = self.cal.hours_of(d)
        move = np.zeros((len(self.m.zones), i.stop - i.start)) if move is None else move
        start = self.m.known_day_price[:, d - 1] if start is None else start
        try:
            return self.settle(d, move, start, batteries)
        except Exception as e:  # whatever goes wrong on one day must not stop the others
            missing = np.full(len(self.m.zones), np.nan)
            price = self.bids.last_price(d).T
            return Day(d, price, np.full(price.shape, np.nan), missing, failure=f"{type(e).__name__}: {e}"[:200])

    def settle(self, d, move, mean, batteries):
        """Thermal plant follows the day's mean price, which is a result: repeat until the mean used is the mean found."""
        rest, capacity = self.bids.rest(d), self.links.capacity(d)
        held = np.flatnonzero(~np.isfinite(rest).all((0, 2)) | ~np.isfinite(mean))
        mean = np.where(np.isfinite(mean), mean, 0.0)
        fixed = {z: self.bids.held(z, d) for z in held}
        prices = np.broadcast_to(GRID, rest.shape) + move.T[..., None]
        fleet = [(self.m.zones.index(b.zone), b) for b in batteries]
        thresholds, hour_limit = [None] * len(fleet), S.hour_battery if fleet else S.hour
        most = S.passes_battery if fleet else S.passes
        step, n, price, fine_price, before = S.coarse_step, 0, None, None, None
        while True:
            n += 1
            mw = rest + self.bids.technologies(d, mean)
            for z in held:
                mw[:, z] = fixed[z]
            if price is not None:
                for k, (z, b) in enumerate(fleet):
                    new = b.thresholds(price[:, z])
                    old = thresholds[k]
                    thresholds[k] = new if old is None else old + SETTINGS.battery.damping * (new - old)
                    mw[:, z] += b.net_supply(prices[:, z], thresholds[k])
            mw = np.maximum.accumulate(mw, -1)
            price, flow, net = clear(prices, mw, self.links.start, self.links.stop, capacity, step)
            found = price.mean(0)
            miss, fine = np.abs(found - mean).max(), step == S.fine_step
            moved = np.inf if fine_price is None else np.abs(price - fine_price).max()
            fine_price = price if fine else None
            if fine and (miss < S.day_mean and moved < hour_limit or n >= most):
                break
            if miss < S.fine_below or n >= most - 1:
                step = S.fine_step
            before, mean = (mean, found), mean + self.step(mean, found, before) * (found - mean)
        gap = duality_gap(price, flow, net, prices, mw, self.links.start, self.links.stop, capacity).sum()
        result = Day(d, price, net, mean, n, gap, list(held))
        if gap > SETTINGS.clearing.gap_limit * result.traded:
            raise RuntimeError(f"not proved optimal: duality gap {gap:.0f} EUR")
        return result

    @staticmethod
    def step(mean, found, before):
        """How far to go towards the day mean found, per zone: from how the answer moved last time, else half way."""
        step = np.full(len(mean), S.damping)
        if before is not None:
            used, gave = mean - before[0], found - before[1]
            k = np.abs(used) > S.min_move
            response = np.clip(gave[k] / used[k], S.slope_low, S.slope_high)
            step[k] = np.clip(1 / (1 - response), S.damping_low, S.damping_high)
        return step


@dataclass
class Result:
    """[zone, hour] or [zone, day]; NaN outside the days cleared."""

    first: int
    last: int
    price: np.ndarray  # published
    price_cross: np.ndarray  # where the bids cross
    price_unlearned: np.ndarray  # without learning
    move: np.ndarray  # EUR/MWh by which the bids were moved
    pull: np.ndarray  # [zone, day] weight of yesterday's price in the published one
    net_export: np.ndarray
    day_mean: np.ndarray  # [zone, day] mean price used in the last pass
    days: list  # Day by Day, the learned pass, the days before `first` that the pull learns from included
    fallbacks: list  # (input, fault, fallback, where, hours) used in first..last


def spread(m: Market, days, name):
    a = np.full((len(m.zones), m.cal.n_hours), np.nan)
    for x in days:
        a[:, m.cal.hours_of(x.day)] = getattr(x, name).T
    return a


def pulled(m: Market, price):
    """Published price, and the weight of yesterday's: per zone the one of 0, 0.1 .. 1 that was best on the last 90 days."""
    cal, settled = m.cal, m.s.price
    back = cal.lag(settled, SETTINGS.gate.price_lag) - price  # from the crossing to yesterday's price
    weights = np.arange(L.pull_steps + 1) / L.pull_steps
    error = np.stack([cal.day_mean(np.abs(price + w * back - settled)) for w in weights])  # [weight, zone, day]
    result, pull = price.copy(), np.zeros((len(m.zones), cal.n_days))
    for d in np.unique(cal.day[np.isfinite(price).any(0)]):
        past = error[:, :, max(d - L.pull_days, 0) : d]
        n = np.isfinite(past[0]).sum(1)
        best = weights[np.nan_to_num(nanmean(past, 2)).argmin(0)]
        pull[:, d] = best * n / (n + L.pull_shrink)
        i = cal.hours_of(d)
        result[:, i] = price[:, i] + pull[:, [d]] * np.nan_to_num(back[:, i])
    return result, pull


def run(m: Market, fit: Fit, first, last, workers=1):
    """Prices of the delivery days first..last (dates), and of the 90 days before them that the pull learns from."""
    cal, clearing = m.cal, Clearing(m, fit)
    first, last = cal.index(first), cal.index(last)
    begin = max(first - L.pull_days, cal.index(L.first_day))
    plain = parallel(clearing.day, range(begin - 1, last + 1), workers)
    unlearned = spread(m, plain, "price")
    move = L.share * cal.lag(m.s.price - unlearned, SETTINGS.gate.price_lag)
    move = np.nan_to_num(move)  # no settled price, no learning

    def learned(d):
        i, x = cal.hours_of(d), plain[d - begin + 1]
        start = x.price.mean(0) + move[:, i].mean(1) if not x.failure else None
        return clearing.day(d, move[:, i], start)

    days = parallel(learned, range(begin, last + 1), workers)
    cross = spread(m, days, "price")
    price, pull = pulled(m, cross)
    day_mean = np.full((len(m.zones), cal.n_days), np.nan)
    for x in days:
        day_mean[:, x.day] = x.day_mean
    asked = (cal.day >= first) & (cal.day <= last)
    fallbacks = summary(m.notes, asked)
    for x in days:
        if x.day >= first:
            n, date = cal.end[x.day] - cal.first[x.day], cal.dates[x.day].date()
            fallbacks += [("zone", "no usable curve", "held at last week's net export", m.zones[z], n) for z in x.held]
            fallbacks += [(f"day {date}", x.failure, "yesterday's prices", "all", n)] if x.failure else []
    return Result(first, last, price, cross, unlearned, move, pull, spread(m, days, "net_export"), day_mean, days, fallbacks)
