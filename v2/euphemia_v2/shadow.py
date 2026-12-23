"""One delivery day beside v1, written to local files only.

    python -m euphemia_v2.shadow EXTRACT.duckdb LIVE.duckdb 2026-12-24 OUT_FOLDER [--workers 8]

Reads what was known at the noon gate of the day before and writes OUT_FOLDER/<day>/: prices (published, where the bids cross,
80% range), days, proof, fallbacks, and book (every bid, by generating unit where ENTSO-E reports units).
"""

import argparse
from pathlib import Path

import numpy as np

from .backtest import tables
from .bids import Bids
from .book import book
from .fit import fit
from .market import Market
from .ranges import price_range
from .run import run
from .source import ZONES, read
from .units import read_units, split_all


def shadow(extract, live, day, zones=ZONES, workers=4):
    """{table name: rows} for one delivery day."""
    m = Market(read(extract, live, day, gate_day=day, zones=zones, threads=workers))
    fitted = fit(m, workers)
    r = run(m, fitted, day, day, workers)
    d, x, bids = r.first, r.days[-1], Bids(m, fitted)
    result = tables(m, r)
    low, high = price_range(m, r.price, d, d)
    i = m.cal.hours_of(d)
    result["prices"]["low_80"], result["prices"]["high_80"] = low[:, i].ravel(), high[:, i].ravel()
    if not x.failure:  # yesterday's prices have no book
        units = split_all(bids, d, x.day_mean, read_units(extract, m, d, threads=workers), workers)
        result["book"] = book(bids, x, r.move[:, i], units, workers)
    return result


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("extract"), p.add_argument("live"), p.add_argument("day"), p.add_argument("out")
    p.add_argument("--workers", type=int, default=4)
    a = p.parse_args(argv)
    folder = Path(a.out) / a.day
    folder.mkdir(parents=True, exist_ok=True)
    for name, rows in shadow(a.extract, a.live, a.day, workers=a.workers).items():
        rows.to_parquet(folder / f"{name}.parquet", index=False)
        print(f"{name}: {len(rows)} rows" + (f", {np.round(rows.duality_gap_eur[0])} EUR gap" if name == "proof" else ""))


if __name__ == "__main__":
    main()
