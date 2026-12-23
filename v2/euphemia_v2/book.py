"""The order book behind a day's prices, in the file shape of v1's books: market_date, zone, ts, side, price, mw, owner,
strategy, code_version.

The model's bids are smooth curves; here they are cut into steps. Every curve is cut at the price where the bids cross, and a
step's price is the mean price of the stretch it stands for, so the MW below and above the crossing are exact: in every zone
and hour supply minus demand at the crossing equals the zone's net export. The crossing is `price_cross`, not the published
price, which is pulled towards yesterday's.
"""

import numpy as np
import pandas as pd

from .bids import GRID, Bids
from .parallel import parallel
from .run import Day
from .settings import SETTINGS
from .source import TECHNOLOGIES
from .units import AGGREGATE

S = SETTINGS.book
LOW, HIGH = SETTINGS.clearing.price_low, SETTINGS.clearing.price_high
FUEL = dict(nuclear="Nuclear", lignite="Fossil_Brown_coal/Lignite", coal="Fossil_Hard_coal", gas="Fossil_Gas",
            reservoir="Hydro_Water_Reservoir", pumped="Hydro_Pumped_Storage", pumping="Hydro_Pumped_Storage",
            river="Hydro_Run-of-river_and_pondage", other="Other")  # fmt: skip


class Cutter:
    """Cuts the curves of one zone and hour into steps. All bids are moved by `move`; the bids cross at `crossing`."""

    def __init__(self, move, crossing):
        cuts, near = np.array(S.cuts, float), crossing + np.array(S.near)
        cuts = np.unique(np.r_[LOW, cuts[np.abs(cuts - crossing) > S.near[-1]], near, HIGH])
        self.cuts = cuts[(cuts >= LOW) & (cuts <= HIGH)]
        self.at = np.clip(GRID + move, LOW, HIGH)
        self.fine = np.unique(np.r_[self.cuts, self.at])
        self.middle = (self.fine[1:] + self.fine[:-1]) / 2
        self.begin = np.searchsorted(self.fine, self.cuts[:-1])
        self.closed = (self.cuts[1:] == crossing) | (self.cuts[1:] == self.cuts[-1])  # no step reaches across these

    def __call__(self, mw):
        """Rising curve mw [GRID] -> (MW offered at any price, [(price, MW)])."""
        v = np.interp(self.fine, self.at, mw)
        size = np.diff(v)
        sizes, values = np.add.reduceat(size, self.begin), np.add.reduceat(size * self.middle, self.begin)
        rows, total, value = [], 0.0, 0.0
        for s, p, closed in zip(sizes, values, self.closed):
            total, value = total + s, value + p
            if closed or total >= S.min_mw:  # a small step joins the next one
                if total > 1e-6:
                    rows.append((value / total, total))
                total = value = 0.0
        return v[0], rows


class ZoneHour:
    """Collects the orders of one zone and hour."""

    def __init__(self, zone, ts, move, crossing):
        self.key, self.cut, self.rows = (zone, ts), Cutter(move, crossing), []

    def add(self, side, price, mw, owner, strategy):
        if mw >= 0.001:  # smaller rounds to nothing
            self.rows.append((*self.key, side, price, mw, owner, strategy))

    def supply(self, mw, owner, strategy):
        base, rows = self.cut(mw)
        self.add("supply", LOW, base, owner, strategy)
        for price, size in rows:
            self.add("supply", price, size, owner, strategy)

    def demand(self, mw, owner, strategy):
        """mw [GRID] falls with the price."""
        self.add("demand", HIGH, mw[-1], owner, strategy)
        for price, size in self.cut(-mw)[1]:
            self.add("demand", price, size, owner, strategy)

    def fixed(self, mw, owner, strategy):
        """Taken at any price: supply if positive, else demand."""
        self.add("supply" if mw > 0 else "demand", LOW if mw > 0 else HIGH, abs(mw), owner, strategy)

    def response(self, mw):
        """The extra response: sellers above last week's price, buyers below it."""
        self.supply(np.maximum(mw, 0), "RESPONSE", "extra_response")
        self.demand(np.maximum(-mw, 0), "RESPONSE", "extra_response")


def zone_orders(bids: Bids, x: Day, z, move, units):
    """Orders of one zone on day x.day. move [hour of day]."""
    cal, s, d, zone = bids.cal, bids.m.s, x.day, bids.m.zones[z]
    i = cal.hours_of(d)
    hours = [ZoneHour(zone, cal.hours[h], move[k], x.price[k, z]) for k, h in enumerate(range(i.start, i.stop))]
    if z in x.held:  # no usable curve: last week's net export, almost fixed
        for k, (o, mw) in enumerate(zip(hours, bids.held(z, d))):
            export = np.interp(bids.last_price(d)[z, k], GRID, mw)
            o.fixed(export, "BALANCE", "held_at_last_week")
            o.response(mw - export)
        return [row for o in hours for row in o.rows]
    for t, technology in enumerate(TECHNOLOGIES):
        aggregate = f"AGG-{zone}-{FUEL[technology]}"
        mw = bids.technology(z, t, d, x.day_mean[z])
        if mw is None:
            continue
        names, parts = units.get((zone, technology), ([AGGREGATE], np.asarray(mw)[None]))
        for name, part in zip(names, parts):
            for o, curve in zip(hours, part):
                if technology == "pumping":  # buys less as the price rises
                    o.demand(curve, aggregate, "measured_pumping")
                elif name == AGGREGATE:
                    o.supply(curve, aggregate, "measured_aggregate")
                else:
                    o.supply(curve, name, "modelled_unit_share")
    for kind, strategy in (("wind", "wind_forecast"), ("sun", "solar_forecast")):
        for o, curve in zip(hours, bids.wind_or_sun(kind, z, d)):
            o.supply(curve, "RES", strategy)
    for o, h in zip(hours, range(i.start, i.stop)):
        o.fixed(-s.load[z, h], "DEMAND", "demand_firm")
        o.fixed(-bids.outside[z, h], "IMPORT", "outside_exchange")
        o.fixed(float(np.nan_to_num(bids.fit.shift[z, h])), "BALANCE", "balance_shift")
        o.response(bids.response[z, d] * (GRID - bids.recent_price[z, h]))
    return [row for o in hours for row in o.rows]


def book(bids: Bids, x: Day, move, units, workers=1):
    """All orders of delivery day x.day. move [zone, hour of day]; units = result of units.split_all."""
    parts = parallel(lambda z: zone_orders(bids, x, z, move[z], units), range(len(bids.m.zones)), workers)
    rows = [row for part in parts for row in part]
    table = pd.DataFrame(rows, columns=["zone", "ts", "side", "price", "mw", "owner", "strategy"])
    table["price"], table["mw"] = table.price.round(2), table.mw.round(3)
    table.insert(0, "market_date", bids.cal.dates[x.day].date())
    table["code_version"] = 0  # v1's versions count from 1
    return table.sort_values(["zone", "ts", "side", "price", "owner"], ignore_index=True)


def net_supply_at(table, crossing):
    """Supply minus demand accepted at the crossing price: series by (zone, ts). crossing: series by (zone, ts)."""
    at = crossing.reindex(pd.MultiIndex.from_frame(table[["zone", "ts"]])).values
    supply = (table.side == "supply") & (table.price <= at)
    demand = (table.side == "demand") & (table.price > at)
    return (table.mw * (supply.astype(int) - demand.astype(int))).groupby([table.zone, table.ts]).sum()
