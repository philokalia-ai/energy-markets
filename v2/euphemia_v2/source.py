"""DuckDB file -> hourly arrays, exactly as delivered: nothing is checked or filled here (see checks.py).

With `gate_day` = D, everything not yet known at the noon gate of the day before D is deleted here, at the source, before
anything is computed. Without it the arrays hold the whole history, for backtests; every later step then uses each series
only with the lag stated in settings [gate].

Tables read: entsoe.energy_prices, day_ahead_total_load_forecast, generation_forecasts_for_wind_and_solar,
aggregated_generation_per_type, physical_flows, offered_transfer_capacities_implicit and _explicit,
unavailability_of_production_and_generation_units, production_and_generation_units; yfinance.ttf_f; and live_inputs from a
second DuckDB file: zone, series ('load', 'wind_and_sun', 'sun'), date_time_utc, mw, the forecasts of our own models.
"""

from dataclasses import dataclass, fields

import duckdb
import numpy as np
import pandas as pd

from .calendar import HOUR, Calendar
from .settings import SETTINGS

ZONES = (
    "GR BG RO RS HU SI ES PT IT-NORTH IT-CNORTH IT-CSOUTH IT-SOUTH IT-Calabria IT-Sicily IT-Sardinia NO1 NO2 NO3 NO4 NO5 "
    "SE1 SE2 SE3 SE4 FI DK1 DK2 EE LT LV FR CH AT BE DE_LU NL PL CZ SK"
).split()
TECHNOLOGIES = "nuclear lignite coal gas reservoir pumped pumping river other".split()
FUELLED = TECHNOLOGIES[:4]  # the ones whose outages count
OUTPUT = TECHNOLOGIES + ["wind", "sun"]
ENTSOE_TYPES = {
    "Nuclear": "nuclear",
    "Fossil Brown coal/Lignite": "lignite",
    "Fossil Oil shale": "lignite",
    "Fossil Hard coal": "coal",
    "Fossil Gas": "gas",
    "Hydro Water Reservoir": "reservoir",
    "Hydro Pumped Storage": "pumped",
    "Hydro Run-of-river and pondage": "river",
    "Wind Onshore": "wind",
    "Wind Offshore": "wind",
    "Solar": "sun",
}  # batteries are left out, everything else is 'other'
PRICE_SEQUENCE = {"AT": "1", "DE_LU": "1", "DK1": "", "DK2": ""}  # zones with a second, non-SDAC price series


@dataclass
class Source:
    """z = zone, t = technology, l = link, h = hour, d = delivery day; missing values are NaN."""

    zones: list
    links: list  # (from, to)
    calendar: Calendar
    price: np.ndarray  # [z, h] settled day-ahead price, EUR/MWh
    output: np.ndarray  # [z, t, h] actual output by OUTPUT, MW; pumping as a positive number
    load: np.ndarray  # [z, h] forecast load
    wind: np.ndarray  # [z, h] forecast wind output
    sun: np.ndarray  # [z, h] forecast solar output
    net_export: np.ndarray  # [z, h] measured, to the other modelled zones
    net_outside: np.ndarray  # [z, h] measured, to zones outside the model
    flow: np.ndarray  # [l, h] measured
    capacity: np.ndarray  # [l, h] published day-ahead capacity
    outage: np.ndarray  # [z, FUELLED, d] MW out, as published at the gate of day d
    gas: np.ndarray  # [d] newest gas close known at the gate of day d, EUR/MWh
    gas_age: np.ndarray  # [d] its age in days
    repeated: np.ndarray  # [z, (load, wind and sun, sun), h] hours our own models gave twice

    def copy(self):
        return Source(**{f.name: getattr(self, f.name).copy() if isinstance(getattr(self, f.name), np.ndarray)
                         else getattr(self, f.name) for f in fields(self)})  # fmt: skip


