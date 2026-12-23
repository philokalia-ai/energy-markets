"""Hours and local delivery days. Series are arrays [..., hour]; a delivery day is a day in Brussels time (23, 24 or 25 hours).

Days are numbered from the first day of the history. `at[d, h]` is the position of local hour h of day d; the hour skipped
in spring takes the next one, of the hour repeated in autumn the first counts.
"""

import warnings

import numpy as np
import pandas as pd

from .settings import SETTINGS

HOUR = pd.Timedelta(hours=1)


def nanmean(a, axis=None):
    with warnings.catch_warnings():
        warnings.simplefilter("ignore", RuntimeWarning)  # the mean of nothing is missing
        return np.nanmean(a, axis)


class Calendar:
    def __init__(self, last_day, start=SETTINGS.history.start):
        self.start = pd.Timestamp(start)
        end = (pd.Timestamp(last_day) + pd.Timedelta(days=1)).tz_localize("Europe/Brussels").tz_convert("UTC")
        self.hours = pd.date_range(self.start, end.tz_localize(None), freq="h", inclusive="left")
        local = self.hours.tz_localize("UTC").tz_convert("Europe/Brussels")
        self.day = np.asarray((pd.DatetimeIndex(local.date) - self.start).days)
        self.hour = np.asarray(local.hour)
        self.n_hours, self.n_days = len(self.hours), int(self.day[-1]) + 1
        self.first = np.searchsorted(self.day, np.arange(self.n_days))
        self.end = np.searchsorted(self.day, np.arange(self.n_days), "right")
        self.dates = pd.date_range(self.start, periods=self.n_days)
        self.at = np.full((self.n_days, 24), -1)
        for i in range(self.n_hours - 1, -1, -1):
            self.at[self.day[i], self.hour[i]] = i
        for h in range(22, -1, -1):
            self.at[:, h] = np.where(self.at[:, h] < 0, self.at[:, h + 1], self.at[:, h])
        self._lags = {}

    def index(self, date):
        return (pd.Timestamp(date) - self.start).days

    def hours_of(self, d):
        return slice(self.first[d], self.end[d])

    def lag(self, a, days):
        """Value at the same local hour, `days` days earlier."""
        if days not in self._lags:
            d = self.day - days
            self._lags[days] = np.where(d >= 0, self.at[np.maximum(d, 0), self.hour], -1)
        i = self._lags[days]
        return np.where(i >= 0, a[..., np.maximum(i, 0)], np.nan)

    def lag_mean(self, a, days):
        return nanmean([self.lag(a, k) for k in days], 0)

    def day_mean(self, a):
        """[..., hour] -> [..., day]; missing for days with too few hours."""
        a = np.atleast_2d(a)
        given = np.isfinite(a)
        n = np.stack([np.bincount(self.day, g, self.n_days) for g in given])
        s = np.stack([np.bincount(self.day, np.where(g, np.nan_to_num(v), 0), self.n_days) for g, v in zip(given, a)])
        return np.where(n > SETTINGS.fallback.day_min_hours, s / np.maximum(n, 1), np.nan)

    def day_any_mean(self, a):
        """Daily mean of whatever hours there are."""
        given = np.isfinite(a)
        n = np.add.reduceat(given, self.first, 1)
        return np.where(n > 0, np.add.reduceat(np.where(given, a, 0), self.first, 1) / np.maximum(n, 1), np.nan)

    def day_max(self, a):
        return np.fmax.reduceat(a, self.first, 1)


def rolling(x, days, lag, how, min_days, **kw):
    """Statistic `how` of [series, day] over the `days` days ending `lag` days before each day."""
    window = pd.DataFrame(np.atleast_2d(x).T).shift(lag).rolling(days, min_periods=min_days)
    return getattr(window, how)(**kw).values.T
