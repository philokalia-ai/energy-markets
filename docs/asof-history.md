# The as-of physics history

The TSFM overlay calibrates on the physics' own past: the lead-1 weather-track price of every recent delivery day.
This page says how that history is built, so that it is the history of the physics the live run uses today, issued
exactly as the live run is issued.

## Why the live record is not that history

`simulations.forecast_prices` holds what each day's writer published, on whatever code and protocol it ran:

- **Code.** 24 Nov to 5 Dec 2026 alone was written by six commits (09b67ef/cv45, 1fe3938, bd0aee4, c5909da,
  3987164, c98e11a). Every row says `code_version = 46` and no commit.
- **Protocol.** Until 3 Dec the morning run froze the slice. It ran without the pre-gate network fallback (#489)
  and cleared on 3–85 of 108 links. Since 4 Dec the lead1 slot clears on all 108, with JAO.
- **Size of the effect.** livegap-1206 measured this over 26 Nov–3 Dec: live MAE 94.0 against 68.5 for an as-of
  re-run on one code and protocol. 46 points of it come from the morning slot's missing fallback.

## The design

**One builder.** `bin/asof_replay.jl`, the live `main()` with the clock pinned to the issue and the extract masked
by the as-of rule. It is the same re-run the nightly shadow (`forecast-shadow.yml`) compares with what was
published. A history day is the product slot re-run: the `lead1` profile at that day's published issue, on the
weather tape of the run that wrote it. There is no other builder; `run_retro` reads the final store and is not
as-of.

**A day with no published product** is re-run at the slot's nominal issue, D-1 09:05 UTC (`NOMINAL_ISSUE_UTC` in the
workflow; the lead1 slot has issued about 09:05 since 4 Dec 2026, and earlier products were issued 08:18–10:06).
Everything else is the same rule: the same as-of mask, the same weather. Only days before the first tape can be
built this way, because from then on no writer means no tape, and the day is skipped. A failed lookup is not "no
product": `bin/forecast_health.py` exits 2 and names what it could not read (the forecast API, or GitHub), and the
plan skips the day with that reason and flags it. The rows are not tagged apart; their `prediction_made_utc` is D-1
09:05:00.

**One identity.** `bin/physics_identity.sh` names a commit's physics: a hash of `src/`, `bin/*.jl`,
`bin/forecast_profile_env.sh`, `Project.toml`, `Manifest*.toml` and `data/`. A docs, web, workflow or Python change
keeps it. The list is deliberately wide. A missed path would mix two physics in one history without anyone
noticing, while an extra rebuild only costs runner time.

**Its own table.** The history goes to `simulations.forecast_history`, keyed by
(identity, date_time_utc, bidding_zone, lead_days, input_mode), created by the first transfer that writes it. It
cannot share `forecast_prices`, whose unique key (hour, zone, lead, code_version, input_mode) would collide with
the live row at cv46. Scores, the scoreboard and the public site never read it.

**The write path.** fill → run → transfer, as every other writer:

1. `asof_replay.jl` writes the re-run to its results DuckDB.
2. It closes the live slice ops that `main()` logged ("asof replay: never transferred"), so no transfer of a
   replay can write the live record.
3. With `--history IDENTITY`, it logs one `history_slice` op per slice.
4. `bin/transfer_run_results.jl` applies these ops in one Postgres transaction. Each op replaces that identity's
   slice and refuses rows outside the slice or not after its issue.

**Where and when** (`.github/workflows/asof-history.yml`):

| | when | days | runs on |
|---|---|---|---|
| nightly | after the shadow | today's delivery day | `energy-markets-k8s`, the nightly extract |
| rebuild | the owner dispatches it after a physics merge | `from..to`, default the last 90 | the same, 4 days in parallel |

- **Jobs.** `plan` (GitHub-hosted) finds each day's published issue and its writer's tape. `build` (one job per
  day, no secret) re-runs it. `transfer` is the only job with the Postgres secret. It runs under the
  `asof-history` environment, whose protection rules are the owner's: required reviewers make every write wait
  for approval.
- **Protected windows.** A build day starts only outside 06:00–08:30 and 10:30–12:15 UTC with 40 minutes to
  spare. A day refused by the guard fails alone; dispatch it again.
