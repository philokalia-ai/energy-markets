# Euphemia results browser (static SPA)

A dependency-free single-page app for browsing the two current forecasts per
bidding zone against settled actuals: **Timestral + physics** (the headline
forecast) and the **physics clear** (cv45). Owner rule: the site shows the latest
and best only — see [CLAUDE.md](CLAUDE.md). Plain HTML/CSS/JS
— no build step, no CDNs, no external requests.

```bash
python3 -m http.server 8000 --directory web   # then open http://localhost:8000/
```

Any static file server works; `file://` will not, because browsers block
`fetch` there. Production is Cloudflare (energy.philokalia.ai) serving `web/`
from `main`.

## One track

The site shows the physics on our own ex-ante weather inputs (`input_mode`
starting with `weather`) only; the payloads also carry the announced-input
(`entsoe*`) rows, which the SPA filters out. The live Timestral + physics issue is
conditioned on this same weather-track lead-1 sim.

The site and the API publish **lead 1 only**: the forecast of the next market day. The
pipeline also clears leads 2–7 (physics only, no Timestral line); they lose to last week's
price, so the API worker drops them from the zone, scoreboard and map payloads
(`PUBLISHED_LEAD` in `workers/api/src/shape.js`) and serves no book for a day after tomorrow.

## Live score and backtest

Every score names its window and whether it is live or a backtest. The live score of the
forecast is computed in one place, `live-score.js`, from the scoreboard's since-freeze window
(see the file for the definition); every page that quotes the two-year backtest (rMAE 0.578)
puts it next to that live number. No live number is written into the pages.

## Views

- **Recent days** — a ribbon around now (6 cleared days, 3 on a phone, and tomorrow
  until its auction clears): Timestral + physics (solid violet, q10–q90 band; a day that only has the
  06:30 prices-only issue is labelled so and dashed), the physics clear labelled
  with its code_version, and the settled actual. Each day's caption gives the
  headline forecast's MAE, named ("Timestral 31", or "physics 47" on a day without a
  Timestral issue). A cleared day whose actual is missing reads "no actual". See
  `models.html`.
- **Map** — day-average price per zone (Forecast / Actual), plus **Error %**:
  the exporter-computed load-weighted WAPE per zone-day (null until the day
  settles). A settled-only metric on an unsettled day renders an explicit
  "Not settled yet" state — never a blank map, never synthetic numbers.
- **Solver** — how the 39-zone coupled auction produces the prices: the
  GME/OMIE €0.00 validation, "a price is a dual", an interactive two-zone toy
  (drag the ATC slider: islanded → congested → coupled), a real congested
  border-hour from `/api/v1/flows`, and the two-pass anchor click-through.
- **Predicting RES & loads** — the open input model. A map colours the 5 pilot
  zones (GR, ES, DE_LU, SE2, NL) by tomorrow's predicted midday RES coverage
  and flags collapse risk; clicking one opens the driver time series
  (temperature, GHI, cloud, pressure, 100 m wind, reservoir) aligned with the
  prediction and the actual. Recipe: [docs/predictions.md](../docs/predictions.md).
- **Zone explorer** — per day: Timestral + physics (hourly), the physics clear and the actual at the
  day's own resolution — hourly, or 15-minute with Timestral drawn as an hourly step and a 15-min table
  grouped by hour. Each day carries its `resolution` (`PT60M` | `PT15M`); without it the stamp spacing
  decides.
- **Order book** — per zone × market day × hour, the merit-order supply ladder
  by ascending offer price (x = cumulative MW, y = €/MWh), coloured by owner,
  with dashed markers where the clearing price and the settled actual landed.
  Hour slider + play-through-day.
- **Scoreboard** — physics MAE / bias / Pearson corr / naive rMAE by window, plus
  Timestral MAE / rMAE in the D-1 group (the published Timestral vintage per day,
  `bin/tsfm_backfill_scores.jl` `tsfm_live_fields`; a failure exports the board
  without them).
