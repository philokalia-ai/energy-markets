"""Prices of a range of delivery days, written to local files.

    python -m euphemia_v2.backtest EXTRACT.duckdb LIVE.duckdb 2025-07-01 2025-07-31 OUT_FOLDER [--workers 8]

Every day uses only what was known at its gate, but settled and measured data are as they stand in the extract today.
"""

import argparse
from pathlib import Path

import numpy as np
import pandas as pd

from .fit import fit
from .market import Market
from .run import Result, run
from .source import read


def tables(m: Market, r: Result):
    """prices: one row per zone and hour; days: per zone and day; proof: per day; fallbacks."""
    cal, zones = m.cal, np.array(m.zones)
    h = np.flatnonzero((cal.day >= r.first) & (cal.day <= r.last))
    z, i = np.repeat(np.arange(len(zones)), len(h)), np.tile(h, len(zones))
    prices = pd.DataFrame(
        dict(zone=zones[z], hour_utc=cal.hours[i], price=r.price[z, i], price_cross=r.price_cross[z, i],
             net_export_mw=r.net_export[z, i], bid_move=r.move[z, i])
    )  # fmt: skip
    d = np.arange(r.first, r.last + 1)
    z, k = np.repeat(np.arange(len(zones)), len(d)), np.tile(d, len(zones))
    days = pd.DataFrame(dict(zone=zones[z], day=cal.dates[k], day_mean_last_pass=r.day_mean[z, k], pull=r.pull[z, k]))
    proof = pd.DataFrame(
        [dict(day=cal.dates[x.day], duality_gap_eur=x.gap, traded_mwh=x.traded, passes=x.passes,
              zones_held=" ".join(m.zones[z] for z in x.held), failure=x.failure) for x in r.days if x.day >= r.first]
    )  # fmt: skip
    fallbacks = pd.DataFrame(r.fallbacks, columns=["input", "fault", "fallback", "where", "hours"])
    return dict(prices=prices, days=days, proof=proof, fallbacks=fallbacks)


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("extract"), p.add_argument("live"), p.add_argument("first"), p.add_argument("last"), p.add_argument("out")
    p.add_argument("--workers", type=int, default=4)
    a = p.parse_args(argv)
    m = Market(read(a.extract, a.live, a.last, threads=a.workers))
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    for name, rows in tables(m, run(m, fit(m, a.workers), a.first, a.last, a.workers)).items():
        rows.to_parquet(out / f"{name}.parquet", index=False)
        print(f"{name}: {len(rows)} rows")


if __name__ == "__main__":
    main()