- **Duration.** One day takes 5–6 min at a 3.5 GB peak. 90 days on 4 pods take about 2.5 h plus setup.
- **The plan's cost.**
  - **The API:** its ~40 zone files are fetched once per plan (`--api-cache`), about 30 s.
  - **Before the first tape:** a day needs only its published issue, so it makes no GitHub call (`--issue-only`),
    under 1 s. A day before the lag-1 archive is skipped without any lookup.
  - **A tape day:** 5–9 s on the box. It reads the day's runs' logs up to the writer, then the tape.
  - **Bounds:** every `gh` call is bounded (120 s), and each day logs its outcome and time.
  - **Measured:** 90 days (9 Sep–7 Dec) planned in 82 s. Once all 90 are tape days (March 2027), it should take
    about 90 × 12 s ≈ 18 min (counting an expired writer artifact's rescue copy), within the plan's 45 min.

**Weather.** Tapes are kept 90 days (they were kept 7). An artifact keeps the retention it was uploaded with, so
the workflow's `rescue` job also re-uploads every planned day's tape as `tape-<day>` for 90 days. When the writer's
own artifact has expired, the plan reads that copy. Dispatched over the last 7 days when this merges, it keeps the
tapes uploaded before.

The day decides the weather (`FIRST_TAPE_DAY` in `bin/asof_replay.jl`, 7 Dec 2026, the first product with a tape).
There is no option:

| delivery day | weather | tag (`forecast_history.weather`) |
|---|---|---|
| from 7 Dec 2026 | the writer's tape; if it expired with no kept copy, the day is skipped | `tape` |
| 12 Sep – 6 Dec 2026 (no tape exists) | the lag-1 vintage, the GFS run of the day before, from the lag-1 archive (below) | `lag1` |

`asof_replay.jl` refuses the other kind of file: a tape says `source = weather tape` in its metadata, an export
does not.

- **Accuracy.** Over 26 Nov–3 Dec, the live run's lag-0 weather against the replay's lag-1 (with the residual)
  was worth −12.3 MAE [−27.2, +0.9] (livegap-1206). Lag-1 days are as-of and on one physics, but their weather is a
  day older than the live run's.
- **Ageing out.** The two kinds never cover the same day. The last lag-1 day (6 Dec) leaves the 60-day window on
  D = 5 Feb 2027 and the 87-day window (`-phys`) on D = 4 Mar 2027. The overlay prints how many lag-1 days its
  window holds.

**The lag-1 archive.** One fixed file holds the lag-1 values the re-run reads (every cell × variable of
`bin/export_weather_vintages.jl`) for 8 Sep–6 Dec 2026:
- 8 Sep–6 Nov as the self-hosted open-meteo served them on 18 Nov;
- 7 Nov–6 Dec exported from it on 7 Dec.

The instance no longer serves the days before 6 Nov 2026 (it answers null), so this file is their only source. The
workflow names it (`LAG1_ARCHIVE`) and pins its sha256 (`LAG1_ARCHIVE_SHA256`).
- **Each lag-1 build job** copies it from the runner server's read-only `/opt/euphemia` and checks the sum. A
  missing or different file fails that day; nothing calls open-meteo.
- **The first day it serves** is its first day + 4 (a re-run reads D-4..D), 12 Sep 2026. The plan skips earlier days.
- **The owner copies it once** to `/opt/euphemia/data/asof-history/` on the runner server. It can be deleted after
  D = 4 Mar 2027, when no lag-1 day is read any more.

**JAO.** Core JAO rows carry no publisher stamp. ceres `jao.fetch_log.first_seen_at` (pankgeorg/ceres#741) records
when the rows of a (ccr, UTC day) first reached the store, and the extract carries the table.
- **The rule** (`asof_predicate`): an unstamped row counts at an issue once `first_seen_at` of its (ccr, business
  day) is at or before it. The business day is the row's Europe/Brussels date: the late-evening UTC hours arrive
  with the next day's publication.
- **From when** (`JAO_FIRST_SEEN_DAY`): this applies from business day 8 Dec 2026. ceres's first stamping pull
  (6 Dec 19:36Z) re-fetched 4–7 Dec, which were already stored, so their stamp is that pull and not their arrival.
- **Before 8 Dec, or without `first_seen_at`:** the old rule holds, so an unstamped row counts as published at any
  issue. Since 4 Dec, Core has been published before the product slot (08:15–08:55 against an issue around 09:05).
- **An extract without `jao.fetch_log`** is read under the old rule only while it holds no unstamped row of 8 Dec
  or later. Otherwise the re-run refuses.

## The reader

`bin/emit_tsfm_overlay.py --mode postsim` (`sim_from_db`) reads the sim covariate from two places:

- **Days before D:** the history of its own checkout's identity (`HISTORY_SQL`).
- **D itself:** D's live lead-1 vintages (`SIM_SQL`), because D's re-run does not exist yet at the overlay's issue.

It refuses (ValueError, so the job fails) when the history lacks more than `HISTORY_GAP_DAYS` (3) of the window's
market days: 60, or 87 for the `-phys` arm. It never falls back to the live rows. Such a day keeps its 06:30
pre-gate overlay, as on any day the post-sim job fails.

- **Cold start after a physics merge.** The new identity has no history until the rebuild has run (about 2.5 h,
  outside the protected windows). A merge in the afternoon or evening, dispatched at once, loses no post-sim day.
  A merge between about 05:20 and 10:40 UTC loses that day's.
- **Before the first tape.** Days 12 Sep–6 Dec 2026 are built from the lag-1 archive. The three days with no
  published product (2, 3 and 22 Oct) are built at the nominal issue, so a rebuild fills both windows at once with
  no day missing.