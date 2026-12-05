# Forecast health: the gate and the shadow

From 21 October to 2 December 38 of 41 morning forecasts were cleared on a degraded network, and nobody saw it for six
weeks; every incident since was found by hand. Two observers now tell a person on Slack, the same day or the next
night, when the published forecast is broken or degraded. Neither touches the forecast: they read what it published
and what it logged, and they write nothing but their own run's summary and the Slack messages.

| | gate (`forecast-health.yml`, `bin/forecast_health.py`) | shadow (`forecast-shadow.yml`, `bin/asof_replay.jl`) |
|---|---|---|
| question | did the slot publish, on time, on a complete network, with its own inputs and the postsim overlay? | did the live run read the state that was published by its issue time? |
| when | product 11:50 UTC, reference 22:15 UTC, on D−1 | after the 02:00 extract refresh, on D (≈ 03:00–04:30 UTC) |
| where | GitHub-hosted runner: it must not depend on the k8s runner it watches | `energy-markets-k8s` (needs Julia and the extract); finding the writer runs and Slack on GitHub-hosted runners |
| reads | the public API (lead 1), the day's `daily-forecast.yml` logs and `presence` artifacts | the extract on the runner's data volume (handed over by `refresh-extract.yml`) and the writer run's `weather-tape` artifact |
| secrets | `SLACK_WEBHOOK_URL` only | none in the re-run job; the workflow token (`actions: read`) in the job that fetches the tapes |

## What each catches

| fault | example | caught by |
|---|---|---|
| slot missing, late, or zones lost | runner without `gh`; 2 h 16 min open-meteo hang; "dispatched run not found"; ENTSO-E token | gate: MISSING, LATE, WRITER |
| cleared on a state that was incomplete when it ran | 26 Nov morning: frozen at 08:30, an hour before JAO Nordic, 3 links of 108 | gate: NETWORK |
| a degraded variant published | overlay `pregate0630` or missing; physics replaced after the overlay; model-filled or carried D−1 feeds; leads 2–7 missing in the store | gate: TIMESTRAL, INPUTS, LEADS |
| the run read another state than the one published by its issue | 25 Nov 18:06 entsoe run during an ETL delete/re-upload: 25 zones at €3,000; EE↔LV capacities stamped before the issue but not yet ingested (21, 27 Nov) | shadow: SHADOW |

Not caught, on purpose: a model weakness that the as-of re-run shares (3–4 Dec: Germany at the cap while the market
cleared near €550). It is not a run fault and it is not fixable the same day; it belongs to the scarcity work and the
scorecard. The shadow is never compared with settled prices.

## Gate rules

D = the delivery day; UTC day D = the clear of UTC date D in the run; the gate time = D−1 12:00 Brussels.

