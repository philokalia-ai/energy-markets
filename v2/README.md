# Euphemia v2

Day-ahead prices for 39 European bidding zones from **measured** supply curves: one method for every zone, no hand-set bids, all
zones cleared together. It lives beside v1 (the Julia model in `src/`) and shares no code with it. It reads DuckDB files only: the
extract, and a small file with our own models' load, wind and sun forecasts (table `live_inputs`: zone, series `load` / `wind_and_sun` / `sun`, date_time_utc, mw).

    supply of a technology at price P = recent output at this hour + slope x capacity x [ curve(P) - curve(recent prices) ]

| file | what it does |
|---|---|
| `settings.toml` | every number chosen by a person, with its reason; nothing is chosen elsewhere and there are no switches |
| `calendar.py` | hours, Brussels delivery days, "same hour k days earlier" |
| `source.py` | DuckDB to hourly arrays; with a gate day, everything not known at its noon gate is deleted here |
| `checks.py` | compares each day with its own past; bad or missing values get a named fallback that is counted |
| `links.py` | which links exist (from flows) and their capacity (day before, else sized from flows and prices) |
| `clearing.py` | the coupled clearing (HiGHS) and its proof: a duality gap computed without the solver |
| `market.py` | mean prices, fuel cost, and the price each technology reacts to |
| `curves.py` | measured curves: share of capacity run at each price, past year, renewed monthly; wind and sun switch-off |
| `slopes.py` | one factor per technology: how far output really moves with price, by two-stage least squares |
| `fit.py` | puts these together with recent output, known outages and the balance shift |
| `bids.py` | the bid curves of one day |
| `run.py` | clear, move bids by part of yesterday's miss, clear again, pull the published price towards yesterday's |
| `battery.py` | added batteries, for scenarios |
| `backtest.py` | command: prices of a range of days to local files |
| `units.py` | splits a technology's curve over its generating units; never changes a price |
| `book.py` | the order book behind a day's prices, in the file shape of v1's books |
| `ranges.py` | an 80% range from the last 90 days' errors |
| `shadow.py` | command: everything for one day, to local files |

## Prices of past days

    uv run python -m euphemia_v2.backtest EXTRACT.duckdb LIVE.duckdb 2025-07-01 2025-07-31 OUT --workers 8

Written to `OUT` as parquet:
- `prices`: `price` is what we publish; `price_cross` is where the bids cross, before the pull towards yesterday's price.
  `bid_move` is the learning step: EUR/MWh by which all bids of the zone were moved in that hour.
- `days`: `day_mean_last_pass`, the day's mean price that coal, gas, lignite and pumps reacted to in the last pass. With it and
  `bid_move` every bid curve can be rebuilt exactly. `pull` is the weight of yesterday's price.
- `proof`: duality gap, power traded, passes, zones held at last week's net export, and why a day failed, if it did.
- `fallbacks`: what was wrong with the inputs, what was used instead, and for how many hours.

A range of days also clears the 90 days before it, because the pull is chosen on their errors. A year takes about five minutes on 9
cores.

## One day beside v1

    uv run python -m euphemia_v2.shadow EXTRACT.duckdb LIVE.duckdb 2026-12-24 OUT --workers 8

Uses only what was known at the noon gate of the day before, and writes to `OUT/2026-12-24/`: the four files above, `prices` with
the range `low_80` and `high_80`, and `book`. No workflow runs it, and it uploads nothing. When a day cannot be cleared its prices
are yesterday's, `proof` says why, and there is no book.

**The range** holds 78% of hours, not quite the 80% it states. When the settled price is above 200 EUR/MWh it holds only about 30%.

**The book** has one row per step of a bid: market_date, zone, ts, side, price, mw, owner, strategy, code_version. It crosses at
`price_cross`, not at the published `price`. What a unit offers is modelled: a share of its technology's measured curve, by the
unit's recent output and, for coal, gas and lignite, half by its own past behaviour. These are not the orders companies sent.
Output that ENTSO-E does not report by unit is in the `AGG-<zone>-<fuel>` rows.

## Batteries

    Clearing(market, fit).day(d, move, start, batteries=[Battery("GR", 2000, 4000)])

The bids of a battery depend on the prices it makes, so the day is cleared until no hour moves by 0.25 EUR/MWh (without a battery:
1 EUR/MWh). At 1 EUR, Greece stopped 2 to 4 EUR/MWh short. These answers show how the model settles; they are not tested against real
fleets.

## Run the tests

    cd v2 && uv sync --locked && uv run pytest

They need no network and no database: `tests/world.py` makes up a market of eight zones and writes it into a DuckDB file shaped
like the extract, with the traps of the real tables. No real prices are stored here, because ENTSO-E's terms for republishing
them are not settled. `tests/faults.py` holds the 30 injected input faults.

## How a day is proved right

The clearing is a convex problem, so its own prices give a lower bound on the cost of any solution. `duality_gap` is the
distance to that bound in EUR, computed from the full curves. It is zero only at the optimum and shrinks with the square of the
price step: at the final step of 0.1 EUR/MWh it is usually 50 EUR a day, on some 750,000 MWh traded between zones,
and was at most 135 EUR on 584 days.
