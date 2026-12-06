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

**Weather.** Tapes are kept 90 days (they were kept 7). An artifact keeps the retention it was uploaded with, so
the workflow's `rescue` job also re-uploads every planned day's tape as `tape-<day>` for 90 days. When the writer's
own artifact has expired, the plan reads that copy. Dispatched over the last 7 days when this merges, it keeps the
tapes uploaded before. Days with no tape at all (before 7 Dec 2026, or expired with no copy) are skipped and listed,
never re-run on another weather vintage. The history therefore starts
on 7 Dec 2026 and reaches the overlay's 60 days in early February 2027.

**JAO.** Core JAO rows carry no publisher stamp and count as published at any issue. Since 4 Dec, Core has been
published before the product slot (08:15–08:55 against an issue around 09:05), so this is right on recent days but
not on every day. ceres `jao.fetch_log.first_seen_at` (pankgeorg/ceres#741) records when rows first reached the
store. Once it reaches the extract, the as-of rule uses it (a follow-up PR).

## Not in this change

- **The overlay's reader.** `bin/emit_tsfm_overlay.py` still reads `forecast_prices`. It should read
  `forecast_history` for its own checkout's identity and refuse when that history is short. There must be no
  fallback to the live rows, which would mix again.
- **Days before 7 Dec 2026.** Building them would need a second weather path (lag-1 vintages), so they are left
  out. The owner decides between waiting for 60 tape days and a one-off lag-1 backfill tagged as such.