| code | fires when |
|---|---|
| MISSING | a zone has no lead-1 slice of the slot's track for D in the API, or fewer than 24 hourly values |
| LATE | product only: the physics `prediction_made_utc` is after the gate time |
| WRITER | no `daily-forecast.yml` run of D−1 logged the write of the published slice (its network and inputs cannot be checked) |
| NETWORK | product: in the writer's clear of UTC day D, links < 0.9 × those of UTC day D−1, or in-footprint border-hours < 0.9 ×; or the published slice is still the provisional `weather+network`; or the writer logged JAO not ready for D |
| INPUTS | the published mode carries `+model` or `+carry` (the zones and feeds from the writer's log) |
| TIMESTRAL | product: an overlay that is not `postsim`, or that was issued before the physics slice it should carry |
| LEADS | product: the last weather-track run's `presence` lacks 39 zones for one of leads 2–7 |

One Slack message per rule that fires, naming the zones and the writer run; nothing when all is well. A gate that
cannot run posts that it could not run. There is no daily "all well" digest: it would train people to ignore the
channel, and silence already means healthy because the gate reports its own failures.

## The shadow

For each slot (product: the lead1 profile; reference: the entsoe profile, lead 1 only) the real `daily_forecast.jl`
`main()` is re-run with the clock pinned to the published `prediction_made_utc`, on the extract filtered by the
as-of rule of `bin/asof_replay.jl` (the one copy of the rule the replays use): ATC rows by their ENTSO-E
`update_time_utc`, JAO rows by `last_modified_utc` (Core rows carry no stamp and count as published), outage versions
by their publication time, the stored input corrections by `created_at`. SHADOW fires when ≥ 3 zones differ from the
published physics by more than max(€25, 25 % of the zone's mean settled price on D−1) on average over D, or one zone
by more than €100.

The weather is the live run's own. Every `daily_forecast.jl` run keeps the open-meteo answers it got over HTTP in
`weather-tape.duckdb` next to its results DuckDB, in the layout `EUPHEMIA_WEATHER_DUCKDB` answers from
(`bin/weather_duckdb.jl`; there is no switch, and a retry in the same run dir merges into the earlier attempt's tape);
`daily-forecast.yml` uploads `run-local/weather-tape.duckdb` as the `weather-tape` artifact (7 days). The shadow finds the run that wrote the published slice (the gate's writer
rule), takes its tape, and re-runs with open-meteo unreachable: the same requests get the same values, and a request
the live run did not make fails the re-run rather than read another vintage. Without the tape a re-run a night later
reads a newer GFS run than the live one did, and Germany near scarcity moves by hundreds of euros on that alone
(4 December: see the pull request), which would page someone for the weather. The reference (entsoe) track reads no
open-meteo weather.

What the shadow cannot see: a state that was itself incomplete at the issue (26 Nov morning: JAO was published after
the run; the gate's NETWORK sees it). A slice whose writer kept no tape (a run that crashed before exit) is reported
as not cross-checked.

## Runner budget

ARC scale set `energy-markets-k8s` (infra `applications/arc-runners-energy-markets.yaml`): at most 4 runner pods, each
requesting 6 Gi (limit 96 Gi). The shadow takes one pod.
- Memory: a product re-run peaked at 3.4–3.6 GB resident (7 runs), the reference re-run at 3.3 GB (4 Julia threads),
  inside the 6 Gi request. The two re-runs are sequential.
- Time: 5.1–5.6 min (product) and 3.9 min (reference) on 4 cores once compiled, measured offline on the weather the run
  read from a file, as the tape is read; with checkout, setup and precompile from the cached depot, expect 20–40
  minutes for the job. Each re-run step is bounded at 45 minutes and the job at 110.
- The 06:30 and 08:30 slots: the shadow starts after the 02:00 extract refresh and refuses to start after 04:30 UTC,
  so even at its bound it ends by 06:20. It never holds a pod when the 06:30 pre-gate run starts, and the 08:30 slots
  are hours later. On a night when the refresh finishes after 04:30 there is no shadow (the job says so).
- The re-run makes no weather request over the network (the tape answers), so a rate-limited open-meteo cannot hold
  the pod.

## Owner setup

- `SLACK_WEBHOOK_URL` (repository secret): the gate, the shadow and `daily-forecast.yml` post with it. Until it is
  set, the problems are in each run's summary only.
- Nothing else: the gate and the shadow's tape fetch use the workflow's own token (`actions: read`); the shadow reads
  `/data/extracts`, which `refresh-extract.yml` writes after its push (one 6.7 GB file, plus a temporary copy while it
  is replaced, on the `energy-markets-data` volume: check its free space). The weather tapes are artifacts of
  `daily-forecast.yml` (a few MB per run, 7 days).

## The test

Rules and thresholds were fixed before scoring. The first gate rule set failed (5 false alarms on 14 ordinary days,
from rules on the physics' distance to yesterday's price and on caps); the rules above are the second set, and the
first 14 live days after this is merged (or after the Slack secret is set, whichever is later) are its fresh check:
at most 1 false alarm, and no incident found by hand that a rule here should have raised. The history is in the pull
request that added this page.