- **Models** (`models.html`) — what the two forecasts are and how good they are.

## Data plane

**One plane, live only:** the Worker API at `https://api.philokalia.ai/api/v1/…`,
backed by R2 parquet the pipeline uploads seconds after each DB write
(`bin/export_web_parquet.jl` + [`workers/api/`](../workers/api/README.md)).
Fresh without a deploy. Disable with `?live=0`, point elsewhere with
`?api=<base>`; the footer shows a freshness badge from `/api/v1/manifest`.

There is **no bundled snapshot and there are no runtime fixtures**. The owner
directive is absolute: synthetic data must never render as if it were model
output. When the API does not answer, every view paints an honest **"Live data
unavailable — retry"** state (the shared `liveUnavailable` component) — it never
substitutes a snapshot. To develop offline, run the worker locally
(`wrangler dev --persist-to …`) and open the site with
`?api=http://127.0.0.1:8787/api`. The only fixtures in the repo live under
`workers/api/test/fixtures/` and are never served to a browser.

## Data contracts

`scoreboard` — aggregate accuracy per zone × window × track, lead 1.
`zones/<ZONE>` — per-day hourly predictions and actuals (days newest first;
`actual` is `null` for hours that have not settled):

```json
{"zone": "GR",
 "days": [{"date": "2026-08-26", "lead_days": 1,
           "prediction_made_utc": "2026-08-25T06:40:00Z",
           "hours": ["2026-08-26T00:00:00Z", "…"],
           "sim": [61.2], "actual": [58.9],
           "mae": 18.2, "bias": -3.1, "corr": 0.91}]}
```

`GET /api/v1/books/:zone/:date` — the merit-order ladder. Per hour, `supply` is
ascending in offer price and `demand` descending; each order is
`[price €/MWh, mw, ownerIdx]` indexing `owners`. The clearing price and settled
actual are not in the book — the SPA overlays them from `zones/<zone>`.

`GET /api/v1/inputs/:zone` — the per-zone driver + prediction panel (columnar
series, hours ascending: `temp_c`, `ghi_wm2`, `cloud_pct`, `pressure_hpa`,
`wind100_ms`, `pred_*`, `ref_*`, `act_*`, `vintage_lag`).
`GET /api/v1/inputs/reservoir` — weekly fill ratio and dryness per hydro zone.
`GET /api/v1/inputs/manifest` — freshness, column dictionary, and the per-zone
midday RES-coverage summary the map colours by.

Every payload carries the producing `code_version` (the exporter's
`ENERGY_PRICES_CODE_VERSION`, currently 45; zone rows carry the version that
produced each forecast). Metric
conventions: **bias** = simulated − actual (negative = model under-prices),
**MAE** in €/MWh, **corr** = Pearson on hourly prices, all over realized hours
only (AT and DE_LU hourly scores currently use the early EXAA auction as the
actual, their native 15-min scores SDAC; a switch to SDAC is pending). Physics
forecasts are frozen at `prediction_made_utc` and never revised (the `gbm` /
`stats` rows are rewritten daily, and a same-mode `tsfm*` reissue replaces the
earlier values) — this is an ex-ante counterfactual whose prices are never a regression target (its
calibrated bidding characteristics are flagged `price_informed` in
`src/merit_order/zone_profiles.jl`), so persistent residuals are findings about
the real market, not tuning targets. The `gbm`, `stats`, `tsfm*` and `p_le0`
fields are statistical overlays that read settled prices, never part of the
counterfactual. The site draws `tsfm*` (labelled "Timestral + physics" when
`tsfm_input_mode` is `postsim`) and `p_le0`; `gbm` / `stats` stay in the payload
but are not shown.

Reference JSON shapes are produced by `bin/export_forecast_json.jl`; the R2
parquet by `bin/export_web_parquet.jl` and `bin/export_prediction_inputs.jl`.
