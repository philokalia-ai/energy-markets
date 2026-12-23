# Euphemia v2

Day-ahead prices for 39 European bidding zones from **measured** supply curves: one method for every zone, no hand-set bids, all
zones cleared together. It lives beside v1 (the Julia model in `src/`) and shares no code with it. It reads DuckDB files only: the extract, and a small file with
our own models' load, wind and sun forecasts (table `live_inputs`: zone, series `load` / `wind_and_sun` / `sun`, date_time_utc, mw).

    supply of a technology at price P = recent output at this hour + slope x capacity x [ curve(P) - curve(recent prices) ]

| file | what it does |
|---|---|
| `settings.toml` | every number chosen by a person, with its reason; nothing is chosen elsewhere and there are no switches |
| `calendar.py` | hours, Brussels delivery days, "same hour k days earlier" |
| `source.py` | DuckDB to hourly arrays; with a gate day, everything not known at its noon gate is deleted here |
| `checks.py` | compares each day with its own past; bad or missing values get a named fallback that is counted |
| `links.py` | which links exist (from flows) and their capacity (day before, else sized from flows and prices) |
| `clearing.py` | the coupled clearing (HiGHS) and its proof: a duality gap computed without the solver |

## Run the tests

    cd v2 && uv sync --locked && uv run pytest

They need no network and no database: `tests/world.py` makes up a market of eight zones and writes it into a DuckDB file shaped
like the extract, with the traps of the real tables. No real prices are stored here, because ENTSO-E's terms for republishing
them are not settled. `tests/faults.py` holds the 30 injected input faults.

## How a day is proved right

The clearing is a convex problem, so its own prices give a lower bound on the cost of any solution. `duality_gap` is the
distance to that bound in EUR, computed from the full curves. It is zero only at the optimum and shrinks with the square of the
price step: at the final step of 0.1 EUR/MWh it is 44 to 82 EUR a day on some 750,000 MWh traded between zones.