class Reader:
    def __init__(self, extract, live, calendar, gate_day, zones, threads, memory):
        self.c = duckdb.connect()
        self.c.execute(f"set threads={int(threads)}; set memory_limit='{int(memory)}GB'")
        self.c.execute(f"attach '{extract}' as x (read_only)")
        if live:
            self.c.execute(f"attach '{live}' as live (read_only)")
        self.cal, self.zones, self.zone = calendar, zones, {z: i for i, z in enumerate(zones)}
        self.zone_list = "(" + ",".join(f"'{z}'" for z in zones) + ")"
        self.gate = None if gate_day is None else calendar.index(gate_day)
        whens = " ".join(f"when '{k}' then '{v}'" for k, v in ENTSOE_TYPES.items() if v != "other")
        self.technology = f"case production_type {whens} else 'other' end"

    def until(self, days):
        """First hour not known at the gate, for a series known up to `days` days before delivery."""
        last = self.cal.n_days - 1 if self.gate is None else min(self.gate - days, self.cal.n_days - 1)
        return self.cal.hours[self.cal.end[last] - 1] + HOUR

    def period(self, days, column="date_time_utc"):
        return f"{column} >= timestamp '{self.cal.start}' and {column} < timestamp '{self.until(days)}'"

    def rows(self, sql, *keys):
        """Rows (key names.., h, mw) -> array [keys.., hour]. keys = (column, {value: position})."""
        r = self.c.execute(sql).df()
        at = [r[name].map(position).values for name, position in keys]
        a = np.full([len(p) for _, p in keys] + [self.cal.n_hours], np.nan, "f4")
        a[(*at, ((r.h - self.cal.start) // HOUR).values)] = r.mw.values
        return a

    def hourly(self, table, value, keys, where, days):
        """Hourly means of the newest revision; of several resolutions the one with most values."""
        names = ",".join(keys.values())
        select = ",".join(f"{column} {name}" for column, name in keys.items())
        return f"""select {names}, h, arg_max(v, n) mw from (
            select {names}, date_trunc('hour', t) h, rc, avg(v) v, count(*) n from (
              select {select}, date_time_utc t, resolution_code rc, {value} v from x.entsoe.{table}
              where {self.period(days)} and {value} is not null and {where}
              qualify row_number() over (partition by {",".join(keys)}, date_time_utc, resolution_code
                                         order by update_time_utc desc) = 1)
            group by all) group by all"""

    def by_zone(self, table, value, days, extra=None):
        where = f"area_map_code in {self.zone_list} and area_type_code like '%BZN%'"
        return self.hourly(table, value, {"area_map_code": "z"} | (extra or {}), where, days)

    def price(self):
        """SDAC price: only hours with all their quarters, the finest resolution first."""
        whens = " ".join(f"when '{z}' then '{s}'" for z, s in PRICE_SEQUENCE.items())
        return self.rows(
            f"""select z, h, arg_min(v, n_full) mw from (
              select z, date_trunc('hour', t) h, avg(v) v, count(*) n, case rc when 'PT15M' then 1 when 'PT30M' then 2 else 3 end n_full
              from (select map_code z, trim(coalesce(sequence, '')) s, trim(resolution_code) rc, date_time_utc t, price_currency_mwh v
                from x.entsoe.energy_prices
                where contract_type = 'Day-ahead' and area_type_code like 'BZN%' and currency = 'EUR' and map_code in {self.zone_list}
                  and {self.period(SETTINGS.gate.price_lag)}
                qualify row_number() over (partition by z, s, resolution_code, t order by update_time_utc desc, v desc) = 1)
              where s = case z {whens} else s end group by z, date_trunc('hour', t), rc)
            where n = case n_full when 1 then 4 when 2 then 2 else 1 end group by z, h""",
            ("z", self.zone),
        )

    def output(self):
        table, days, extra = "aggregated_generation_per_type", SETTINGS.gate.output_lag, {"production_type": "production_type"}
        made = self.by_zone(table, "actual_generation_output_mw", days, extra)
        a = self.rows(
            f"""select z, {self.technology} t, h, sum(mw) mw from ({made})
                where production_type <> 'Energy storage' group by all""",
            ("z", self.zone), ("t", {t: i for i, t in enumerate(OUTPUT)}),
        )  # fmt: skip
        used = self.by_zone(table, "actual_consumption_mw", days, extra)
        a[:, OUTPUT.index("pumping")] = self.rows(
            f"select z, h, mw from ({used}) where production_type = 'Hydro Pumped Storage'", ("z", self.zone)
        )
        return a

    def operator_forecasts(self):
        days = SETTINGS.gate.price_lag
        load = self.rows(self.by_zone("day_ahead_total_load_forecast", "total_load_mw", days), ("z", self.zone))
        both = self.by_zone("generation_forecasts_for_wind_and_solar", "day_ahead_generation_forecast_mw", days,
                            {"production_type": "production_type"})  # fmt: skip
        ws = self.rows(
            f"select z, {self.technology} t, h, sum(mw) mw from ({both}) where t in ('wind', 'sun') group by all",
            ("z", self.zone), ("t", {"wind": 0, "sun": 1}),
        )  # fmt: skip
        return load, ws[:, 0], ws[:, 1]

    def live_forecasts(self):
        """Our own models' forecasts, known for the delivery day itself. An hour given twice counts with its mean."""
        r = f"from live.live_inputs where {self.period(0)} and zone in {self.zone_list} and isfinite(mw)"
        series = {"load": 0, "wind_and_sun": 1, "sun": 2}
        a = self.rows(
            f"select zone z, series s, date_trunc('hour', date_time_utc) h, avg(mw) mw {r} group by all",
            ("z", self.zone), ("s", series),
        )  # fmt: skip
        twice = self.rows(
            f"""select zone z, series s, date_trunc('hour', date_time_utc) h, count(*) - count(distinct date_time_utc) mw {r}
                group by all""", ("z", self.zone), ("s", series),
        ) > 0  # fmt: skip
        load, both, sun = a[:, 0], a[:, 1], a[:, 2]
        wind = np.maximum(both - np.nan_to_num(sun), 0)
        return load, wind, np.where(np.isfinite(both), np.nan_to_num(np.maximum(sun, 0)), np.nan), twice

    def flows(self):
        o, i = "out_area_map_code", "in_area_map_code"
        where = f"""({o} in {self.zone_list} or {i} in {self.zone_list}) and out_area_type_code like '%BZN%'
            and in_area_type_code like '%BZN%' and {o} <> {i}
            and not regexp_matches({o}, '^(GB|UA)_') and not regexp_matches({i}, '^(GB|UA)_')"""  # these repeat GB and UA
        self.c.execute(
            f"create temp table flow as {self.hourly('physical_flows', 'flow_mw', {o: 'o', i: 'i'}, where, SETTINGS.gate.output_lag)}"
        )
        inside = f"(o in {self.zone_list} and i in {self.zone_list})"
        pairs = self.c.execute(f"select distinct o, i from flow where {inside}").fetchall()
        links = sorted({p for o, i in pairs for p in ((o, i), (i, o))}, key=">".join)
        flow = self.rows(f"select o || '>' || i l, h, greatest(mw, 0) mw from flow where {inside}", ("l", self.position(links)))
        net = [
            self.rows(
                f"""select z, h, sum(mw) mw from (select o z, h, mw from flow where {part}
                    union all select i, h, -mw from flow where {part}) where z in {self.zone_list} group by all""",
                ("z", self.zone),
            )
            for part in (inside, f"not {inside}")
        ]
        return links, flow, *net

    @staticmethod
    def position(links):
        return {">".join(p): k for k, p in enumerate(links)}

    def capacity(self, links):
        """Implicit auctions first, explicit where a link-hour has none; a row for Italy as a country counts for IT-NORTH."""
        both = " union all ".join(
            f"""select out_map_code o, in_map_code i, date_trunc('hour', date_time_utc) h, greatest(avg(capacity_mw), 0) mw,
                {rank} + (not (starts_with(o, 'IT-') or starts_with(i, 'IT-')))::int rank
            from x.entsoe.offered_transfer_capacities_{kind} where contract_type = 'Day-ahead' and capacity_mw is not null
              and date_time_utc >= '{SETTINGS.history.capacity_start}' and {self.period(SETTINGS.gate.price_lag)} group by all"""
            for kind, rank in (("implicit", 0), ("explicit", 2))
        )
        known = "(" + ",".join(f"'{name}'" for name in self.position(links)) + ")"
        name = "case o when 'IT' then 'IT-NORTH' else o end || '>' || case i when 'IT' then 'IT-NORTH' else i end"
        return self.rows(
            f"select {name} l, h, arg_min(mw, rank) mw from ({both}) where l in {known} group by all",
            ("l", self.position(links)),
        )

    def outages(self):
        """MW out per zone, technology and delivery day, from the newest message versions published by each day's gate;
        the same per unit stays in the table unit_mw.
        All technologies are read: a later version of a message may correct its technology."""
        s, hours = SETTINGS.outages, SETTINGS.gate.outage_hours
        last = self.cal.dates[-1 if self.gate is None else self.gate].date()
        published = f"version_publication_timestamp_utc <= date '{last}' - interval {hours} hour"
        self.c.execute(
            f"""create temp table message as
            select area_map_code z, {self.technology} t, instance_code i, version v, asset_code a, status s,
              start_time_series_utc t0, end_time_series_utc t1, start_outage_utc o0, end_outage_utc o1, available_capacity_mw mw,
              version_publication_timestamp_utc published
            from x.entsoe.unavailability_of_production_and_generation_units
            where area_type_code like '%BZN%' and area_map_code in {self.zone_list}
              and o1 >= timestamp '{self.cal.start}' - interval 1 day and o1 > o0 + interval {s.min_hours} hour and {published}"""
        )
        self.c.execute(
            f"""create temp table rating as
            with unit as (select generation_unit_code code, max(generation_unit_installed_capacity_mw) mw
                          from x.entsoe.production_and_generation_units group by 1),
              plant as (select production_unit_code code, max(production_unit_installed_capacity_mw) mw
                        from x.entsoe.production_and_generation_units group by 1),
              either as (select coalesce(unit.code, plant.code) code, coalesce(nullif(unit.mw, 0), plant.mw) mw
                         from unit full join plant on unit.code = plant.code)
            select code, case when mw > {s.tenth_kw_above} then mw / 10000 when mw > {s.kw_above} then mw / 1000 else mw end mw
            from either where mw > 0"""
        )
        self.c.execute(
            f"""create temp table unit_mw as
            with version as (select i, v, min(published) published, max(s) s, min(o0) o0, max(o1) o1 from message group by i, v),
              valid as (select *, coalesce(lead(published) over (partition by i order by published, v), timestamp '2100-01-01') replaced
                        from version),
              day as (select unnest(generate_series(date '{self.cal.start.date()}', date '{last}', interval 1 day))::date d),
              active as (select d, i, v from valid join day on published <= d - interval {hours} hour
                and replaced > d - interval {hours} hour and o0 < d + interval 22 hour and o1 > d - interval 1 hour where s = 'Active'),
              part as (select d, z, t, a, i, greatest(0, coalesce(rating.mw, 0) - m.mw) mw, rating.mw rated,
                  greatest(0, epoch(least(t1, d + interval 23 hour)) - epoch(greatest(t0, d - interval 1 hour))) / 86400.0 share
                from active join message m using (i, v) left join rating on code = a
                where t0 < d + interval 23 hour and t1 > d - interval 1 hour),
              message_mw as (select d, z, t, a, i, least(sum(mw * share), max(rated)) mw, max(rated) rated from part group by all)
            select d, z, t, a, least(sum(mw), max(rated)) mw from message_mw group by all"""
        )
        r = self.c.execute(
            f"""select z, t, d, sum(mw) mw from unit_mw where t in {tuple(FUELLED)} group by all having sum(mw) is not null"""
        ).df()
        out = np.zeros((len(self.zones), len(FUELLED), self.cal.n_days))
        day = (pd.to_datetime(r.d) - self.cal.start).dt.days.values
        out[r.z.map(self.zone).values, r.t.map(FUELLED.index).values, day] = r.mw.values
        return out

    def gas(self):
        """Newest close at the gate of each day, and its age in days."""
        r = self.c.execute(
            f"""select d, close, date_diff('day', c.date::date, d) age
            from (select unnest(generate_series(date '{self.cal.start.date()}', date '{self.cal.dates[-1].date()}', interval 1 day))::date d) x
            asof left join (select date::date date, close from x.yfinance.ttf_f where close is not null) c
              on d - {SETTINGS.gate.gas_lag} >= c.date order by d"""
        ).df()
        return r.close.values.astype(float), r.age.values.astype(float)


def read(extract, live, last_day, gate_day=None, zones=ZONES, threads=4, memory=6):
    """All inputs up to delivery day `last_day` as arrays."""
    cal = Calendar(last_day)
    r = Reader(extract, live, cal, gate_day, list(zones), threads, memory)
    load, wind, sun = r.operator_forecasts()
    repeated = np.zeros((len(r.zones), 3, cal.n_hours), bool)
    if live:  # our own models from their first full day on, before that the operators' forecasts as stored
        live_load, live_wind, live_sun, repeated = r.live_forecasts()
        given = np.isfinite(live_load).any(0)
        use = cal.day > cal.day[given.argmax()] if given.any() else given
        load, wind, sun = np.where(use, live_load, load), np.where(use, live_wind, wind), np.where(use, live_sun, sun)
    links, flow, net_export, net_outside = r.flows()
    gas, gas_age = r.gas()
    return Source(
        zones=r.zones, links=links, calendar=cal, price=r.price().astype(float), output=r.output(),
        load=load.astype(float), wind=wind.astype(float), sun=sun.astype(float),
        net_export=net_export, net_outside=net_outside, flow=flow, capacity=r.capacity(links), outage=r.outages(),
        gas=gas, gas_age=gas_age, repeated=repeated,
    )  # fmt: skip
