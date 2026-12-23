"""Input checks. Every day is compared with its own past only; a bad value is dropped, a missing one gets a named fallback,
and every use is counted. One bad zone or feed never stops the others.

| input | fault looked for | fallback |
|---|---|---|
| load | far from its past year, or from the days before; zero; flat line; missing | same hour a week earlier; gaps over a week: a year earlier, scaled |
| wind, sun | above twice the highest peaks of the past year (whole day), negative; flat line; missing | the same; wind after a week: mean of the last 28 good days |
| settled price | outside the market limits; flat line; missing | no learning and no pull in that hour |
| output | far above its past; nothing reported; one technology not reported while others are | hour left out of the recent level |
| flows between zones | far above their past; missing | hour left out of the level; link: left out of its size |
| exchange with outside zones | far above its past; missing though usually there | last reported day |
| published capacity | far above its past; missing | an older day, else sized from flows |
| outages | far above anything the technology ever produced | the day before |
| gas price | jump; missing; old | last good close; old: warning only |
"""

from dataclasses import dataclass

import numpy as np

from .calendar import nanmean, rolling
from .settings import SETTINGS
from .source import FUELLED, OUTPUT, TECHNOLOGIES, Source

S = SETTINGS.checks
UNITS, FLAT, MISSING = "size (units?)", "flat line", "missing"
LATER = "dropped, then as missing"


@dataclass
class Note:
    input: str
    fault: str
    fallback: str
    where: str
    hours: np.ndarray  # [hour] delivery hours touched


