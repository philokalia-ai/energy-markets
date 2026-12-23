"""The 30 injected faults of the study, moved to the zones of the made-up market. Each changes the arrays as delivered, before
any check, for three days (5-7 July 2024) or for a month. `see` = the note the checks must leave, None where nothing should be
noticed by name."""

from dataclasses import dataclass

import numpy as np

from euphemia_v2.source import FUELLED, OUTPUT

FIRST, LAST = "2024-07-05", "2024-07-07"
MONTH = "2024-06-07"


@dataclass
class Fault:
    name: str
    change: object  # (source, hours of the fault, days of the fault)
    see: tuple  # (input, fault, zone)
    first: str = FIRST


def z(s, zone):
    return s.zones.index(zone)


def put(field, zone, value=None, times=None, flat=False):
    def change(s, h, d):
        a = getattr(s, field)
        k = slice(None) if zone is None else z(s, zone)
        a[k, ..., h] = a[k, ..., np.flatnonzero(h)[0]] if flat else (value if times is None else a[k, ..., h] * times)

    return change


def both(*changes):
    return lambda s, h, d: [c(s, h, d) for c in changes]


def half_day(s, h, d):
    s.load[z(s, "FR"), h & (s.calendar.hour >= 12)] = np.nan


def nuclear_missing(s, h, d):
    s.output[z(s, "FR"), OUTPUT.index("nuclear"), h] = np.nan


def nuclear_outage_kw(s, h, d):
    s.outage[z(s, "FR"), FUELLED.index("nuclear"), d] = 1300 * 1000


def gas(value=None, times=1.0):
    def change(s, h, d):
        s.gas[d] = s.gas[d] * times if value is None else value

    return change


def gas_stale(s, h, d):
    s.gas[d], s.gas_age[d] = s.gas[np.flatnonzero(d)[0]], 3.0 + np.arange(d.sum())


def lost_hour(s, h, d):
    for a in (s.load, s.wind, s.sun, s.price, s.net_export):
        a[:, h & (s.calendar.hour == 2)] = np.nan


def never(s, h, d):
    s.load[z(s, "BG")] = np.nan


NAN = np.nan
zone_missing = both(*[put(f, "HU", NAN) for f in ("load", "wind", "sun", "price", "output", "net_export")])
wind_sun_missing = both(put("wind", "DE_LU", NAN), put("sun", "DE_LU", NAN))
FAULTS = [
    Fault("load_in_kw", put("load", "GR", times=1000), ("load", "size (units?)", "GR")),
    Fault("load_zero", put("load", "DE_LU", 0), ("load", "size (units?)", "DE_LU")),
    Fault("load_missing", put("load", "PL", NAN), ("load", "missing", "PL")),
    Fault("load_flat", put("load", "AT", flat=True), ("load", "flat line", "AT")),
    Fault("load_half_day", half_day, ("load", "missing", "FR")),
    Fault("load_twice", put("load", "HU", times=2), ("load", "size (units?)", "HU")),
    Fault("wind_sun_x10", both(put("wind", "NL", times=10), put("sun", "NL", times=10)), ("sun", "size (units?)", "NL")),
    Fault("wind_sun_missing", wind_sun_missing, ("wind", "missing", "DE_LU")),
    Fault("wind_flat", put("wind", "PL", 3000.0), ("wind", "flat line", "PL")),
    Fault("zone_missing", zone_missing, ("load", "missing", "HU")),
    Fault("price_missing_zone", put("price", "AT", NAN), ("settled price", "missing", "AT")),
    Fault("price_missing_all", put("price", None, NAN), ("settled price", "missing", "GR")),
    Fault("price_9999", put("price", "AT", 9999.0), ("settled price", "outside the market limits", "AT")),
    Fault("output_missing", put("output", "FR", NAN), ("output, all", "missing", "FR")),
    Fault("nuclear_missing", nuclear_missing, ("output nuclear", "not reported, others are", "FR")),
    Fault("output_in_kw", put("output", "BG", times=1000), ("output nuclear", "size (units?)", "BG")),
    Fault("flows_missing", both(put("net_export", None, NAN), put("flow", None, NAN)), ("flows between zones", "missing", "FR")),
    Fault("flows_in_kw", put("net_export", "NL", times=1000), ("flows between zones", "size (units?)", "NL")),
    Fault("capacities_missing", put("capacity", None, NAN), ("published capacities, all links", "missing", "all")),
    Fault("capacities_in_kw", put("capacity", None, times=1000), ("published capacity", "size (units?)", "AT>DE_LU")),
    Fault("gas_x10", gas(times=10), ("gas price", "jump (units?)", "all")),
    Fault("gas_missing", gas(NAN), ("gas price", "missing", "all")),
    Fault("outage_in_kw", nuclear_outage_kw, ("outages nuclear", "size (units?)", "FR")),
    Fault("load_never", never, None),
    Fault("load_missing_month", put("load", "PL", NAN), ("load", "missing for over a week", "PL"), MONTH),
    Fault("wind_sun_missing_month", wind_sun_missing, ("sun", "missing for over a week", "DE_LU"), MONTH),
    Fault("zone_missing_month", zone_missing, ("load", "missing for over a week", "HU"), MONTH),
    Fault("output_missing_month", put("output", "FR", NAN), ("output, all", "missing", "FR"), MONTH),
    Fault("gas_stale", gas_stale, ("gas price", "stale: no new close", "all"), "2024-06-15"),
    Fault("lost_hour", lost_hour, ("load", "missing", "GR")),
]


def inject(raw, fault):
    s = raw.copy()
    cal, first, last = s.calendar, raw.calendar.index(fault.first), raw.calendar.index(LAST)
    days = np.arange(cal.n_days)
    fault.change(s, (cal.day >= first) & (cal.day <= last), (days >= first) & (days <= last))
    return s