class Checker:
    def __init__(self, calendar):
        self.cal, self.notes = calendar, []

    def note(self, name, fault, fallback, where, hours, lag=0):
        """`lag` = days after which a value is used: a fault is counted in the delivery hours it touches."""
        if lag:
            hours = (self.cal.day >= lag) & hours[self.cal.at[np.maximum(self.cal.day - lag, 0), self.cal.hour]]
        if hours.any():
            self.notes.append(Note(name, fault, fallback, where, hours.copy()))

    # ---- what a normal value looks like

    def past(self, daily, quantile):
        return rolling(daily, S.past_days, 1, "quantile", S.past_min_days, q=quantile)

    def too_big(self, a, floor):
        """Far above the usual peak of its own past year; `floor` = smallest peak that counts, [series, day] or a number."""
        peak = np.maximum(self.past(self.cal.day_max(np.abs(a)), S.usual_peak), floor)
        return np.abs(a) > S.too_big * peak[:, self.cal.day]

    def flat(self, a):
        """Hours in a run of equal non-zero values. A run is judged by the end of each day: nothing later is used."""
        same = (a[:, 1:] == a[:, :-1]) & (a[:, 1:] != 0)
        bad = np.zeros(a.shape, bool)
        for z in np.flatnonzero(same.any(1)):
            starts = np.r_[True, ~same[z]]
            run = np.arange(len(starts)) - np.maximum.accumulate(np.where(starts, np.arange(len(starts)), 0)) + 1
            part = np.cumsum(starts | np.r_[True, np.diff(self.cal.day) > 0]) - 1  # the piece of a run inside one day
            longest = np.zeros(part[-1] + 1, int)
            np.maximum.at(longest, part, run)
            bad[z] = longest[part] >= S.flat_hours
        return bad

    # ---- forecasts of load, wind and sun

    def forecast(self, a, name, zones):
        a = a.copy()
        wrong = self.load_size(a) if name == "load" else self.wind_sun_size(a)
        flat = self.flat(a)
        if name != "load":
            usual = self.past(self.cal.day_max(a), S.usual_peak)
            flat &= a > np.maximum(S.flat_share * usual, S.wind_sun_floor)[:, self.cal.day]
        for z, zone in enumerate(zones):
            self.note(name, UNITS, LATER, zone, wrong[z])
            self.note(name, FLAT, LATER, zone, flat[z] & ~wrong[z])
        a[wrong | flat] = np.nan
        return a

    def load_size(self, a):
        usual = self.past(self.cal.day_any_mean(a), 0.5)[:, self.cal.day]
        wrong = (a < S.load_low * usual) | (a > S.load_high * usual) | (a <= 0)
        # and the day's mean against the day before and the same weekday one and two weeks earlier, as far as believed
        mean = self.cal.day_any_mean(np.where(wrong, np.nan, a))
        week = np.zeros(mean.shape, bool)
        for d in range(14, self.cal.n_days):
            ratio = mean[:, [d]] / mean[:, [d - 1, d - 7, d - 14]]
            week[:, d] = (ratio < S.load_week_low).all(1) | (ratio > S.load_week_high).all(1)
            mean[:, d] = np.where(week[:, d], mean[:, d - 7], mean[:, d])
        return wrong | week[:, self.cal.day] & np.isfinite(a)

    def wind_sun_size(self, a):
        peak = np.maximum(self.past(self.cal.day_max(a), S.wind_sun_peak), S.wind_sun_floor)[:, self.cal.day]
        day = np.logical_or.reduceat(np.abs(a) > S.wind_sun_big * peak, self.cal.first, 1)  # wrong units: the whole day goes
        return day[:, self.cal.day] & np.isfinite(a) | (a < 0)

    def fill(self, a, name, zones):
        """The fallback for missing values, up to the last day. A zone that never had a value stays missing."""
        a, given = a.copy(), np.isfinite(a)
        complete = np.logical_and.reduceat(given, self.cal.first, 1)
        for z in np.flatnonzero(given.any(1)):
            short, long = np.zeros(self.cal.n_hours, bool), np.zeros(self.cal.n_hours, bool)
            own, good = np.where(given[z], a[z], np.nan), np.flatnonzero(complete[z])
            for d in np.flatnonzero(~complete[z]):
                if d < SETTINGS.fallback.week:
                    continue
                i = np.arange(self.cal.first[d], self.cal.end[d])[~given[z, self.cal.hours_of(d)]]
                h, before = self.cal.hour[i], good[good < d]
                gap = before[-1] + 1 if len(before) else d  # first day of the gap
                v = np.full(len(i), np.nan)
                if d - gap >= SETTINGS.fallback.week and gap >= SETTINGS.fallback.gap_days:
                    v = self.long_gap(own, name, d, gap, h)
                    long[i[np.isfinite(v)]] = True
                week = a[z, self.cal.at[d - SETTINGS.fallback.week, h]]  # may itself be filled: the last good week repeats
                a[z, i] = np.where(np.isfinite(v), v, week)
                short[i[~np.isfinite(v) & np.isfinite(week)]] = True
            self.note(name, MISSING, "same hour a week earlier", zones[z], short)
            self.note(
                name, "missing for over a week", "28 good days" if name == "wind" else "a year earlier, scaled", zones[z], long
            )
        return a

    def long_gap(self, own, name, d, gap, h):
        s, at = SETTINGS.fallback, self.cal.at
        recent = nanmean([own[at[k, h]] for k in range(gap - s.gap_days, gap)], 0)
        if name == "wind" or d - s.year - s.sun_days < 0 or gap - s.gap_days - s.year < 0:
            return recent

        def before(k):  # mean over the days before day k
            return nanmean(own[self.cal.first[k - s.gap_days] : self.cal.end[k - 1]])

        size = np.clip(before(gap) / max(before(gap - s.year), 1), s.ratio_low, s.ratio_high)
        near = [0] if name == "load" else range(-s.sun_days, s.sun_days + 1)
        year = size * nanmean([own[at[d - s.year + k, h]] for k in near], 0)
        return np.where(np.isfinite(year), year, recent)

    # ---- settled and measured series

    def drop(self, a, name, keys, floor, fallback, lag, limits=None, flat=False, missing=False):
        """Bad values become missing; `missing` = also name the hours that are missing altogether."""
        a = a.copy()
        wrong = self.too_big(a, floor) if limits is None else (a < limits[0]) | (a > limits[1])
        level = self.flat(a) if flat else np.zeros(a.shape, bool)
        for k, key in enumerate(keys):
            self.note(name, UNITS if limits is None else "outside the market limits", fallback, key, wrong[k], lag)
            self.note(name, FLAT, fallback, key, level[k] & ~wrong[k], lag)
            if missing:
                self.note(name, MISSING, fallback, key, ~np.isfinite(a[k]), lag)
        a[wrong | level] = np.nan
        return a

    def outages(self, outage, output, zones):
        """Compared with the largest output ever seen, so that a plant on its way out is no fault."""
        outage = outage.copy()
        for t, technology in enumerate(FUELLED):
            top = rolling(self.cal.day_max(output[:, t]), self.cal.n_days, SETTINGS.gate.output_lag, "max", S.past_min_days)
            wrong = outage[:, t] > S.too_big * np.maximum(top, S.outage_floor)
            for z, d in zip(*np.nonzero(wrong)):
                outage[z, t, d] = outage[z, t, d - 1] if d else 0
            for z in np.flatnonzero(wrong.any(1)):
                self.note("outages " + technology, UNITS, "the day before", zones[z], wrong[z][self.cal.day])
        return outage

    def output(self, output, load_mean, zones):
        """An hour in which a main technology is impossible or missing counts as not reported by the zone."""
        output, n, day = output.copy(), len(TECHNOLOGIES), self.cal.day
        dropped = "hour dropped from level"

        def drop(t, fault, wrong):
            for z in np.flatnonzero(wrong.any(1)):
                self.note("output " + OUTPUT[t], fault, dropped, zones[z], wrong[z])
                output[z, :n, wrong[z]] = np.nan

        for t in range(n):
            drop(t, UNITS, self.too_big(output[:, t], S.output_floor_share * np.nan_to_num(load_mean)))
        reported = np.isfinite(output[:, :n]).any(1)
        for z in np.flatnonzero(reported.any(1)):
            self.note("output, all", MISSING, dropped, zones[z], ~reported[z], SETTINGS.gate.output_lag)
        for t, technology in enumerate(TECHNOLOGIES):
            if technology in ("pumped", "pumping"):
                continue  # not reported means idle
            given = np.isfinite(output[:, t])
            share = rolling(self.cal.day_any_mean((given & reported).astype(float)), S.tech_days, 1, "mean", S.tech_days)
            mean = rolling(self.cal.day_any_mean(output[:, t]), S.tech_days, 1, "mean", S.tech_days // 2)
            main = (share > S.tech_reported) & (mean > S.tech_share * load_mean)
            drop(t, "not reported, others are", reported & ~given & main[:, day])
        return output

    def outside(self, a, zones):
        """Exchange with zones outside the model: the last reported day at the same hour."""
        a, wrong = a.copy(), self.too_big(a, S.border_floor)
        usual = rolling(self.cal.day_any_mean(np.isfinite(a) * 1.0), SETTINGS.fallback.border_days, 1, "mean", 1) > 0.5
        bad = wrong | ~np.isfinite(a) & usual[:, self.cal.day]
        for z in np.flatnonzero(bad.any(1)):
            self.note(
                "outside flow", "size or missing", "same hour, last reported day", zones[z], bad[z], SETTINGS.gate.output_lag
            )
        a[wrong] = np.nan
        for d in np.unique(self.cal.day[bad.any(0)]):
            if d > 0:
                i = np.arange(self.cal.first[d], self.cal.end[d])
                before = a[:, self.cal.at[d - 1, self.cal.hour[i]]]
                a[:, i] = np.where(bad[:, i] & ~np.isfinite(a[:, i]), before, a[:, i])
        return a

    def gas(self, given, age):
        """One value a day; a jump is believed once it has lasted some days."""
        x, jump, lasted = given.copy(), np.zeros(len(given), bool), 0
        for d in range(1, len(x)):
            usual = np.nanmedian(x[max(0, d - S.gas_median_days) : d]) if d >= S.gas_median_min_days else np.nan
            if not np.isfinite(given[d]):
                x[d] = x[d - 1]
            elif np.isfinite(usual) and not S.gas_low * usual <= given[d] <= S.gas_high * usual and lasted < S.gas_jump_days:
                x[d], jump[d], lasted = x[d - 1], True, lasted + 1
            else:
                lasted = 0
        for fault, fallback, days in (
            ("jump (units?)", "last good close", jump),
            (MISSING, "last good close", ~np.isfinite(given)),
            ("stale: no new close", "last close, warning", age > S.gas_stale_days),
        ):
            self.note("gas price", fault, fallback, "all", days[self.cal.day])
        return x


def check(raw: Source):
    """Checked and filled copy of the inputs, and the notes on what was replaced."""
    c, s, zones, gate = Checker(raw.calendar), raw.copy(), raw.zones, SETTINGS.gate
    links = [">".join(p) for p in raw.links]
    for z, zone in enumerate(zones):
        for k, name in enumerate(("load", "wind and sun", "sun")):
            c.note(name, "given twice", "mean of the values", zone, raw.repeated[z, k])
    for name in ("load", "wind", "sun"):
        setattr(s, name, c.fill(c.forecast(getattr(s, name), name, zones), name, zones))
    s.wind, s.sun = np.nan_to_num(s.wind), np.nan_to_num(s.sun)  # a zone that never had any has none
    s.price = c.drop(s.price, "settled price", zones, 0, "no learning, no pull that hour", gate.price_lag,
                     limits=(S.price_low, S.price_high), flat=True, missing=True)  # fmt: skip
    s.outage = c.outages(s.outage, s.output, zones)
    s.output = c.output(s.output, c.past(c.cal.day_any_mean(s.load), 0.5), zones)
    s.net_export = c.drop(
        s.net_export, "flows between zones", zones, S.flow_floor, "hour dropped from level", gate.output_lag, missing=True
    )
    s.flow = c.drop(s.flow, "flow on a link", links, S.flow_floor, "left out", gate.output_lag)
    older = "older day, or sized from flows"
    s.capacity = c.drop(s.capacity, "published capacity", links, S.flow_floor, older, gate.price_lag)
    none = ~np.isfinite(s.capacity).any(0) & (
        c.cal.day >= c.cal.index(SETTINGS.history.capacity_start) + SETTINGS.links.back_days
    )
    c.note("published capacities, all links", MISSING, older, "all", none, gate.price_lag)
    s.net_outside = np.nan_to_num(c.outside(s.net_outside, zones))
    s.gas = c.gas(s.gas, s.gas_age)
    return s, c.notes


def summary(notes, hours):
    """Rows (input, fault, fallback, where, number of hours) for the delivery hours given as a mask."""
    counted = [(n.input, n.fault, n.fallback, n.where, int((n.hours & hours).sum())) for n in notes]
    return [row for row in counted if row[-1]]
