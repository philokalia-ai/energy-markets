#!/usr/bin/env julia
#
# Daily ex-ante price forecast (invoked by .github/workflows/daily-forecast.yml).
#
# Discovers not-yet-realized EUROPE/ATHENS MARKET DAYS with complete input
# data, produces the full local delivery day and writes hourly price
# predictions to simulations.forecast_prices stamped with prediction_made_utc
# and lead_days, so accuracy can later be tracked honestly per region and per
# lead time (bin/score_forecasts.jl).
#
# MARKET-DAY WINDOW: ENTSO-E publishes day-ahead data per LOCAL market day.
# The forecast delivery day is the Europe/Athens market day D =
# [athens_day_start_utc(D), athens_day_start_utc(D+1)) — 21:00 UTC (D-1) →
# 21:00 UTC (D) under EEST, 22:00 UTC under EET (DST-aware; 23/25-hour days at
# the transitions). At the D-1 evening run this window is fully published for
# all footprint zones, whereas the UTC calendar day D is missing its local
# tail. The window is produced with the existing UTC-day machinery by clearing
# TWO UTC days and stitching (ex-ante :v2 flows are the cv16 default on this
# path — never overridden here):
#   - UTC day D-1 (fully published) → keep only hours ≥ athens_day_start_utc(D)
#   - UTC day D (unpublished tail auto-dropped by the coupled-grid
#     intersection trim, PR #117) → keep hours < athens_day_start_utc(D+1)
# Cost: 2 coupled solves per market day (UTC-day clears are cached within a
# run, so N consecutive market days cost N+1 solves).
#
# HONESTY GUARANTEES:
# - A day is only predicted if it is strictly beyond the realized-data horizon
#   (MAX date of entsoe.actual_total_load). Writing a "prediction" for a
#   realized day is refused with an error (assert_unrealized).
# - HOUR-LEVEL GUARD: every written row's date_time_utc must be strictly after
#   prediction_made_utc (assert_hours_unrealized) — both solves at the evening
#   run are ex-ante, every stitched hour is in the future.
# - A zone-day is only written when the stitched window is COMPLETE (exactly
#   the expected 24 hours — 23/25 on DST-transition days); missing hours are
#   logged and the zone-day is skipped. Never publish a partial market day.
# - The eligibility gate: a footprint zone is short when its day-ahead load
#   forecast has <20 hourly rows in the window, or when it had a wind/solar
#   forecast in the last RES_BASELINE_DAYS realized days and has none now. On the entsoe track's
#   lead-1 day a short zone takes OUR MODEL's prediction for the missing feed (see MODEL FILL below)
#   and the day is forecast as 'entsoe+model'; a short zone the model cannot cover,
#   a short zone on any other lead, or a window with no offered ATC rows skips
#   the day loudly (verdict + reason logged per day).
#
# INPUT TRACKS (INPUT_MODE):
# - 'entsoe' (default, the REFERENCE track): ENTSO-E D-1 load + wind/solar
#   forecasts, exactly as before. Freezes in the evening — before delivery,
#   but after the 12:00 CET auction. Rows are stamped plain 'entsoe' when every
#   zone's D-1 load + wind/solar is published.
#   MODEL FILL (owner decision 2026-12-03, replay-1203 Q3; it replaces the carry of
#   the last known value of 2026-12-01 — the only missing-input path): on the
#   lead-1 day, a zone whose D-1 load or wind/solar forecast is missing/short takes,
#   on each UTC day of the window where that feed is not complete, the weather
#   track's own model prediction for that zone and feed (the load pack / weather
#   RES pack, LightGBM on the ML pilot zones — model_fill_plan), merged only into
#   the slots the TSO did not publish (the book's load_fill/res_fill hooks; a
#   published slot is never overridden). The slice is stamped 'entsoe+model' and is
#   PROVISIONAL: every later run recomputes the day — with the real feed it writes
#   the plain 'entsoe' slice and its transfer deletes the model slice; still short,
#   it rewrites the model slice whole. It is never written over a plain slice.
#   ceres' retry loop counts only the plain slice as lead-1 present
#   (bin/forecast_presence.jl), so it keeps retrying for the real feed until its
#   deadline; the last model slice stands if the feed never comes.
#   History: #207 (2026-07-28) retired the old LOAD_FILL/RES_FILL model fills
#   because a fill's composition depended on ETL timing at the run moment and the
#   result was frozen as a final vintage. Here the label says which zones and feeds
#   are model-sourced (the provisional records), and the slice stays provisional
#   until the real feed arrives, so the plain 'entsoe' track stays pure ENTSO-E.
# - 'weather' (the EX-ANTE track): ALL model inputs, uniformly — wind/solar
#   predicted from RAW open-meteo weather via bin/weather_res.jl AND load
#   predicted from the committed load models (bin/weather_load.jl) for EVERY
#   zone, so the prediction can be frozen BEFORE the auction gate with a
#   composition that never depends on which TSOs happened to publish early.
#   The ENTSO-E RES eligibility requirement is REMOVED and the LOAD gate is
#   replaced by MODEL coverage (a zone the load model cannot cover keeps the
#   day ineligible — no silent TSO mixing); the ATC gate stays as-is. Book
#   construction OVERRIDES whatever ENTSO-E RES exists to the weather-RES
#   prediction on every timeslot (renewable_modifier — same mechanism the
#   entsoe track's real RES forecast uses, so it propagates into net demand,
#   the scarcity margin and the peak-hour shape, not just the raw supply
#   curve) and fills any hour the TSO published nothing for (res_fill hook,
#   the RES twin of load_fill below) so the override always has an entry to
#   reshape; load is overridden the same way (load_modifier + load_fill) —
#   every hour of every track input is model-sourced. (Fixed 2026-08:
#   RES used to be zeroed via renewable_modifier and re-injected as a
#   separate extra_orders supply block, which bypassed net demand entirely —
#   see docs/experiments/weather-track-hook-fix.md.)
#   Rows are stamped input_mode='weather' (model load is the track's core, not a
#   fill), with one exception:
#   NETWORK (replay-1126 Q4): the lead-1 slice of an EARLY run (the morning
#   profile, EUPHEMIA_LEAD1_EARLY=true) issued while the delivery UTC day's
#   network is incomplete — JAO not ready for D (jao_day_ready, per CCR) or fewer
#   published in-footprint links for UTC D than for UTC D-1 — is stamped
#   'weather+network' and is PROVISIONAL. The lead1 profile (08:55 REQUIRE_JAO /
#   09:55) always writes the plain 'weather' slice; its transfer deletes the
#   provisional one. Prices are not touched by this rule, only the label. Finality:
#   from the gate the postsim overlay uses (PROVISIONAL_DEADLINE) the slice that
#   exists is final — an early run writes plain and no run replaces a provisional
#   slice, so the overlay always has a vintage made by its gate. The dispatcher's
#   presence treats a network-only provisional slice as needing no data retry
#   (the lead1 slots own it; bin/forecast_presence.jl).
#   The slice identity is
#   (market_date, lead_days, input_mode) so the two tracks NEVER overwrite
#   each other. code_version is per-row PROVENANCE, not part of the slice
#   identity: the no-clobber guard and the slice delete are CV-AGNOSTIC (a
#   slice frozen under an earlier code_version is never rewritten by a later
#   one — vintages are immutable across model upgrades), while writes stamp
#   the current code_version.
#
# Env vars:
#   OPTIMIZER      'highs' (default; the only solver) / 'auto'
#   INPUT_MODE     'entsoe' (default) / 'weather' — see INPUT TRACKS above
#   MAX_LEAD_DAYS  furthest lead to attempt, default 7
#   FORCE_RERUN    'true' to rewrite an existing (market_date, lead, mode)
#                  slice — at ANY code_version (vintages are otherwise immutable)
#   ZONES          comma-separated footprint override (FOR TESTING ONLY, e.g.
#                  a 5-zone footprint);
#                  default = the 39-zone EU footprint
#   CLEARING_MODE  label stored on forecast rows (default 'multi_zone_eu')
#   SKIP_CLEAR     'true' = run discovery + eligibility logging only, never
#                  solve (debugging escape hatch; since cv20 the clear runs
#                  in decomposed mode, which HiGHS solves)

using Euphemia, Dates, Statistics, LibPQ, DataFrames, DuckDB

include(joinpath(@__DIR__, "forecast_common.jl"))
include(joinpath(@__DIR__, "weather_res.jl"))    # guarded main; pure helpers + open-meteo fetch
include(joinpath(@__DIR__, "weather_load.jl"))   # guarded main; load model (features + fetch + predict)
include(joinpath(@__DIR__, "ml_inputs.jl"))      # LightGBM input models (scorer + feature port, PR #252)
include(joinpath(@__DIR__, "emit_input_corrections.jl"))  # cv32 daily correction emitter (PR #318 follow-up)

const OPTIMIZER = get(ENV, "OPTIMIZER", "highs")
const INPUT_MODE = let m = lowercase(get(ENV, "INPUT_MODE", "entsoe"))
    m in ("entsoe", "weather") ||
        error("INPUT_MODE must be 'entsoe' or 'weather' (got '$m')")
    m
end
const MAX_LEAD_DAYS = parse(Int, get(ENV, "MAX_LEAD_DAYS", "7"))
# JAO-aware pre-gate schedule (2026-08-26, docs/experiments/jao-maxbex-atc.md):
# JAO publishes tomorrow's flow-based capacities at 10:30 CET on D-1 (08:30 /
# 09:30 UTC), 1.5 h before the 12:00 CET gate. The 06:30 UTC run therefore
# produces leads 2..7 only (MIN_LEAD_DAYS=2) and lead 1 is frozen by a later
# run that has JAO: 09:05 UTC with EUPHEMIA_REQUIRE_JAO=true (skips the day if
# JAO has not published yet — the winter case) and 10:05 UTC without it (always
# produces, JAO if present). Vintages stay immutable: whichever run writes
# first wins and the other finds the slice present — except a provisional
# 'weather+network' slice of the morning run (NETWORK below), which the lead1
# slots replace until the provisional deadline.
const MIN_LEAD_DAYS = parse(Int, get(ENV, "MIN_LEAD_DAYS", "1"))
const REQUIRE_JAO = lowercase(get(ENV, "EUPHEMIA_REQUIRE_JAO", "false")) == "true"
const FORCE_RERUN = lowercase(get(ENV, "FORCE_RERUN", "false")) == "true"
const SKIP_CLEAR = lowercase(get(ENV, "SKIP_CLEAR", "false")) == "true"
# PROVISIONAL slices (generic): a live slice computed on inputs known to be
# incomplete is stamped `<mode>+<reason>[+<reason>…]` (e.g. 'entsoe+model'). It is never frozen: every later
# write of the (market_date, lead) replaces it, a plain `<mode>` write supersedes it, and the dispatcher's
# presence counts only the plain slice (bin/forecast_presence.jl), so it keeps retrying for complete inputs.
# Its provenance is a list of records, each with a "reason" (for model: zone, feed, utc_day, hours). A new
# trigger adds a reason here and its records — no second mechanism. ('entsoe+carry' slices written before the
# model fill keep their mode in the store; no run writes them any more.)
const PROVISIONAL_REASONS = ("model", "network")
# NETWORK (weather track, lead 1): an EARLY lead-1 run (the morning profile; the lead1 profile's 08:55/09:55
# slots finalize lead 1) stamps its slice 'weather+network' when the delivery day's network is incomplete at
# issue (network_incomplete). Set by bin/forecast_profile_env.sh for the morning profile only.
const LEAD1_EARLY = lowercase(get(ENV, "EUPHEMIA_LEAD1_EARLY", "false")) == "true"
"""
    provisional_deadline(day) -> DateTime (UTC)

Finality of a provisional lead-1 slice of market day `day`: the gate of the postsim overlay
(bin/emit_tsfm_overlay.py `gate_utc`, which uses only sim vintages made at or before it). From it on, the
slice that exists is final: no run replaces a provisional slice, and an early run writes plain.
"""
provisional_deadline(day::Date) = Euphemia.auction_gate_utc(day; rule=:auction_local)   # D-1 12:00 Brussels, as gate_utc
"The provisional mode of `base` for `reasons` ('entsoe' + [\"model\"] → 'entsoe+model')."
provisional_mode(base::AbstractString, reasons) = base * join("+" .* sort(unique(String.(reasons))))
"`(base, reasons)` of an input mode: 'entsoe+model' → (\"entsoe\", [\"model\"]); a plain mode has no reasons."
function split_mode(mode::AbstractString)
    parts = split(mode, "+")
    return String(parts[1]), String.(parts[2:end])
end
is_provisional(mode::AbstractString) = !isempty(last(split_mode(mode)))
# Inter-zone throttle for the per-zone open-meteo fetches (weather track). A run
# fires up to 39 load + 39 RES fetches back-to-back; against the PUBLIC open-meteo
# API that returns 429 (Too Many Requests) mid-burst — that is exactly what
# refused FI/PT on 2026-07-26 and made the day INELIGIBLE. Spacing the calls keeps the rate under the API's
# per-minute window; the 429-aware retry in weather_res/weather_load is the
# backstop. Set 0 to disable (e.g. against a self-hosted instance).
const OPENMETEO_ZONE_THROTTLE_S = parse(Float64, get(ENV, "EUPHEMIA_OPENMETEO_ZONE_THROTTLE", "0.6"))
# ML input models (PR #252): on the weather track, the per-zone-winner LightGBM
# predictions REPLACE the linear-pack predictions for the 5 pilot zones
# (bin/ml_inputs.jl ML_PILOT_ZONES / ML_USE_NEW); the other 34 zones keep the
# packs, and the entsoe track is untouched. Default ON for the weather track;
# EUPHEMIA_ML_INPUTS=false/0/off is the kill-switch (house style — read here, not
# memoized). Inert unless INPUT_MODE=weather.
const ML_INPUTS_ON = lowercase(get(ENV, "EUPHEMIA_ML_INPUTS", "on")) ∉ ("false", "0", "off", "no")
const CLEARING_MODE = get(ENV, "CLEARING_MODE", "multi_zone_eu")
const ZONES = let z = [String(strip(s)) for s in split(get(ENV, "ZONES", ""), ",") if !isempty(strip(s))]
    isempty(z) ? FORECAST_FOOTPRINT : z
end
const CV = Euphemia.ENERGY_PRICES_CODE_VERSION
# Clearing resolution of the product (cv46: 15 min, 96 periods per UTC day). The
# clear, the stitch and the completeness check all use it; forecast rows are
# written per slot (quarter-hour stamps).
const CLEAR_RES = Euphemia.CLEAR_RESOLUTION_MINUTES

# ── Pre-gate/7-lead + data-reset controls (docs/experiments/pregate-7lead.md) ─
# PRE-GATE: the ~06:30 UTC run that freezes lead-1 (tomorrow) BEFORE the 12:00
# CET auction. At that hour tomorrow's Day-ahead ATC is not yet published, so
# the network build degrades to the cv27 demonstrated-capability fallback
# (Network.PREGATE_ATC_FALLBACK) and the ATC eligibility gate does not block on
# absent Day-ahead rows. Default OFF ⇒ the classic evening-run behaviour,
# byte-identical. Inert unless a clear actually runs.
const PREGATE = lowercase(get(ENV, "EUPHEMIA_FORECAST_PREGATE", "false")) == "true"
# RETRO: reconstruct PAST market days at every lead 1..N from the historical
# previous_dayN weather vintages of the time (the data-reset backfill, Phase 2).
# EUPHEMIA_FORECAST_RETRO_ASOF is the RETRO WINDOW END (the last past market day
# to reconstruct); EUPHEMIA_FORECAST_RETRO_START (default 2026-07-01) the first.
# Rows are stamped is_retro=true + reset_tag; the writer refuses to clobber any
# LIVE vintage (additive fill). Empty ⇒ the normal live forward run.
const RETRO_ASOF = let s = strip(get(ENV, "EUPHEMIA_FORECAST_RETRO_ASOF", ""))
    isempty(s) ? nothing : Date(String(s))
end
const RETRO_START = Date(strip(get(ENV, "EUPHEMIA_FORECAST_RETRO_START", "2026-07-01")))
const RESET_TAG = get(ENV, "EUPHEMIA_FORECAST_RESET_TAG", "2026-08-01-reset")

"Latest fully-realized market day (MAX UTC date of entsoe.actual_total_load)."
function latest_actual_load_date()
    df = Euphemia.sql2df_with_retry(
        "SELECT MAX((date_time_utc AT TIME ZONE 'UTC')::date) AS d FROM entsoe.actual_total_load")
    (isempty(df) || ismissing(df.d[1])) && error("entsoe.actual_total_load is empty — cannot establish the realized-data horizon")
    return Date(df.d[1])
end

"Zone → number of distinct forecast hours in day_ahead_total_load_forecast in [t0, t1)."
function load_forecast_hours(t0::DateTime, t1::DateTime, zones::Vector{String})
    df = Euphemia.sql2df_with_retry("""
        SELECT area_map_code AS z,
               COUNT(DISTINCT date_trunc('hour', date_time_utc)) AS nh
        FROM entsoe.day_ahead_total_load_forecast
        WHERE date_time_utc >= (\$1::timestamp AT TIME ZONE 'UTC')
          AND date_time_utc < (\$2::timestamp AT TIME ZONE 'UTC')
          AND area_map_code = ANY(\$3)
          AND area_type_code IN ('BZN', 'BZN/CTA', 'BZN/CTY', 'BZN/CTA/CTY')
        GROUP BY 1
    """, [t0, t1, zones])
    return Dict{String,Int}(String(r.z) => Int(r.nh) for r in eachrow(df))
end

# The RES baseline looks back a week, not one day: on 2026-11-21 the Italian wind/solar was
# missing on the delivery day AND on the baseline day (2026-11-20, one hour of 24), so a
# one-day baseline did not require it and the day would have cleared Italy at ZERO wind/solar.
# A zone that stops publishing for good drops out after a week, as it used to after a day.
const RES_BASELINE_DAYS = 7

"""
    res_baseline_zones(latest_actual) -> Set{String}

Zones REQUIRED to have a wind/solar forecast for a candidate day: those with one (≥20 hours
of a market window) on any of the `RES_BASELINE_DAYS` realized market days ending at
`latest_actual`.
"""
function res_baseline_zones(latest_actual::Date)
    out = Set{String}()
    for d in (latest_actual - Day(RES_BASELINE_DAYS - 1)):Day(1):latest_actual
        union!(out, res_forecast_zones(athens_market_day_window(d)..., ZONES))
    end
    return out
end

"""
Set of zones whose day-ahead wind/solar forecast COVERS the window (≥20 of its
hours with non-null values, same bar as the load gate). Mere EXISTS is not
enough: on 2026-07-12 an early run saw a few DE_LU rows, passed the gate, and
froze a 07-13 forecast with most of Germany's solar missing — the model priced
a midday peak where reality had the solar valley (corr −0.50). Partial
publications must read as "not yet published".
"""
function res_forecast_zones(t0::DateTime, t1::DateTime, zones::Vector{String};
                            min_hours::Int=20)
    df = Euphemia.sql2df_with_retry("""
        SELECT area_map_code AS z,
               COUNT(DISTINCT date_trunc('hour', date_time_utc)) AS nh
        FROM entsoe.generation_forecasts_for_wind_and_solar
        WHERE date_time_utc >= (\$1::timestamp AT TIME ZONE 'UTC')
          AND date_time_utc < (\$2::timestamp AT TIME ZONE 'UTC')
          AND area_map_code = ANY(\$3)
          AND area_type_code IN ('BZN', 'BZN/CTA', 'BZN/CTY', 'BZN/CTA/CTY')
          AND day_ahead_generation_forecast_mw IS NOT NULL
        GROUP BY 1
    """, [t0, t1, zones])
    return Set{String}(String(r.z) for r in eachrow(df) if Int(r.nh) >= min_hours)
end

"Count of offered implicit-ATC rows touching the footprint in [t0, t1).
Counts Day-ahead rows only (falling back to any row when no Day-ahead exists in
the window, e.g. a fully-FBMC future): with the cv26 Day-ahead preference, a
window where only Intraday rows have landed would otherwise pass the gate and
freeze a slice cleared on fallback capacity hours before the DA rows arrive."
function atc_row_count(t0::DateTime, t1::DateTime, zones::Vector{String})
    df = Euphemia.sql2df_with_retry("""
        SELECT COUNT(*) FILTER (WHERE contract_type = 'Day-ahead') AS n_da,
               COUNT(*) AS n
        FROM entsoe.offered_transfer_capacities_implicit
        WHERE date_time_utc >= (\$1::timestamp AT TIME ZONE 'UTC')
          AND date_time_utc < (\$2::timestamp AT TIME ZONE 'UTC')
          AND (out_map_code = ANY(\$3) OR in_map_code = ANY(\$3))
    """, [t0, t1, zones])
    n_da = Int(df.n_da[1]); n_all = Int(df.n[1])
    # Day-ahead rows ONLY (bug sweep 2026-08-24): the old "fall back to any row
    # when no DA rows exist" returned the Intraday count in exactly the case the
    # gate exists to block — only Intraday rows landed so far — so the slice
    # froze on fallback capacity hours before the DA rows arrived.
    n_da == 0 && n_all > 0 &&
        @warn "ATC gate: $n_all implicit-ATC row(s) in window but NONE Day-ahead — not counting them"
    # JAO maxBEX rows (flow-based borders, published D-1 ~10:30 CET) count as
    # day-ahead capacity too — they are what the coupled clear now uses for
    # every Day-ahead-free border (Network.jao_maxbex).
    n_jao = 0
    if Euphemia.Network.jao_atc_enabled()
        n_jao = try
            Int(Euphemia.sql2df_with_retry("""
                SELECT COUNT(*) AS n FROM jao.max_exchanges
                WHERE date_time_utc >= (\$1::timestamp AT TIME ZONE 'UTC')
                  AND date_time_utc < (\$2::timestamp AT TIME ZONE 'UTC')
                """, [t0, t1]).n[1])
        catch
            0
        end
    end
    return n_da + n_jao
end

"""
    jao_day_coverage(day, w1) -> Dict(ccr => (hours_D, hours_Dm1))

Distinct JAO maxBEX hours per CCR in the delivery day's own UTC hours [D 00:00, w1) and, for the
CCR set, in the previous UTC day [D-1 00:00, D 00:00).
"""
function jao_day_coverage(day::Date, w1::DateTime)
    df = Euphemia.sql2df_with_retry("""
        SELECT ccr,
               COUNT(DISTINCT date_trunc('hour', date_time_utc)) FILTER (WHERE date_time_utc >= (\$1::timestamp AT TIME ZONE 'UTC')) AS h_d,
               COUNT(DISTINCT date_trunc('hour', date_time_utc)) FILTER (WHERE date_time_utc <  (\$1::timestamp AT TIME ZONE 'UTC')) AS h_prev
        FROM jao.max_exchanges
        WHERE date_time_utc >= ((\$1::timestamp - INTERVAL '1 day') AT TIME ZONE 'UTC')
          AND date_time_utc < (\$2::timestamp AT TIME ZONE 'UTC')
        GROUP BY ccr
        """, Any[DateTime(day), w1])
    return Dict{String,Tuple{Int,Int}}(String(r.ccr) => (Int(r.h_d), Int(r.h_prev)) for r in eachrow(df))
end

"""
    jao_day_ready(cov, own_hours; slack=2) -> (Bool, String)

Pure rule for EUPHEMIA_REQUIRE_JAO: every CCR that published the previous UTC day must cover at least
`own_hours - slack` of the delivery day's own UTC hours. Rows of the previous JAO business day never count.
"""
function jao_day_ready(cov::AbstractDict, own_hours::Integer; slack::Integer=2)
    ccrs = sort([c for (c, (_, hp)) in cov if hp > 0])
    isempty(ccrs) && return (false, "no JAO rows for the previous day either")
    need = max(1, own_hours - slack)
    short = [c for c in ccrs if first(cov[c]) < need]
    desc = join(("$c $(first(cov[c]))/$own_hours h" for c in ccrs), ", ")
    return (isempty(short), desc)
end

"""
    published_links(u, zones) -> Int

Directed in-footprint links with a PUBLISHED capacity for UTC day `u`, as the store holds them now (before the
network build adds any fallback): pairs with a Day-ahead implicit or explicit ATC row (both endpoints in
`zones`), plus the zone pairs JAO maxBEX covers (Network.jao_maxbex, hubs mapped, footprint-internal).
"""
function published_links(u::Date, zones::Vector{String})
    df = Euphemia.sql2df_with_retry("""
        SELECT DISTINCT out_map_code AS s, in_map_code AS d FROM entsoe.offered_transfer_capacities_implicit
        WHERE date_time_utc >= (\$1::timestamp AT TIME ZONE 'UTC') AND date_time_utc < (\$2::timestamp AT TIME ZONE 'UTC')
          AND contract_type = 'Day-ahead' AND capacity_mw IS NOT NULL
          AND out_map_code = ANY(\$3) AND in_map_code = ANY(\$3)
        UNION
        SELECT DISTINCT out_map_code AS s, in_map_code AS d FROM entsoe.offered_transfer_capacities_explicit
        WHERE date_time_utc >= (\$1::timestamp AT TIME ZONE 'UTC') AND date_time_utc < (\$2::timestamp AT TIME ZONE 'UTC')
          AND contract_type = 'Day-ahead' AND capacity_mw IS NOT NULL
          AND out_map_code = ANY(\$3) AND in_map_code = ANY(\$3)
        """, Any[DateTime(u), DateTime(u + Day(1)), zones])
    links = Set{Tuple{String,String}}((String(r.s), String(r.d)) for r in eachrow(df) if r.s != r.d)
    if Euphemia.Network.jao_atc_enabled()
        zs = Set(zones)
        for (a, b, _) in keys(Euphemia.Network.jao_maxbex(u))
            (a in zs && b in zs && a != b) && push!(links, (a, b))
        end
    end
    return length(links)
end

"""
    network_incomplete(links_d, links_prev, jao_ok) -> Bool

The NETWORK provisional rule (replay-1126 Q4): the delivery UTC day's network is incomplete at issue when
JAO is not ready for it (`jao_day_ready`, per CCR) or it has fewer published links than the UTC day before.
"""
network_incomplete(links_d::Integer, links_prev::Integer, jao_ok::Bool) = !jao_ok || links_d < links_prev

"""
    network_state(day, w1) -> Dict (the "network" provisional record, with "incomplete")

Published links of UTC `day` and UTC `day - 1`, and the JAO coverage of `day` (jao_day_coverage /
jao_day_ready, the REQUIRE_JAO rule), as the store holds them at issue.
"""
function network_state(day::Date, w1::DateTime)
    cov = try
        jao_day_coverage(day, w1)
    catch
        Dict{String,Tuple{Int,Int}}()
    end
    jao_ok, jao_desc = jao_day_ready(cov, Dates.value(w1 - DateTime(day)) ÷ 3_600_000)
    ld, lp = published_links(day, ZONES), published_links(day - Day(1), ZONES)
    return Dict{String,Any}("reason" => "network", "utc_day" => string(day),
                            "links" => ld, "links_prev_day" => lp, "jao_ready" => jao_ok, "jao" => jao_desc,
                            "incomplete" => network_incomplete(ld, lp, jao_ok))
end

"Input modes of the live provisional twins `<base>+…` of the (market_date, lead_days) slice."
function existing_provisional_modes(market_date::Date, lead_days::Int, base::String=INPUT_MODE)
    df = Euphemia.sql2df_with_retry("""
        SELECT DISTINCT input_mode AS m FROM simulations.forecast_prices
        WHERE market_date = \$1 AND lead_days = \$2 AND input_mode LIKE \$3 AND is_retro = false
    """, Any[market_date, lead_days, base * "+%"])
    return sort(String.(df.m))
end

"""
Zones already present in the (market_date, lead_days, input_mode) slice — at
ANY code_version (cv-agnostic no-clobber: a slice frozen under an earlier
code_version must never be rewritten by a later one).
"""
function existing_forecast_zones(market_date::Date, lead_days::Int,
                                 input_mode::String=INPUT_MODE)
    df = Euphemia.sql2df_with_retry("""
        SELECT DISTINCT bidding_zone AS z FROM simulations.forecast_prices
        WHERE market_date = \$1 AND lead_days = \$2 AND input_mode = \$3
    """, [market_date, lead_days, input_mode])
    return Set{String}(String.(df.z))
end

"Zones holding retro rows of campaign `reset_tag` at `cv` for the slice (alongside resume check)."
function existing_retro_zones(market_date::Date, lead_days::Int, input_mode::String,
                              reset_tag::String, cv::Int)
    df = Euphemia.sql2df_with_retry("""
        SELECT DISTINCT bidding_zone AS z FROM simulations.forecast_prices
        WHERE market_date = \$1 AND lead_days = \$2 AND input_mode = \$3
          AND is_retro = true AND reset_tag = \$4 AND code_version = \$5
    """, [market_date, lead_days, input_mode, reset_tag, cv])
    return Set{String}(String.(df.z))
end

"Whether a LIVE row exists for the slice at code_version `cv` (the unique key would collide)."
function live_slice_has_cv(market_date::Date, lead_days::Int, input_mode::String, cv::Int)
    df = Euphemia.sql2df_with_retry("""
        SELECT COUNT(*) AS n FROM simulations.forecast_prices
        WHERE market_date = \$1 AND lead_days = \$2 AND input_mode = \$3
          AND code_version = \$4 AND is_retro = false
    """, [market_date, lead_days, input_mode, cv])
    return Int(df.n[1]) > 0
end

"""
Write the books captured for ONE market day to v1/books/<market_date>.parquet
(zstd) and push.

An Athens market day is produced by clearing two UTC days (D-1 and D), so only
those two keys belong in the file. The accumulator is never emptied between
market days (UTC day D's book is reused from cache by market day D+1, so the
sink does not re-fire for it), which is why the filter lives here: flushing the
whole accumulator wrote every previously-cleared UTC day into each per-day
parquet, stamped with the WRONG market_date and growing quadratically over a
run.
"""
function flush_books!(books::Dict, market_date::Date)
    rows = NamedTuple[]
    wanted = (market_date - Day(1), market_date)
    for ((zone, day), tagged) in books
        day in wanted || continue
        for (o, tag, strat) in tagged
            push!(rows, (market_date=market_date, zone=zone, ts=o.date_time,
                         side=String(o.type), price=o.price, mw=o.quantity,
                         owner=tag, strategy=strat,
                         code_version=Euphemia.ENERGY_PRICES_CODE_VERSION))
        end
    end
    isempty(rows) && return nothing
    outdir = joinpath(dirname(@__DIR__), "data", "web", "v1", "books")
    mkpath(outdir)
    out = joinpath(outdir, "$(market_date).parquet")
    df = DataFrame(rows)
    db = DuckDB.DB()
    con = DBInterface.connect(db)
    DuckDB.register_data_frame(con, df, "books")
    DBInterface.execute(con,
        "COPY (SELECT * FROM books ORDER BY zone, ts, side, price) TO '$(out)' " *
        "(FORMAT parquet, COMPRESSION zstd)")
    DBInterface.close!(con)
    println("📚 books: wrote $(nrow(df)) orders -> $(out) ($(round(filesize(out)/1024, digits=0)) KB)")
    endpoint = get(ENV, "EXTRACT_S3_ENDPOINT", "")
    bucket = get(ENV, "EXTRACT_S3_BUCKET", "")
    if !isempty(endpoint) && !isempty(bucket)
        try
            run(`aws s3 cp --endpoint-url $(endpoint) $(out) s3://$(bucket)/books/$(market_date).parquet`)
            println("📚 books: pushed to s3://…/books/$(market_date).parquet")
        catch e
            @warn "books push failed (parquet kept locally)" error = sprint(showerror, e)
        end
    end
    empty!(books)
    return nothing
end

"""
Delete-then-insert exactly the (market_date, lead_days, input_mode) slice in
one transaction — the reference ('entsoe') and ex-ante ('weather') tracks
never overwrite each other. The DELETE is CV-AGNOSTIC (it clears the slice at
any code_version, so a rewrite can never leave a cross-version duplicate
pair); the INSERT stamps the current code_version as provenance.
`zone_hourly` is zone → (hour::DateTime → price), already
stitched and completeness-checked per zone (every zone here has exactly the
expected market-day hours). The realized guard is re-checked immediately
before the write (the horizon may have advanced during a long solve), and the
HOUR-LEVEL guard refuses any row at or before `prediction_made`.

PROVISIONAL (live only; see `PROVISIONAL_REASONS`): under the results DuckDB (the production
path: fill → run → transfer) every live write deletes the (market_date, lead) slice's
provisional twins (`<base>+…`, any code_version) — a later provisional write replaces the
earlier one WHOLE, a plain write supersedes it. A provisional `input_mode` needs its
`provisional` records (each with a "reason" among the mode's suffixes), kept in the transfer
op as provenance. The legacy direct-Postgres branch refuses provisional slices.
"""
function write_forecast!(market_date::Date, lead_days::Int, prediction_made::DateTime,
                         zone_hourly::Dict{String,Dict{DateTime,Float64}},
                         input_mode::String=INPUT_MODE;
                         is_retro::Bool=false,
                         reset_tag::Union{Nothing,String}=nothing,
                         retro_of_utc::Union{Nothing,DateTime}=nothing,
                         alongside::Bool=false,
                         provisional::Vector{Dict{String,Any}}=Dict{String,Any}[])
    base, reasons = split_mode(input_mode)
    if !isempty(reasons)
        is_retro && throw(ArgumentError("a provisional '$input_mode' slice is live only"))
        all(in(PROVISIONAL_REASONS), reasons) ||
            throw(ArgumentError("'$input_mode': unknown provisional reason (known: $(join(PROVISIONAL_REASONS, ", ")))"))
        Set(String(r["reason"]) for r in provisional) == Set(reasons) ||
            throw(ArgumentError("a provisional '$input_mode' slice needs records for exactly its reasons $(reasons)"))
    end
    # ALONGSIDE (#431 R1): a retro campaign ADDED next to the live record under its
    # own code_version + reset_tag. Hard guards: retro only, a tag is required, and
    # supersede is impossible (retro_write_plan throws if both are requested).
    # A campaign tag (ALONGSIDE_RESET_TAGS / EUPHEMIA_RETRO_ALONGSIDE) FORCES this mode
    # here in the writer, whatever the caller passes — `alongside=false` cannot
    # reopen the supersede path for it (#449 review).
    alongside = alongside || (is_retro && retro_alongside(reset_tag))
    if alongside
        is_retro || throw(ArgumentError("alongside write needs is_retro=true"))
        (reset_tag === nothing || isempty(strip(reset_tag))) &&
            throw(ArgumentError("alongside write needs a reset_tag"))
    end
    # LIVE mode keeps both purity guards ABSOLUTE. RETRO mode reconstructs
    # already-realized past days ON PURPOSE (the labeling contract replaces the
    # guards): the honesty comes from `is_retro`/`reset_tag`/`retro_of_utc` +
    # the no-clobber-LIVE rule below, not from the future-hour assertion.
    if !is_retro
        latest_actual = latest_actual_load_date()
        assert_unrealized(market_date, latest_actual)   # HARD GUARD (day level)
        for (_, hourly) in zone_hourly                  # HARD GUARD (hour level)
            assert_hours_unrealized(keys(hourly), prediction_made)
        end
    end

    # Explicit UTC offsets so timestamptz values are unambiguous regardless of
    # the session timezone.
    tstz(dt::DateTime) = Dates.format(dt, "yyyy-mm-dd HH:MM:SS") * "+00"

    # Retro write mode (EUPHEMIA_RETRO_SUPERSEDE): default OFF ⇒ the additive
    # no-clobber contract (#280) is exactly as merged. Set ⇒ a retro slice that
    # collides with a genuine LIVE vintage BACKS the live rows up verbatim to
    # simulations.forecast_prices_pre_reset (superseded_at_utc) and then REPLACES
    # them — the backup table is the honesty mechanism ("what we said then" kept
    # for audit; the live series now carries the reset). Read at call time.
    supersede = lowercase(get(ENV, "EUPHEMIA_RETRO_SUPERSEDE", "")) in ("1", "true", "yes", "on")
    # fill → run → transfer (owner rule 2026-11-23): under the DuckDB backend the slice goes to the run-local
    # results DuckDB with the same plan, and bin/transfer_run_results.jl replays it against Postgres.
    Euphemia.results_to_duckdb() &&
        return write_forecast_duckdb!(market_date, lead_days, prediction_made, zone_hourly, input_mode;
                                      is_retro=is_retro, reset_tag=reset_tag, retro_of_utc=retro_of_utc,
                                      alongside=alongside, supersede=supersede, provisional=provisional)
    # Legacy direct-Postgres writer (owner rule: DuckDB sits between Postgres and Julia): it knows nothing of
    # provisional slices — their replacement lives only in the results DuckDB + transfer path, which production uses.
    isempty(reasons) || error("provisional slice '$input_mode': provisional slices are written only through the " *
                              "run-local results DuckDB + transfer (EUPHEMIA_RESULTS_DB), never directly to Postgres")
    n_inserted = 0
    Euphemia.withdb() do cnx
        # The write path (:insert / :refuse / :supersede) is decided by the pure
        # retro_write_plan on the live-row presence read INSIDE the transaction,
        # so a concurrent live write cannot race it.
        LibPQ.execute(cnx, "BEGIN")
        try
            n_live = 0
            if is_retro
                n_live = Int((LibPQ.execute(cnx, """
                    SELECT COUNT(*) AS n FROM simulations.forecast_prices
                    WHERE market_date = \$1 AND lead_days = \$2 AND input_mode = \$3
                      AND is_retro = false
                """, [market_date, lead_days, input_mode]) |> DataFrame).n[1])
            end
            n_live_same_cv = 0
            if alongside
                n_live_same_cv = Int((LibPQ.execute(cnx, """
                    SELECT COUNT(*) AS n FROM simulations.forecast_prices
                    WHERE market_date = \$1 AND lead_days = \$2 AND input_mode = \$3
                      AND code_version = \$4 AND is_retro = false
                """, [market_date, lead_days, input_mode, CV]) |> DataFrame).n[1])
            end
            plan = retro_write_plan(is_retro=is_retro, supersede=supersede,
                                    has_live=(n_live > 0), alongside=alongside,
                                    has_live_same_cv=(n_live_same_cv > 0))
            if plan == :refuse_same_cv
                LibPQ.execute(cnx, "ROLLBACK")
                println("  ⏭️  retro SKIP $market_date lead=$lead_days mode=$input_mode: a LIVE cv$CV " *
                        "slice exists — it is the real record; the $reset_tag reconstruction is not written")
                return
            elseif plan == :alongside
                # Clear ONLY this campaign's prior rows for the slice (idempotent rerun):
                # is_retro AND reset_tag AND code_version — a live row cannot match.
                LibPQ.execute(cnx, """
                    DELETE FROM simulations.forecast_prices
                    WHERE market_date = \$1 AND lead_days = \$2 AND input_mode = \$3
                      AND is_retro = true AND reset_tag = \$4 AND code_version = \$5
                """, [market_date, lead_days, input_mode, reset_tag, CV])
            elseif plan == :refuse
                LibPQ.execute(cnx, "ROLLBACK")
                println("  ⏭️  retro SKIP $market_date lead=$lead_days mode=$input_mode: " *
                        "a LIVE vintage already exists — additive fill refuses to clobber it " *
                        "(EUPHEMIA_RETRO_SUPERSEDE=1 to replace it)")
                return
            elseif plan == :supersede
                # 1. Back up the live rows verbatim (+ superseded_at_utc default).
                backup_res = LibPQ.execute(cnx, """
                    INSERT INTO simulations.forecast_prices_pre_reset
                    (market_date, date_time_utc, bidding_zone, price_eur_mwh,
                     prediction_made_utc, lead_days, clearing_mode, code_version,
                     input_mode, is_retro, reset_tag, retro_of_utc, resolution_code)
                    SELECT market_date, date_time_utc, bidding_zone, price_eur_mwh,
                     prediction_made_utc, lead_days, clearing_mode, code_version,
                     input_mode, is_retro, reset_tag, retro_of_utc, resolution_code
                    FROM simulations.forecast_prices
                    WHERE market_date = \$1 AND lead_days = \$2 AND input_mode = \$3
                      AND is_retro = false
                """, [market_date, lead_days, input_mode])
                n_backed = LibPQ.num_affected_rows(backup_res)
                # Verify the backup captured EXACTLY the live rows before deleting.
                n_backed == n_live ||
                    error("retro SUPERSEDE backup mismatch for $market_date lead=$lead_days " *
                          "mode=$input_mode: backed up $n_backed but $n_live live rows exist — aborting")
                # 2. Delete BOTH the live and any prior retro rows for the slice.
                LibPQ.execute(cnx, """
                    DELETE FROM simulations.forecast_prices
                    WHERE market_date = \$1 AND lead_days = \$2 AND input_mode = \$3
                """, [market_date, lead_days, input_mode])
                println("  ♻️  retro SUPERSEDE $market_date lead=$lead_days mode=$input_mode: " *
                        "backed up $n_backed live row(s) → forecast_prices_pre_reset, replacing")
            elseif is_retro
                # :insert (no live conflict) — clear only prior RETRO rows.
                LibPQ.execute(cnx, """
                    DELETE FROM simulations.forecast_prices
                    WHERE market_date = \$1 AND lead_days = \$2 AND input_mode = \$3
                      AND is_retro = true
                """, [market_date, lead_days, input_mode])
            else
                # :insert (LIVE write) — cv-agnostic clear of the live slice,
                # scoped to the zones being written so a partial-slice top-up
                # never destroys the frozen zones' vintage.
                LibPQ.execute(cnx, """
                    DELETE FROM simulations.forecast_prices
                    WHERE market_date = \$1 AND lead_days = \$2 AND input_mode = \$3
                      AND is_retro = false AND bidding_zone = ANY(\$4)
                """, [market_date, lead_days, input_mode, collect(keys(zone_hourly))])
            end
            # One multi-row INSERT per zone (96 slots at quarter resolution: one statement, not 96).
            for (zone, hourly) in zone_hourly
                res = Euphemia.forecast_resolution_code(keys(hourly))   # per zone, from the slot spacing
                slots = sort!(collect(hourly); by=first)
                isempty(slots) && continue
                tuples = String[]
                params = Any[]
                for (i, (h, price)) in enumerate(slots)
                    b = 13 * (i - 1)
                    push!(tuples, "(" * join(("\$$(b + j)" for j in 1:13), ", ") * ")")
                    append!(params, Any[market_date, tstz(h), zone, price,
                                        tstz(prediction_made), lead_days, CLEARING_MODE, CV,
                                        input_mode, is_retro,
                                        reset_tag === nothing ? missing : reset_tag,
                                        retro_of_utc === nothing ? missing : tstz(retro_of_utc), res])
                end
                LibPQ.execute(cnx, """
                    INSERT INTO simulations.forecast_prices
                    (market_date, date_time_utc, bidding_zone, price_eur_mwh,
                     prediction_made_utc, lead_days, clearing_mode, code_version,
                     input_mode, is_retro, reset_tag, retro_of_utc, resolution_code)
                    VALUES """ * join(tuples, ",\n"), params)
                n_inserted += length(slots)
            end
            LibPQ.execute(cnx, "COMMIT")
        catch e
            LibPQ.execute(cnx, "ROLLBACK")
            rethrow(e)
        end
    end
    return n_inserted
end

"""
    write_forecast_duckdb!(market_date, lead_days, prediction_made, zone_hourly, input_mode; ...) -> Int

`write_forecast!` under the DuckDB backend: the same write plan (`retro_write_plan` on the live-row presence
of the slice), applied to the run-local results DuckDB in one transaction, plus one `forecast_slice` transfer
op carrying the slice keys and flags. The rows written carry that op's id; bin/transfer_run_results.jl
replays the op against Postgres, re-deciding the plan there and refusing it if Postgres disagrees.
"""
function write_forecast_duckdb!(market_date::Date, lead_days::Int, prediction_made::DateTime,
                                zone_hourly::Dict{String,Dict{DateTime,Float64}}, input_mode::String;
                                is_retro::Bool, reset_tag, retro_of_utc, alongside::Bool, supersede::Bool,
                                provisional::Vector{Dict{String,Any}}=Dict{String,Any}[])
    R = "results_db.simulations"
    base = first(split_mode(input_mode))
    zones = sort!(collect(keys(zone_hourly)))
    slice = "market_date = \$1 AND lead_days = \$2 AND input_mode = \$3"
    key = Any[market_date, lead_days, input_mode]
    return Euphemia.results_transaction() do
        cnt(where, args) = Int(Euphemia._results_exec(
            "SELECT COUNT(*) AS n FROM $R.forecast_prices WHERE $slice AND $where", vcat(key, args)).n[1])
        n_live = is_retro ? cnt("is_retro = false", Any[]) : 0
        n_live_same_cv = alongside ? cnt("code_version = \$4 AND is_retro = false", Any[CV]) : 0
        plan = retro_write_plan(is_retro=is_retro, supersede=supersede, has_live=(n_live > 0),
                                alongside=alongside, has_live_same_cv=(n_live_same_cv > 0))
        if plan in (:refuse, :refuse_same_cv)
            println("  ⏭️  retro SKIP $market_date lead=$lead_days mode=$input_mode: plan $plan " *
                    "(a LIVE vintage exists; nothing written)")
            return 0
        end
        # the provisional twins this live write drops (as the results DB holds them: the fill's seed + this run)
        replaces = is_retro ? String[] : sort(String.(Euphemia._results_exec(
            "SELECT DISTINCT input_mode AS m FROM $R.forecast_prices WHERE market_date = \$1 AND lead_days = \$2 " *
            "AND input_mode LIKE \$3 AND is_retro = false", Any[market_date, lead_days, base * "+%"]).m))
        op = Euphemia.log_transfer_op!("forecast_slice", Dict(
            "market_date" => string(market_date), "lead_days" => lead_days, "input_mode" => input_mode,
            "zones" => zones, "is_retro" => is_retro, "reset_tag" => reset_tag,
            "retro_of_utc" => retro_of_utc === nothing ? nothing : string(retro_of_utc),
            "prediction_made_utc" => string(prediction_made), "alongside" => alongside,
            "supersede" => supersede, "plan" => string(plan), "n_live" => n_live,
            "code_version" => CV, "clearing_mode" => CLEARING_MODE,
            # provisional slices (live): every live write drops the slice's provisional twins `<base>+…`
            "drop_provisional_of" => is_retro ? nothing : base,
            "replaces" => replaces,   # read by bin/forecast_presence.jl (lead1.replaced → the postsim re-emission)
            "provisional" => provisional))
        x(sql, args=Any[]) = Euphemia._results_exec(sql, vcat(key, args))
        if plan == :alongside
            x("DELETE FROM $R.forecast_prices WHERE $slice AND is_retro = true AND reset_tag = \$4 " *
              "AND code_version = \$5", Any[reset_tag, CV])
        elseif plan == :supersede
            cols = "market_date, date_time_utc, bidding_zone, price_eur_mwh, prediction_made_utc, lead_days, " *
                   "clearing_mode, code_version, input_mode, is_retro, reset_tag, retro_of_utc, resolution_code"
            x("INSERT INTO $R.forecast_prices_pre_reset ($cols, superseded_at_utc, transfer_op_id) " *
              "SELECT $cols, now()::TIMESTAMP, \$4 FROM $R.forecast_prices WHERE $slice AND is_retro = false",
              Any[op])
            x("DELETE FROM $R.forecast_prices WHERE $slice")
        elseif is_retro
            x("DELETE FROM $R.forecast_prices WHERE $slice AND is_retro = true")
        else
            x("DELETE FROM $R.forecast_prices WHERE $slice AND is_retro = false " *
              "AND bidding_zone IN (SELECT unnest(\$4))", Any[zones])
            Euphemia._results_exec("DELETE FROM $R.forecast_prices WHERE market_date = \$1 AND lead_days = \$2 " *
                                   "AND input_mode LIKE \$3 AND is_retro = false",
                                   Any[market_date, lead_days, base * "+%"])
        end
        rows = DataFrame(market_date=Date[], date_time_utc=DateTime[], bidding_zone=String[],
                         price_eur_mwh=Float64[], prediction_made_utc=DateTime[], lead_days=Int[],
                         clearing_mode=String[], code_version=Int[], input_mode=String[], is_retro=Bool[],
                         reset_tag=Union{Missing,String}[], retro_of_utc=Union{Missing,DateTime}[],
                         resolution_code=String[], transfer_op_id=Int64[])
        for zone in zones
            res = Euphemia.forecast_resolution_code(keys(zone_hourly[zone]))   # per zone, as write_forecast!
            for (h, price) in sort!(collect(zone_hourly[zone]); by=first)
                push!(rows, (market_date, h, zone, price, prediction_made, lead_days, CLEARING_MODE, CV,
                             input_mode, is_retro, something(reset_tag, missing),
                             retro_of_utc === nothing ? missing : retro_of_utc, res, op))
            end
        end
        Euphemia._results_insert_df(rows, "transfer_forecast_rows")   # what the transfer replays for this op
        Euphemia._results_insert_df(rows, "forecast_prices")          # what later steps of the job read back
    end
end

"""
Per-zone hourly weather-RES predictions (MW) covering UTC days
`first_utc_day`..`last_utc_day` (the ex-ante track's wind+solar inputs).
Fetches are grouped by admissible vintage (`vintage_groups` over the candidate
market days): on the normal D-1 morning run that is ONE span fetch per zone
exactly as before; a late/catch-up run splits so each market day's inputs come
from the run issued on ITS D-1 (previous-runs API), never a fresher one.
Zones without a model in the pack predict 0 for all hours (warned).
"""
function build_weather_predictions(first_utc_day::Date, last_utc_day::Date,
                                   candidates::AbstractSet{Date};
                                   asof::Date=Date(now(UTC)),
                                   fixed_lag::Union{Nothing,Int}=nothing,
                                   solar_out::Union{Nothing,Dict{String,Dict{DateTime,Float64}}}=nothing,
                                   zones::Vector{String}=ZONES)
    pack = load_res_models()
    groups = vintage_groups(first_utc_day, last_utc_day, candidates; asof, fixed_lag)
    preds = Dict{String,Dict{DateTime,Float64}}()
    for zone in zones
        zm = get(pack["zones"], zone, nothing)
        if zm === nothing
            println("  ⚠️ $zone: no RES model in pack — weather RES predicted 0")
            preds[zone] = Dict{DateTime,Float64}()
            continue
        end
        cells = [(Float64(c[1]), Float64(c[2])) for c in zm["cells"]]
        zp = Dict{DateTime,Float64}()
        for (gdates, lag) in groups
            OPENMETEO_ZONE_THROTTLE_S > 0 && sleep(OPENMETEO_ZONE_THROTTLE_S)  # spread calls → avoid 429
            weather = fetch_weather(cells, gdates; vintage_lag=lag)
            ghours = collect(DateTime(first(gdates)):Hour(1):DateTime(last(gdates)) + Hour(23))
            merge!(zp, predict_res(pack, zone, ghours, weather))
            solar_out === nothing ||
                merge!(get!(solar_out, zone, Dict{DateTime,Float64}()),
                       predict_res(pack, zone, ghours, weather; component=:solar))
        end
        nspan = 24 * (Dates.value(last_utc_day - first_utc_day) + 1)
        0 < length(zp) < nspan &&
            println("  ⚠️ $zone: weather RES covers $(length(zp))/$(nspan) span hours " *
                    "(previous-runs nulls / weather gaps) — short market days go ineligible")
        preds[zone] = zp
    end
    return preds
end

"""
Per-zone `ZoneScenario` dict for the weather track: OVERRIDE whatever ENTSO-E
RES exists to the weather-RES prediction for its hour (`renewable_modifier` —
sub-hourly slots use the hour's predicted MW as the LEVEL, no division). This
is the SAME hook the entsoe track's real RES forecast flows through implicitly
(it is simply never modified there), so the weather prediction now propagates
everywhere RES is supposed to: the merit-order RES supply order (Stage 6 of
book_build.jl, tagged "RES" — no separate "EXTRA" provenance any more), net
demand, the scarcity margin and the peak-hour shape term (Stage 3). Previously
RES was ZEROED via `renewable_modifier -> 0` and re-injected as a separate
`extra_orders` price-taker supply block — that bypassed net demand/scarcity/
peak-shape entirely, so a zone's day-shape was computed off gross LOAD alone,
blind to its own predicted solar/wind. Fixed 2026-08 — see
docs/experiments/weather-track-hook-fix.md for the diagnosis and the
zone-day A/B (PL was the worst-hit: forecast sd collapsed to ~0.1 €/MWh).

`renewable_modifier` only RESHAPES existing `renewable_by_time` entries (it
cannot add an hour that has no key at all), so `res_fill` — the RES twin of
`load_fill` below, built the same way over the SAME `preds` dict — guarantees
every UTC hour has an entry for the modifier to override, even where ENTSO-E
published nothing for that zone/hour. This mirrors the LOAD side exactly:
`load_preds` (zone → hour → MW) OVERRIDES every load timeslot via
`load_modifier` (sub-hourly slots use the hour's MW as the LEVEL) with
`load_fill` covering hours the TSO did not publish. Together every hour of
every zone is model-sourced RES + load, so the vintage's composition never
depends on which TSOs happened to publish before the run. Eligibility
(model_covered_for_day / res_covered_for_day) guarantees full coverage on
eligible days; the `mw` fallback in both modifiers is therefore unreachable
there and kept only as a safe identity.
"""
function weather_scenario(preds::Dict{String,Dict{DateTime,Float64}},
                          load_preds::Dict{String,Dict{DateTime,Float64}};
                          solar_preds::Dict{String,Dict{DateTime,Float64}}=Dict{String,Dict{DateTime,Float64}}())
    scenario = Dict{String,Euphemia.ZoneScenario}()
    load_fill_fn = make_load_fill_fn(load_preds)
    res_fill_fn = isempty(solar_preds) ? make_res_fill_fn(preds) :
                  make_typed_res_fill_fn(preds, solar_preds)
    for zone in ZONES
        zone_pred = get(preds, zone, Dict{DateTime,Float64}())
        zone_load = get(load_preds, zone, Dict{DateTime,Float64}())
        rmod = (ts, mw) -> begin
            dt = DateTime(ts, dateformat"yyyymmdd-HHMM")
            get(zone_pred, trunc(dt, Hour), mw)
        end
        lmod = (ts, mw) -> begin
            dt = DateTime(ts, dateformat"yyyymmdd-HHMM")
            get(zone_load, trunc(dt, Hour), mw)
        end
        # RES and load are both fully weather/model-sourced (override + fill),
        # so the entsoe-track eligibility-gap fill semantics (merge, never
        # replace a published TSO hour) never matter here — the modifier
        # overrides every hour regardless of provenance.
        scenario[zone] = Euphemia.ZoneScenario(load_modifier=lmod,
                                               renewable_modifier=rmod,
                                               load_fill=load_fill_fn,
                                               res_fill=res_fill_fn)
    end
    return scenario
end

"""
Zones whose model-load prediction (`load_preds`) covers EVERY expected hour of
`day`'s Athens market window — the weather track's load-eligibility set (the
TSO-load gate is replaced by model coverage there).
"""
function model_covered_for_day(day::Date,
                               load_preds::Dict{String,Dict{DateTime,Float64}})
    expected = expected_market_day_hours(day)
    return Set(z for (z, zp) in load_preds if all(h -> haskey(zp, h), expected))
end

"""
Zones whose weather-RES prediction covers EVERY expected hour of `day`'s Athens
market window — the RES twin of `model_covered_for_day`.

Without this gate the weather track applied the "partial publications must read
as not-yet-published" rule (see `res_forecast_zones`) to the TSO's RES but NOT
to its own: `weather_scenario` zeroes the ENTSO-E renewable forecast and injects
`get(zone_pred, hour, 0.0)`, so an hour the model could not predict — a zone
absent from the RES pack, an open-meteo gap, a short fetch — silently clears
with ZERO wind+solar. That is the 2026-07-12 failure mode (a day frozen with
most of Germany's solar missing, corr −0.50) reintroduced from the model side,
and forecast vintages are immutable, so it can never be corrected afterwards.
"""
function res_covered_for_day(day::Date,
                             res_preds::Dict{String,Dict{DateTime,Float64}})
    expected = expected_market_day_hours(day)
    return Set(z for (z, zp) in res_preds if all(h -> haskey(zp, h), expected))
end

# ---------------------------------------------------------------------------
# Model load (bin/weather_load.jl) — the WEATHER track's load input for every
# zone. The `load_fill` book hook (src/merit_order/book_build.jl) merges it into
# the slots the TSO did not publish and `load_modifier` overrides the rest.
# ---------------------------------------------------------------------------

"""
Predict hourly load (MW) for each `zones_to_fill` zone over UTC days
`first_utc`..`last_utc`, using the load-model `pack` and open-meteo forecast
weather (each vintage group's fetch reaches 2 days further back for the
trailing-48h feature, at the group's own lag — vintage-coherent inputs).
Fetches group by admissible vintage over the candidate market days (see
`vintage_groups`; one span fetch on the normal run). Returns
`zone => (hour::DateTime → MW)`; a zone is omitted if it has no pack entry or no
weather could be fetched (the caller then keeps that zone's day INELIGIBLE —
never a silent flat/persistence fallback).
"""
function build_load_fills(pack, zones_to_fill::Vector{String},
                          first_utc::Date, last_utc::Date,
                          candidates::AbstractSet{Date};
                          asof::Date=Date(now(UTC)),
                          fixed_lag::Union{Nothing,Int}=nothing)
    fill_pred = Dict{String,Dict{DateTime,Float64}}()
    isempty(zones_to_fill) && return fill_pred
    groups = vintage_groups(first_utc, last_utc, candidates; asof, fixed_lag)
    for zone in zones_to_fill
        zm = get(pack["zones"], zone, nothing)
        if zm === nothing
            println("  ⚠️ load-fill: $zone has no model in the pack — cannot fill (day stays ineligible)")
            continue
        end
        cells = [(Float64(c[1]), Float64(c[2])) for c in zm["cities"]]
        pred = Dict{DateTime,Float64}()
        ok = true
        for (gdates, lag) in groups
            OPENMETEO_ZONE_THROTTLE_S > 0 && sleep(OPENMETEO_ZONE_THROTTLE_S)  # spread calls → avoid 429
            weather = try
                fetch_load_weather(cells, collect((first(gdates) - Day(2)):Day(1):last(gdates));
                                   vintage_lag=lag)
            catch e
                e isa InterruptException && rethrow()
                println("  ⚠️ load-fill: $zone weather fetch failed ($(sprint(showerror, e))) — cannot fill")
                ok = false
                break
            end
            ghours = collect(DateTime(first(gdates)):Hour(1):DateTime(last(gdates)) + Hour(23))
            merge!(pred, predict_load(pack, zone, ghours, weather))
        end
        ok || continue
        if isempty(pred)
            println("  ⚠️ load-fill: $zone produced no hours (weather gaps) — cannot fill")
            continue
        end
        nspan = 24 * (Dates.value(last_utc - first_utc) + 1)
        length(pred) < nspan &&
            println("  ⚠️ load-fill: $zone covers $(length(pred))/$(nspan) span hours " *
                    "(weather gaps) — short market days stay ineligible")
        fill_pred[zone] = pred
        println("  🩹 load-fill: $zone model load ready ($(length(pred))h over " *
                "$(first_utc)..$(last_utc))")
    end
    return fill_pred
end

"""
Book hook `load_fill(zone, utc_day) -> Union{Nothing,Dict{String,Float64}}` over a
precomputed `fill_pred` (zone → hour → MW). Returns the UTC day's timeslot→MW
slice for a predicted zone, or `nothing` (no fill) for any other zone/day. Stable
and order-independent, so the shared UTC-day clear cache is never contaminated.
"""
function make_load_fill_fn(fill_pred::Dict{String,Dict{DateTime,Float64}})
    isempty(fill_pred) && return nothing
    return (zone, day) -> begin
        zp = get(fill_pred, String(zone), nothing)
        zp === nothing && return nothing
        slots = Dict{String,Float64}()
        for t in DateTime(day):Hour(1):(DateTime(day) + Hour(23))
            mw = get(zp, t, nothing)
            mw === nothing && continue
            slots[Dates.format(t, "yyyymmdd-HHMM")] = mw
        end
        isempty(slots) ? nothing : slots
    end
end

"Book hook `res_fill(zone, utc_day)` over a precomputed `res_pred`. Twin of `make_load_fill_fn`."
make_res_fill_fn(res_pred::Dict{String,Dict{DateTime,Float64}}) = make_load_fill_fn(res_pred)

"""
Weather-track RES fill that keeps the SOLAR component typed: per hour one
`(ts, solar, "Solar")` row and one `(ts, total − solar, "WeatherFill")` row.
The quantity is unchanged (rows sum into renewable_by_time and the
renewable_modifier overrides the total anyway); what changes is that the cv31
solar-regime gate — which reads "Solar" rows — sees the issued weather solar
instead of nothing (TSO 14.1.D solar for D publishes after the morning run).
A zone/hour without a solar component falls back to a single untyped row.
"""
function make_typed_res_fill_fn(res_pred::Dict{String,Dict{DateTime,Float64}},
                                solar_pred::Dict{String,Dict{DateTime,Float64}})
    isempty(res_pred) && return nothing
    return (zone, day) -> begin
        zp = get(res_pred, String(zone), nothing)
        zp === nothing && return nothing
        zs = get(solar_pred, String(zone), Dict{DateTime,Float64}())
        rows = Tuple{String,Float64,String}[]
        for t in DateTime(day):Hour(1):(DateTime(day) + Hour(23))
            mw = get(zp, t, nothing)
            mw === nothing && continue
            ts = Dates.format(t, "yyyymmdd-HHMM")
            s = get(zs, t, nothing)
            if s === nothing
                push!(rows, (ts, mw, "WeatherFill"))
            else
                s = clamp(s, 0.0, max(mw, 0.0))
                push!(rows, (ts, s, "Solar"))
                push!(rows, (ts, mw - s, "WeatherFill"))
            end
        end
        isempty(rows) ? nothing : rows
    end
end

# ---------------------------------------------------------------------------
# MODEL FILL (entsoe track, lead-1 day) — see the header. A short zone's missing D-1
# feed takes the weather track's own model prediction (the same builders and ML overlay
# as the weather track) on each UTC day of the window where the feed is not complete,
# merged by the book's load_fill/res_fill hooks into the slots the TSO did not publish.
# ---------------------------------------------------------------------------

"""
    overlay_ml_inputs!(res_preds, solar_preds, load_preds, zones, first_utc, last_utc, candidates;
                       asof, res_zones=zones, load_zones=zones)

OVERLAY the per-zone-winner LightGBM predictions (bin/ml_inputs.jl) onto the ML pilot zones
among `zones`, replacing their linear-pack RES (`res_zones`) and load (`load_zones`). Same D-1
vintage discipline as the packs (build_ml_inputs uses vintage_groups + `asof`); cap95 / AR lags
read the store ex-ante. A pilot-zone ML failure leaves that zone on the pack (only what was
produced is overwritten), so coverage guards downstream are unchanged. Used by the weather
track (all zones) and the entsoe track's model fill (the short zones).
"""
function overlay_ml_inputs!(res_preds::Dict{String,Dict{DateTime,Float64}},
                            solar_preds::Dict{String,Dict{DateTime,Float64}},
                            load_preds::Dict{String,Dict{DateTime,Float64}},
                            zones::Vector{String}, first_utc::Date, last_utc::Date,
                            candidates::AbstractSet{Date}; asof::Date,
                            res_zones=zones, load_zones=zones)
    pilots = [z for z in ml_pilot_zones() if z in zones]
    (ML_INPUTS_ON && !isempty(pilots)) || return nothing
    println("ML inputs: overlaying LightGBM predictions for $(join(pilots, ",")) " *
            "(EUPHEMIA_ML_INPUTS on)")
    tml = time()
    try
        ml_solar = Dict{String,Dict{DateTime,Float64}}()
        ml_res, ml_load = build_ml_inputs(pilots, first_utc, last_utc, candidates;
                                          asof, solar_out=ml_solar)
        for (z, zp) in ml_res
            z in res_zones || continue
            res_preds[z] = zp
            solar_preds[z] = get(ml_solar, z, Dict{DateTime,Float64}())
        end
        for (z, zp) in ml_load
            z in load_zones && (load_preds[z] = zp)
        end
        println("ML inputs ready in $(round(time() - tml, digits=1))s")
    catch e
        Euphemia._rethrow_fill_guard(e)   # a fill miss fails the job (not "packs kept")
        # A newly-wired overlay must never regress a day the packs could
        # serve: on any ML failure keep the pack predictions already built
        # (a coverage gap then makes the pilot INELIGIBLE the same
        # way a pack gap would — no silent zero-RES/zero-load).
        @warn "ML inputs overlay failed — falling back to the linear packs for pilots" exception=(e, catch_backtrace())
    end
    return nothing
end

"(table, value column) of a D-1 feed: \"load\" or \"wind/solar\"."
feed_sql(feed::AbstractString) =
    feed == "load" ? ("entsoe.day_ahead_total_load_forecast", "total_load_mw") :
    feed == "wind/solar" ? ("entsoe.generation_forecasts_for_wind_and_solar", "day_ahead_generation_forecast_mw") :
    throw(ArgumentError("unknown feed '$feed'"))

"""
    feed_complete_days(feed, zones, first_day, last_day) -> Dict{String,Set{Date}}

Per zone, the UTC days in `first_day..last_day` on which `feed` has a published value
in all 24 hours — the days a model fill leaves alone.
"""
function feed_complete_days(feed::AbstractString, zones::Vector{String}, first_day::Date, last_day::Date)
    tbl, col = feed_sql(feed)
    df = Euphemia.sql2df_with_retry("""
        SELECT DISTINCT area_map_code AS z, date_trunc('hour', date_time_utc) AS h
        FROM $tbl
        WHERE date_time_utc >= (\$1::timestamp AT TIME ZONE 'UTC')
          AND date_time_utc < (\$2::timestamp AT TIME ZONE 'UTC')
          AND area_map_code = ANY(\$3)
          AND area_type_code IN ('BZN', 'BZN/CTA', 'BZN/CTY', 'BZN/CTA/CTY')
          AND $col IS NOT NULL
    """, [DateTime(first_day), DateTime(last_day + Day(1)), zones])
    hours = Dict{Tuple{String,Date},Int}()
    for r in eachrow(df)
        k = (String(r.z), Date(DateTime(r.h)))
        hours[k] = get(hours, k, 0) + 1
    end
    out = Dict{String,Set{Date}}(z => Set{Date}() for z in zones)
    for ((z, d), n) in hours
        n >= 24 && push!(out[z], d)
    end
    return out
end

"""
    model_fill_select(day, short, complete, preds) -> (fills, unfilled)

Pure. `short`: the (zone, feed) pairs short on market day `day`'s window; `complete`: feed → zone →
complete UTC days; `preds`: feed → zone → UTC hour → MW (the model predictions). Each short pair is
filled on each UTC day of the window (`day − 1`, `day`) that is not itself complete, when the model
predicts all 24 hours of it. `fills`: `(zone, feed, utc_day)` per filled UTC day; `unfilled`: the
pairs with such a day the model does not cover (the day stays ineligible).
"""
function model_fill_select(day::Date, short::Vector{Tuple{String,String}},
                           complete::Dict{String,Dict{String,Set{Date}}},
                           preds::Dict{String,Dict{String,Dict{DateTime,Float64}}})
    fills = NamedTuple{(:zone, :feed, :utc_day),Tuple{String,String,Date}}[]
    unfilled = Tuple{String,String}[]
    for (zone, feed) in short
        comp = get(get(complete, feed, Dict{String,Set{Date}}()), zone, Set{Date}())
        zp = get(get(preds, feed, Dict{String,Dict{DateTime,Float64}}()), zone, Dict{DateTime,Float64}())
        days = [u for u in (day - Day(1), day) if !(u in comp)]
        if all(u -> all(h -> haskey(zp, DateTime(u) + Hour(h)), 0:23), days)
            append!(fills, [(zone=zone, feed=feed, utc_day=u) for u in days])
        else
            push!(unfilled, (zone, feed))
        end
    end
    return fills, unfilled
end

"""
    model_fill_plan(day, short; asof) -> (fills, unfilled, preds)

The model predictions of the short zones' missing feeds over the window's UTC days (`day − 1`,
`day`), from the weather track's builders: load from the load pack (`build_load_fills`), wind/solar
from the weather RES pack (`build_weather_predictions`, solar kept typed), LightGBM on the ML pilot
zones (`overlay_ml_inputs!`), at the run's vintage `asof`. A builder that fails leaves its zones
without a prediction (they go `unfilled`). `preds = (load, res, solar)`.
"""
function model_fill_plan(day::Date, short::Vector{Tuple{String,String}}; asof::Date)
    u0, u1 = day - Day(1), day
    cand = Set([day])
    lz = sort(unique([z for (z, f) in short if f == "load"]))
    rz = sort(unique([z for (z, f) in short if f == "wind/solar"]))
    load_p = Dict{String,Dict{DateTime,Float64}}()
    res_p = Dict{String,Dict{DateTime,Float64}}(); solar_p = Dict{String,Dict{DateTime,Float64}}()
    if !isempty(lz)
        pack = load_load_models()
        pack === nothing ? println("  ⚠️ model fill: no load model pack at $(default_load_models_path())") :
                           merge!(load_p, build_load_fills(pack, lz, u0, u1, cand; asof))
    end
    if !isempty(rz)
        try
            merge!(res_p, build_weather_predictions(u0, u1, cand; asof, solar_out=solar_p, zones=rz))
        catch e
            Euphemia._rethrow_fill_guard(e)
            println("  ⚠️ model fill: weather RES prediction failed ($(sprint(showerror, e)))")
        end
    end
    overlay_ml_inputs!(res_p, solar_p, load_p, union(lz, rz), u0, u1, cand; asof, res_zones=rz, load_zones=lz)
    complete = Dict{String,Dict{String,Set{Date}}}(
        f => feed_complete_days(f, unique([z for (z, g) in short if g == f]), u0, u1)
        for f in unique(last.(short)))
    fills, unfilled = model_fill_select(day, short, complete,
                                        Dict("load" => load_p, "wind/solar" => res_p))
    return fills, unfilled, (load=load_p, res=res_p, solar=solar_p)
end

"""
    model_fill_inputs(fills, preds) -> (scenario, records)

The per-zone book hooks for `fills` (the zone's model slots of a filled (feed, UTC day), `nothing`
otherwise; the book merges them only into the slots the TSO did not publish) and one provenance
record per fill (reason "model", zone, feed, utc_day) — the slice's `provisional` provenance for
the log, the transfer op and presence.json. Also installs the merged load (published + model) as
the :v3 analogue thermometer of each filled (zone, UTC day), so that reader sees the book's load.
"""
function model_fill_inputs(fills, preds)
    load_fn = make_load_fill_fn(preds.load)
    res_fn = make_typed_res_fill_fn(preds.res, preds.solar)
    days = Dict{Tuple{String,String},Set{Date}}()
    records = Dict{String,Any}[]
    Euphemia.MeritOrderBook.clear_thermometer_overrides!()
    for f in fills
        push!(get!(Set{Date}, days, (f.zone, f.feed)), f.utc_day)
        push!(records, Dict{String,Any}("reason" => "model", "zone" => f.zone, "feed" => f.feed,
                                        "utc_day" => string(f.utc_day)))
        println("  🌦  model fill: $(f.zone) $(f.feed) UTC $(f.utc_day) ← the weather model")
        if f.feed == "load"
            loads = Euphemia.get_loads(f.zone, f.utc_day)
            Euphemia.MeritOrderBook._merge_load_fill!(loads, load_fn(f.zone, f.utc_day), f.zone)
            hv = [Float64[] for _ in 1:24]
            for l in loads
                push!(hv[Dates.hour(DateTime(l.timeslot, dateformat"yyyymmdd-HHMM")) + 1], l.value)
            end
            all(!isempty, hv) &&
                Euphemia.MeritOrderBook.set_thermometer_load!(f.zone, f.utc_day, [sum(v) / length(v) for v in hv])
        end
    end
    filled(zone, feed, d) = d in get(days, (zone, feed), Set{Date}())
    scenario = Dict{String,Euphemia.ZoneScenario}(
        zone => Euphemia.ZoneScenario(load_fill=(z, d) -> filled(zone, "load", d) ? load_fn(z, d) : nothing,
                                      res_fill=(z, d) -> filled(zone, "wind/solar", d) ? res_fn(z, d) : nothing)
        for zone in unique(f.zone for f in fills))
    return scenario, records
end

"""
    print_asof_audit(day, lead)

One line per source with the publication-status counts recorded during the
day's clears (issue #368 phase 2). `verified`/`latency_policy` are the
inputs shown to exist at issuance; `post_gate` = the stored revision is
newer than the issuance; `unverifiable`/`legacy_stamp` = no usable stamp.
"""
function print_asof_audit(day, lead)
    a = Euphemia.asof_audit()
    isempty(a) && return
    parts = [k * "=" * join(("$(s):$(n)" for (s, n) in sort(collect(v); by=x -> string(first(x)))), ",")
             for (k, v) in sort(collect(a); by=first)]
    println("  🔎 as-of audit $day lead=$lead: " * join(parts, "  "))
    return
end

"""
Clear one UTC calendar day with the standard 39-zone machinery at `CLEAR_RES`
minutes per period and return zone → (slot-start UTC → price), one entry per
slot (quarter-hours from cv46; the variable names still say "hourly").
Returns `nothing` on failure. Results are memoized in `cache` so consecutive
market days share their overlapping UTC-day solve.
In weather mode, `scenario` carries the per-zone RES replacement (ENTSO-E RES
zeroed, weather-RES injected as price-taker supply).
"""
const _CLEAR_VINTAGE = Dict{Date,Union{Nothing,DateTime}}()   # utc_day -> issuance it was cleared under
function clear_utc_day!(cache::Dict{Date,Union{Nothing,Dict{String,Dict{DateTime,Float64}}}},
                        utc_day::Date;
                        scenario::Union{Nothing,Dict{String,Euphemia.ZoneScenario}}=nothing)
    # #368 phase 2: a cached UTC-day clear is reused only for the SAME issuance
    # (context as_of); a different issuance re-clears, so a later lead can never
    # be served an earlier lead's input vintage. Outside a context: as before.
    ctx = Euphemia.current_context()
    asof = ctx === nothing ? nothing : ctx.as_of_utc
    if haskey(cache, utc_day) && get(_CLEAR_VINTAGE, utc_day, nothing) == asof
        return cache[utc_day]
    end
    println("  clearing UTC day $utc_day ...")
    # #182 limitation: the try/catch below catches ordinary errors but NOT a
    # HiGHS SIGSEGV, which kills this process outright (a same-process segfault
    # is uncatchable). The daily forecast clears only two UTC days per run, so
    # recovery is a re-invocation (the workflow's second daily attempt). The
    # survivable crash-retry lives in the pipelined backfill, not here.
    t0 = time()
    result = try
        Euphemia.run_multi_zone_market_clearing(utc_day;
            zones=ZONES,
            order_method=:merit_order,
            optimizer=OPTIMIZER,
            silent=true,
            save_to_db=false,        # forecast_prices is the ONLY output
            clearing_mode=CLEARING_MODE,
            enrich_network=true,
            passes=2,
            clear_resolution_minutes=CLEAR_RES,
            scenario=scenario)
    catch e
        e isa InterruptException && rethrow()
        Euphemia._rethrow_fill_guard(e)   # a fill miss fails the job, never a silently missing day
        println("  ❌ UTC day $utc_day clearing FAILED: $e")
        cache[utc_day] = nothing
        _CLEAR_VINTAGE[utc_day] = asof
        return nothing
    end
    elapsed = round(time() - t0, digits=1)
    ok = result.status == :optimal ||
         (result.status == :time_limit && !isempty(result.market_prices))
    if !ok
        println("  ❌ UTC day $utc_day clearing status=$(result.status)")
        cache[utc_day] = nothing
        _CLEAR_VINTAGE[utc_day] = asof
        return nothing
    end
    hourly = Dict{String,Dict{DateTime,Float64}}(
        zone => slot_prices(result.market_prices[zone])
        for zone in keys(result.market_prices))
    println("  UTC day $utc_day cleared in $(elapsed)s (status=$(result.status), " *
            "$(length(hourly)) zones)")
    cache[utc_day] = hourly
    _CLEAR_VINTAGE[utc_day] = asof
    return hourly
end

"""
Install the weather-track thermometer override (enabler β1): for every zone and
every UTC day in `[first_utc, last_utc]` whose model load `preds` covers all 24
hours, register that vector as the :v3 analogue thermometer for (zone, UTC-day),
replacing the published ENTSO-E D-1 forecast. Weather-track-scoped — the entsoe
track / record never call this, so the analogue selection stays byte-identical
there. The kill-switch (EUPHEMIA_DISABLE_WEATHER_THERMOMETER) is honoured inside
the override lookup, so installing is always safe.
"""
function install_thermometer!(preds::Dict{String,Dict{DateTime,Float64}},
                              first_utc::Date, last_utc::Date)
    Euphemia.MeritOrderBook.clear_thermometer_overrides!()
    n = 0
    for (zone, zp) in preds
        for d in first_utc:Day(1):last_utc
            vec = Float64[get(zp, DateTime(d) + Hour(h), NaN) for h in 0:23]
            any(isnan, vec) && continue
            Euphemia.MeritOrderBook.set_thermometer_load!(zone, d, vec)
            n += 1
        end
    end
    println("  🌡️ weather thermometer: installed $n (zone, UTC-day) model-load vectors " *
            "for the :v3 analogue selection")
    return n
end

function main()
    println("=" ^ 70)
    println("DAILY EX-ANTE FORECAST  zones=$(length(ZONES))  optimizer=$OPTIMIZER")
    println("  code_version=$CV  clearing_mode=$CLEARING_MODE  max_lead_days=$MAX_LEAD_DAYS")
    println("  input_mode=$INPUT_MODE " *
            (INPUT_MODE == "weather" ?
             "(EX-ANTE track: RES from raw weather + UNIFORM model load, all zones)" :
             "(reference track: pure ENTSO-E D-1 load + wind/solar forecasts)"))
    println("  force_rerun=$FORCE_RERUN  skip_clear=$SKIP_CLEAR  missing D-1 feeds (entsoe lead 1): model fill")
    println("  delivery day = Europe/Athens market day (two UTC-day solves, stitched)")
    ZONES != FORECAST_FOOTPRINT &&
        println("  ⚠️ ZONES override active ($(join(ZONES, ","))) — testing footprint, not the 39-zone product")
    println("=" ^ 70)

    Euphemia.ensure_forecast_tables()
    # every open-meteo answer this run gets over HTTP, kept next to its results DuckDB for the daily shadow's re-run
    # (bin/weather_duckdb.jl; written at exit, none when the weather comes from a file)
    weather_tape_start!(weather_tape_file(Euphemia.RESULTS_DB_PATH[]))

    # Pre-gate ATC fallback (enabler β2): the ~06:30 UTC run freezes tomorrow
    # BEFORE its Day-ahead ATC publishes, so the network build degrades to the
    # cv27 demonstrated-capability signal for absent borders. Default OFF ⇒ the
    # classic evening-run network build, byte-identical.
    Euphemia.Network.PREGATE_ATC_FALLBACK[] = PREGATE
    PREGATE && println("  🌅 PRE-GATE mode: demonstrated-capability ATC fallback ON; " *
                       "ATC eligibility gate does not block on absent Day-ahead rows")

    # --- Order-book export (measured: ~150k tagged orders / 307 KB zstd
    # parquet per 39-zone two-pass day; ~112 MB/yr). The sink captures every
    # zone-day's FULL tagged book (the strategist view: per-unit ladders, RES,
    # IMPORT, DEMAND, BACKSTOP tags + the per-block `strategy` label) right
    # before merging; two-pass rebuilds
    # overwrite per (zone, day) so the final book wins. Books are written per
    # MARKET DAY to data/web/v1/books/<date>.parquet after the day's forecast
    # freezes, and pushed to the public data bucket when the S3 env is
    # present (same env contract as bin/extract_store.sh). Failures warn,
    # never break forecasting.
    # Each captured order is (SimpleOrder, owner_tag, strategy_label); the strategy
    # is the parallel 5th sink arg (additive `strategy` parquet column).
    _BOOKS = Dict{Tuple{String,Date},Vector{Tuple{Euphemia.SimpleOrder,String,String}}}()
    _BOOKS_LOCK = ReentrantLock()
    Euphemia.MeritOrderBook.BOOK_SINK[] = function (zone, day, tagged, res, strat)
        lock(_BOOKS_LOCK) do
            _BOOKS[(zone, day)] = [(tagged[i][1], tagged[i][2], String(strat[i]))
                                   for i in eachindex(tagged)]
        end
    end

    now_utc = now(UTC)
    today_athens = athens_date(now_utc)
    latest_actual = latest_actual_load_date()
    # Never PLAN a delivery day whose Athens window has already begun: the
    # earliest legal candidate is tomorrow-Athens (athens_date rolls over at
    # 21:00 UTC, so today_athens+1 is exactly the first day with a fully-future
    # window). Before 2026-08-04 the start was latest_actual+1 alone; on
    # mornings where the intraday actuals ETL hadn't landed yet, that put the
    # ALREADY-BEGUN day first in the plan, the writer's begun-hours guard
    # (correctly) errored, and all three workflow attempts died on that poison
    # slice before ever reaching the real leads — the day's product was lost.
    first_candidate = max(latest_actual + Day(1), today_athens + Day(MIN_LEAD_DAYS))
    latest_actual + Day(1) < first_candidate &&
        println("Begun-day guard: raising candidate start $(latest_actual + Day(1)) → " *
                "$first_candidate (delivery windows already begun are never planned)")
    last_candidate = today_athens + Day(MAX_LEAD_DAYS)
    println("Realized-data horizon (actual_total_load): $latest_actual")
    println("Candidate Athens market days: $first_candidate .. $last_candidate " *
            "(today Athens = $today_athens, now UTC = $now_utc)")

    if first_candidate > last_candidate
        println("No candidate days (horizon beyond max lead) — nothing to do.")
        return
    end

    # RES coverage baseline: zones that had a wind/solar forecast in the last
    # RES_BASELINE_DAYS realized market days must also have one (or a model fill) on any
    # predicted day's window. WEATHER MODE: the ENTSO-E RES requirement is
    # REMOVED (weather is always available; RES comes from bin/weather_res.jl)
    # — the LOAD and ATC gates stay exactly as-is.
    if INPUT_MODE == "weather"
        res_required = Set{String}()
        println("RES baseline: not required (input_mode=weather — RES predicted from raw weather)")
    else
        res_required = res_baseline_zones(latest_actual)
        println("RES baseline (Athens days $(latest_actual - Day(RES_BASELINE_DAYS - 1))..$latest_actual): " *
                "$(length(res_required))/$(length(ZONES)) zones with wind/solar forecast")
    end

    # Per-day TSO load-hours and RES-present sets, computed once and reused by the
    # fill pre-passes and the market-day loop (one query each per candidate day
    # either way).
    day_load_hours = Dict{Date,Dict{String,Int}}()
    day_res_present = Dict{Date,Set{String}}()
    for day in first_candidate:Day(1):last_candidate
        w0, w1 = athens_market_day_window(day)
        day_load_hours[day] = load_forecast_hours(w0, w1, ZONES)
        day_res_present[day] = res_forecast_zones(w0, w1, ZONES)
    end

    # One asof for every vintage decision in this run (review #230 finding 4:
    # per-builder Date(now(UTC)) defaults can straddle midnight UTC and hand
    # the builders different vintages for the same market day).
    vintage_asof = Date(now(UTC))

    # ── Model-load pre-pass ─────────────────────────────────────────────────
    # WEATHER track: model load is the track's CORE input — predicted ONCE for
    # ALL zones over the whole UTC span (uniform composition, independent of
    # which TSOs published early). A zone the model cannot cover keeps its day
    # ineligible (no silent TSO mixing). The entsoe track has no model input: a
    # short zone takes the model prediction for its missing feed only (MODEL FILL, per market day, below).
    fill_pred = Dict{String,Dict{DateTime,Float64}}()
    if INPUT_MODE == "weather"
        load_pack = load_load_models()
        load_pack === nothing &&
            error("weather track needs the load model pack at " *
                  "$(default_load_models_path()) (run bin/fit_load_models.jl) — " *
                  "load is uniformly model-sourced on this track")
        println("WEATHER LOAD: predicting model load for all $(length(ZONES)) zones ...")
        t0 = time()
        fill_pred = build_load_fills(load_pack, sort(copy(ZONES)),
                                     first_candidate - Day(1), last_candidate,
                                     Set(first_candidate:Day(1):last_candidate);
                                     asof=vintage_asof)
        println("WEATHER LOAD: model load ready for $(length(fill_pred))/$(length(ZONES)) " *
                "zone(s) in $(round(time() - t0, digits=1))s")
    end

    # Weather track: fetch weather + predict per-zone RES ONCE for the whole
    # candidate window (both UTC days of each Athens market day), then thread
    # it into every clear as a per-zone scenario together with the uniform
    # model load (override + fill — see weather_scenario).
    scenario = nothing
    res_pred_weather = Dict{String,Dict{DateTime,Float64}}()
    if INPUT_MODE == "weather" && !SKIP_CLEAR
        println("Fetching open-meteo weather + predicting RES for UTC days " *
                "$(first_candidate - Day(1)) .. $last_candidate ...")
        t0 = time()
        solar_preds = Dict{String,Dict{DateTime,Float64}}()
        preds = build_weather_predictions(first_candidate - Day(1), last_candidate,
                                          Set(first_candidate:Day(1):last_candidate);
                                          asof=vintage_asof, solar_out=solar_preds)
        # ML input models: OVERLAY the per-zone-winner LightGBM predictions onto
        # the pilot zones (in-footprint), replacing their linear-pack RES + load.
        # Same D-1 vintage discipline (build_ml_inputs uses vintage_groups +
        # vintage_asof); cap95 / AR lags read the store ex-ante. Non-pilot zones
        # and the entsoe track are untouched. A pilot-zone ML failure leaves that
        # zone on the pack (the loop below only overwrites what it produced), so
        # eligibility/purity guards downstream are unchanged.
        overlay_ml_inputs!(preds, solar_preds, fill_pred, ZONES, first_candidate - Day(1), last_candidate,
                           Set(first_candidate:Day(1):last_candidate); asof=vintage_asof)
        res_pred_weather = preds
        scenario = weather_scenario(preds, fill_pred; solar_preds=solar_preds)
        # Enabler β1: the :v3 analogue thermometer now reads OUR model load, not
        # the published ENTSO-E D-1 forecast (weather-track-scoped).
        install_thermometer!(fill_pred, first_candidate - Day(1), last_candidate)
        println("Weather RES ready for $(length(preds)) zones in $(round(time() - t0, digits=1))s")
    end

    # UTC-day clear cache: market days D and D+1 share the UTC-day-D solve.
    clear_cache = Dict{Date,Union{Nothing,Dict{String,Dict{DateTime,Float64}}}}()
    RUN_ISSUED = now(UTC)   # one issuance instant for every lead of this run (#368)

    # cv32: emit input corrections BEFORE the clears so the lead-1 book
    # consumes them (profile-gated in src). The lead-1 day gets its D-1
    # morning emission (solar runs on previous_day1 weather — vintage-exact);
    # the trailing catch-up days exist because the DK1 fc-debias rule needs
    # the ENTSO-E D-1 fc, which only lands in our DB at 00:00 UTC of the
    # delivery day (ceres ETL timing) — the sweep fills those rows on the
    # first run where the fc exists. ON CONFLICT DO NOTHING keeps the
    # earliest vintage (solar catch-up re-emissions are no-ops, and the
    # solar previous_day1 vintage is D-1 regardless of when it is queried).
    # Non-fatal by contract.
    if !SKIP_CLEAR
        for cday in (first_candidate - Day(3)):Day(1):first_candidate
            try
                emit_input_corrections!(cday)
            catch e
                Euphemia._rethrow_fill_guard(e)   # a fill miss fails the job (not "raw fc")
                @warn "cv32 correction emission failed for $cday — books fall soft to raw fc" exception=(e, catch_backtrace())
            end
        end
    end

    n_predicted = 0
    for day in first_candidate:Day(1):last_candidate
        lead = forecast_lead_days(day, today_athens)
        w0, w1 = athens_market_day_window(day)
        expected = expected_market_day_hours(day)
        println("\n" * "-" ^ 70)
        println("ATHENS MARKET DAY $day (lead_days=$lead, window $w0 → $w1 UTC, " *
                "$(length(expected))h)")

        load_hours = day_load_hours[day]
        res_present = day_res_present[day]
        atc_rows = atc_row_count(w0, w1, ZONES)
        load_model = Set{String}(); res_model = Set{String}()   # zones model-filled on this day (entsoe)
        day_scenario = scenario; provisional = Dict{String,Any}[]   # provisional records (model, network)
        if REQUIRE_JAO
            # The delivery day's OWN JAO publication (replay-1126): the Athens window starts at
            # 22:00/21:00 UTC on D-1, and those first hours belong to the PREVIOUS JAO business day,
            # published a day earlier — counting them let the check pass on 26 Nov (248 rows of
            # 25 Nov 22:00-23:59) and 19 Nov while D's maxBEX was not out yet. Count distinct hours
            # per CCR from UTC midnight of D to the window end, for every CCR that published D-1.
            cov = try
                jao_day_coverage(day, w1)
            catch
                Dict{String,Tuple{Int,Int}}()
            end
            ok, why = jao_day_ready(cov, Dates.value(w1 - DateTime(day)) ÷ 3_600_000)
            if !ok
                println("  ⏭  EUPHEMIA_REQUIRE_JAO: JAO flow-based capacities for $day not published yet ($why) — " *
                        "skipping (a later run without the requirement will produce the slice)")
                continue
            end
            println("  🧭 JAO flow-based capacities present for $day ($why)")
        end
        # PRE-GATE: tomorrow's Day-ahead ATC is not yet published, so the gate
        # must not block on it — the demonstrated-capability fallback supplies
        # the borders. Treat ATC as present (the network build backstops it).
        PREGATE && atc_rows <= 0 &&
            println("  🌅 pre-gate: no offered ATC rows yet — demonstrated-capability fallback supplies borders")
        PREGATE && (atc_rows = max(atc_rows, 1))
        if INPUT_MODE == "weather"
            # Load eligibility = MODEL coverage (uniform model load replaces the
            # TSO-load gate); mode is always plain 'weather' — model inputs are
            # the track, not a fill, so no provenance suffix ever.
            covered = model_covered_for_day(day, fill_pred)
            uncovered = sort([z for z in ZONES if !(z in covered)])
            # RES coverage is gated exactly like load: a zone-hour the weather
            # model cannot predict would otherwise clear at ZERO wind+solar
            # (see res_covered_for_day). SKIP_CLEAR runs never build preds, so
            # the RES gate only applies when a clear will actually happen.
            res_covered = SKIP_CLEAR ? Set(ZONES) : res_covered_for_day(day, res_pred_weather)
            res_uncovered = sort([z for z in ZONES if !(z in res_covered)])
            if !isempty(uncovered)
                eligible = false
                reason = "weather-track model load cannot cover $(length(uncovered)) " *
                         "zone(s): $(join(uncovered, ","))"
            elseif !isempty(res_uncovered)
                eligible = false
                reason = "weather-track RES prediction cannot cover $(length(res_uncovered)) " *
                         "zone(s): $(join(res_uncovered, ",")) — refusing to clear them at zero wind+solar"
            else
                # load is model-covered (checked above): only the ATC gate remains
                eligible, reason = eligibility_verdict(ZONES, load_hours, res_required,
                                                       res_present, atc_rows; min_load_hours=0)
            end
            day_mode = INPUT_MODE
            # NETWORK (lead 1): an early run's slice is provisional while D's network is incomplete; the lead1
            # profile writes plain. From the deadline on, the slice that exists is final.
            if eligible && lead == 1 && !SKIP_CLEAR
                final_now = now(UTC) >= provisional_deadline(day)
                pmodes = existing_provisional_modes(day, lead, INPUT_MODE)
                plain = FORCE_RERUN ? Set{String}() : existing_forecast_zones(day, lead, INPUT_MODE)
                if final_now && !FORCE_RERUN && !isempty(pmodes) && isempty(plain)
                    println("  ⏹  provisional slice $(join(pmodes, ", ")) is final: past the deadline " *
                            "$(provisional_deadline(day)) UTC (the postsim overlay's gate) — not replaced")
                    continue
                elseif LEAD1_EARLY && !final_now && isempty(plain)
                    net = network_state(day, w1)
                    println("  🕸  network for UTC $day: $(net["links"]) published link(s) vs $(net["links_prev_day"]) " *
                            "for UTC $(day - Day(1)); JAO $(net["jao_ready"] ? "ready" : "NOT ready") ($(net["jao"]))")
                    if pop!(net, "incomplete")
                        day_mode = provisional_mode(INPUT_MODE, ["network"])
                        provisional = [net]
                        println("  (input_mode=$day_mode: provisional until a lead1 slot writes the plain slice, " *
                                "at the latest $(provisional_deadline(day)) UTC)")
                    end
                end
            end
        else
            # MODEL FILL (entsoe track, lead-1 day): zones short on a D-1 feed take the weather
            # model's prediction for it; the slice is provisional 'entsoe+model' (see PROVISIONAL_REASONS).
            short = vcat([(z, "load") for z in ZONES if get(load_hours, z, 0) < 20],
                         [(z, "wind/solar") for z in sort(collect(setdiff(res_required, res_present)))])
            fills = NamedTuple{(:zone, :feed, :utc_day),Tuple{String,String,Date}}[]
            fill_preds = nothing
            if !isempty(short) && lead == 1
                plain = FORCE_RERUN ? Set{String}() : existing_forecast_zones(day, lead, INPUT_MODE)
                if !isempty(plain)
                    println("  a plain '$INPUT_MODE' slice exists ($(length(plain)) zone(s)) — " *
                            "a provisional slice never replaces it; short: $(join(("$z $f" for (z, f) in short), ", "))")
                else
                    println("  short D-1 feed(s): $(join(("$z $f" for (z, f) in short), ", ")) — predicting them " *
                            "with the weather model")
                    fills, unfilled, fill_preds = model_fill_plan(day, short; asof=vintage_asof)
                    isempty(unfilled) ||
                        println("  ⚠️ the weather model does not cover: " *
                                join(("$z $f" for (z, f) in unfilled), ", "))
                    filled_pairs = setdiff(Set(short), Set(unfilled))
                    load_model = Set(z for (z, f) in filled_pairs if f == "load")
                    res_model = Set(z for (z, f) in filled_pairs if f == "wind/solar")
                    filter!(f -> (f.zone, f.feed) in filled_pairs, fills)
                end
            end
            eligible, reason = eligibility_verdict(ZONES, load_hours, res_required,
                                                   res_present, atc_rows;
                                                   load_model_zones=load_model,
                                                   res_model_zones=res_model)
            day_mode = isempty(load_model) && isempty(res_model) ? INPUT_MODE : provisional_mode(INPUT_MODE, ["model"])
            if eligible && day_mode != INPUT_MODE
                if SKIP_CLEAR   # the plan only: no hooks, no thermometer
                    foreach(f -> println("  🌦  model fill (plan): $(f.zone) $(f.feed) UTC $(f.utc_day)"), fills)
                else
                    day_scenario, provisional = model_fill_inputs(fills, fill_preds)
                end
                println("  (input_mode=$day_mode)")
            end
        end
        println("  VERDICT: $(eligible ? "ELIGIBLE ✅" : "INELIGIBLE ⛔") — $reason")
        eligible || continue

        present = Set{String}()
        if !FORCE_RERUN && !is_provisional(day_mode)   # a provisional slice is always recomputed whole
            present = Set{String}(existing_forecast_zones(day, lead, day_mode))
            if issubset(Set(ZONES), present)
                println("  already predicted: all $(length(ZONES)) zones present for " *
                        "(market_date=$day, lead_days=$lead, mode=$day_mode) at some " *
                        "code_version — skipping (FORCE_RERUN=true to rewrite)")
                continue
            elseif !isempty(present)
                println("  partial slice exists ($(length(present)) zone(s)) — " *
                        "re-predicting the footprint; only the MISSING zones are written " *
                        "(the present zones keep their earlier vintage)")
            end
        end

        if SKIP_CLEAR
            println("  SKIP_CLEAR=true — eligibility verified, the 39-zone clear " *
                    "is not attempted. No prediction written.")
            continue
        end

        # Two UTC-day clears cover the Athens window (see header comment).
        prediction_made = now(UTC)
        # As-of contract (#368 phase 2): every reader inside the clear sees the
        # issuance instant (= this run's compute time for a live forecast) and
        # records what it could verify; the audit is printed per market day.
        # The UTC-day cache is keyed on (day, lead) so a UTC day cleared for one
        # lead is never served to another issuance.
        asof_ctx = Euphemia.ForecastContext(day, RUN_ISSUED, lead, :fixed_10utc,
                                            "live:$day_mode")
        Euphemia.reset_asof_audit!()
        # a model-filled day clears with its own cache: its UTC days are never shared with another day
        filled = any(r -> r["reason"] == "model", provisional)   # a network provisional clears as plain
        day_cache = !filled ? clear_cache :
                    Dict{Date,Union{Nothing,Dict{String,Dict{DateTime,Float64}}}}()
        prev_hourly, curr_hourly = Euphemia.with_context(asof_ctx) do
            p = clear_utc_day!(day_cache, day - Day(1); scenario=day_scenario)
            c = p === nothing ? nothing : clear_utc_day!(day_cache, day; scenario=day_scenario)
            (p, c)
        end
        filled && Euphemia.MeritOrderBook.clear_thermometer_overrides!()
        print_asof_audit(day, lead)
        prev_hourly === nothing && (println("  ❌ DAY $day: UTC day $(day - Day(1)) " *
                                            "clear unavailable — no prediction written"); continue)
        curr_hourly === nothing && (println("  ❌ DAY $day: UTC day $day " *
                                            "clear unavailable — no prediction written"); continue)

        # Stitch per zone; only COMPLETE market days are written.
        zone_hourly = Dict{String,Dict{DateTime,Float64}}()
        empty_hourly = Dict{DateTime,Float64}()
        for zone in union(keys(prev_hourly), keys(curr_hourly))
            st = stitch_market_day(day, get(prev_hourly, zone, empty_hourly),
                                   get(curr_hourly, zone, empty_hourly); res_minutes=CLEAR_RES)
            if isempty(st.missing_slots)
                zone_hourly[zone] = st.stitched
            else
                println("  ⚠️ $zone: market day INCOMPLETE — " *
                        "$(length(st.missing_slots))/$(length(st.expected)) $(CLEAR_RES)-min slot(s) missing " *
                        "($(join(Dates.format.(st.missing_slots, "yyyy-mm-ddTHH:MM") .* "Z", ", "))) " *
                        "— zone-day NOT written")
            end
        end
        # Vintages are immutable: zones already frozen in this slice are not
        # rewritten with a later prediction_made_utc (bug sweep 2026-08-24 — the
        # 08:00 re-run used to delete-then-insert the whole slice).
        !isempty(present) && filter!(kv -> !(kv.first in present), zone_hourly)
        if isempty(zone_hourly)
            println("  ❌ DAY $day: no zone produced a complete market day — nothing written")
            continue
        end

        n = write_forecast!(day, lead, prediction_made, zone_hourly, day_mode; provisional=provisional)
        n_predicted += n
        # Books captured during this market day's clears — freeze them next
        # to the vintage (only after the forecast wrote, so a refused write
        # never exports books for an unpublished day).
        try
            lock(_BOOKS_LOCK) do
                flush_books!(_BOOKS, day)
            end
        catch e
            @warn "book export failed (forecast unaffected)" day error = sprint(showerror, e)
        end
        println("  ✅ DAY $day — wrote $n forecast rows across $(length(zone_hourly)) " *
                "zone(s) ($(length(expected))h each; lead_days=$lead, cv=$CV, mode=$day_mode)")
        for z in ("GR", "DE_LU", "FR", "IT-NORTH", "NO2")
            haskey(zone_hourly, z) || continue
            p = collect(values(zone_hourly[z]))
            println("     $z mean=$(round(mean(p), digits=1)) min=$(round(minimum(p), digits=1)) " *
                    "max=$(round(maximum(p), digits=1)) €/MWh")
        end
    end

    println("\n" * "=" ^ 70)
    println("DAILY FORECAST COMPLETE — $n_predicted forecast rows written")
    println("=" ^ 70)
end

"""
    run_retro()

DATA-RESET retroactive backfill (pre-gate/7-lead γ). Reconstructs PAST market
days [`RETRO_START`, `RETRO_ASOF`] at EVERY lead 1..`MAX_LEAD_DAYS`, using the
historical `previous_day{lead}` weather vintage of the time (the honest per-lead
information set — `openmeteo_retro_vintage_lag`). Rows are stamped is_retro=true
+ reset_tag=`RESET_TAG`, prediction_made_utc = the ACTUAL compute time (now),
retro_of_utc = the natural D−lead compute instant it stands in for; the writer
REFUSES to clobber any genuine LIVE vintage (additive fill). Weather (ex-ante)
track only. The per-lead scoreboard (bin/score_forecasts.jl) then measures the
skill decay across the ladder — that IS the validation of the day-n-vintage
convention (models trained on previous_day1). See docs/experiments/pregate-7lead.md.
"""
function run_retro()
    INPUT_MODE == "weather" ||
        error("retro backfill runs on the WEATHER (ex-ante) track only — set INPUT_MODE=weather")
    start_day, end_day = RETRO_START, RETRO_ASOF
    println("=" ^ 70)
    println("RETRO DATA-RESET BACKFILL  zones=$(length(ZONES))  optimizer=$OPTIMIZER")
    println("  window $start_day .. $end_day  leads 1..$MAX_LEAD_DAYS  reset_tag=$RESET_TAG")
    println("  cv=$CV  clearing_mode=$CLEARING_MODE  input_mode=$INPUT_MODE (weather/ex-ante)")
    println("  vintage discipline: lead n ⇒ previous_day$("{n}") (openmeteo_retro_vintage_lag)")
    ZONES != FORECAST_FOOTPRINT &&
        println("  ⚠️ ZONES override active ($(join(ZONES, ","))) — testing footprint, not the 39-zone product")
    println("=" ^ 70)
    start_day <= end_day || error("RETRO_START ($start_day) must be ≤ RETRO_ASOF ($end_day)")
    # A retro row for a not-yet-realized day would later collide with the live
    # write's UNIQUE key (the live delete clears is_retro=false only) and lose
    # that day — bound the window to realized days.
    end_day < Date(now(UTC)) ||
        error("RETRO_ASOF ($end_day) must be a realized (past) day; today is $(Date(now(UTC)))")

    # ALONGSIDE campaigns (#431 R1): added next to the live record, never skipping
    # a day because a live vintage exists and never superseding it. Hard guard.
    alongside = retro_alongside(RESET_TAG)
    if alongside
        lowercase(get(ENV, "EUPHEMIA_RETRO_SUPERSEDE", "")) in ("1", "true", "yes", "on") &&
            error("reset_tag $RESET_TAG writes ALONGSIDE the live record: EUPHEMIA_RETRO_SUPERSEDE is forbidden")
        println("  ALONGSIDE mode: rows added next to the live slices (code_version $CV, reset_tag $RESET_TAG); " *
                "no supersede, no book capture")
    end
    Euphemia.ensure_forecast_tables()
    # Demonstrated-capability ATC fallback ON: for a past day the offered ATC is
    # in the DB, so this only FILLS genuine gaps (a border missing on that day).
    Euphemia.Network.PREGATE_ATC_FALLBACK[] = true

    load_pack = load_load_models()
    load_pack === nothing &&
        error("retro backfill needs the load model pack at $(default_load_models_path())")
    ml_pilots0 = [z for z in ml_pilot_zones() if z in ZONES]
    vintage_asof = Date(now(UTC))   # irrelevant under fixed_lag, passed for the API

    # Order-book capture (same sink as the live run). Phase-2 SEQUENCING: run the
    # retro backfill only AFTER the strategy-tagged book-capture PR lands, so the
    # regenerated books carry the additive `strategy` column (flows through the
    # BOOK_SINK path automatically). See the runbook.
    # 5-arg sink matching the live run's (the #281 strategy column). The
    # #280+#281 merge left this at the stale 4-arg signature, so the sink
    # MethodError'd inside the flush try/catch and run_retro captured ZERO
    # books silently.
    _BOOKS = Dict{Tuple{String,Date},Vector{Tuple{Euphemia.SimpleOrder,String,String}}}()
    _BOOKS_LOCK = ReentrantLock()
    alongside || (Euphemia.MeritOrderBook.BOOK_SINK[] = function (zone, day, tagged, res, strat)
        lock(_BOOKS_LOCK) do
            _BOOKS[(zone, day)] = [(tagged[i][1], tagged[i][2], String(strat[i]))
                                   for i in eachindex(tagged)]
        end
    end)

    n_total = 0
    deadline = let s = strip(get(ENV, "EUPHEMIA_RETRO_DEADLINE_UTC", ""))
        isempty(s) ? nothing : DateTime(replace(String(s), "Z" => ""))
    end
    chunk_days = parse(Int, get(ENV, "EUPHEMIA_RETRO_CHUNK_DAYS", alongside ? "7" : "0"))
    deadline === nothing || println("  clean-stop deadline $deadline UTC; chunks of $(chunk_days <= 0 ? "the whole window" : "$chunk_days days")")
    day_secs = Float64[]
    stopped = false
    for lead in 1:MAX_LEAD_DAYS
        stopped && break
        fixed_lag = openmeteo_retro_vintage_lag(lead)
        todo = collect(start_day:Day(1):end_day)
        if alongside && !FORCE_RERUN   # resumable: drop days this campaign already wrote
            done = [d for d in todo if issubset(Set(ZONES), existing_retro_zones(d, lead, INPUT_MODE, RESET_TAG, CV))]
            isempty(done) || println("  lead $lead: $(length(done)) day(s) already written for $RESET_TAG — skipped")
            todo = setdiff(todo, done)
        end
        for chunk in retro_day_chunks(todo, chunk_days)
            stopped && break
            # Deadline check BEFORE the chunk's weather/input preparation too (#449
            # review): allow 10 min for the fetch on top of one market day.
            if retro_should_stop(now(UTC) + Minute(10), deadline, day_secs)
                println("  🛑 clean stop before chunk $(first(chunk)) .. $(last(chunk)) lead=$lead: inputs + one " *
                        "day would not finish by $deadline UTC. Re-dispatch to resume.")
                stopped = true
                break
            end
            first_utc, last_utc = first(chunk) - Day(1), last(chunk)
            candidates = Set(chunk)
            println("\n" * "#" ^ 70)
            println("LEAD $lead  (vintage previous_day$fixed_lag)  days $(first(chunk)) .. $(last(chunk))  UTC span $first_utc .. $last_utc")

            # Weather-track inputs at THIS lead's fixed vintage.
            reset_weather_fetch_log!()   # per-chunk fetch record for the skip diagnosis (#431 R3)
            res_src = Dict{String,String}(); load_src = Dict{String,String}()
            fill_pred = build_load_fills(load_pack, sort(copy(ZONES)), first_utc, last_utc,
                                         candidates; asof=vintage_asof, fixed_lag=fixed_lag)
            solar_preds = Dict{String,Dict{DateTime,Float64}}()
            preds = build_weather_predictions(first_utc, last_utc, candidates;
                                              asof=vintage_asof, fixed_lag=fixed_lag,
                                              solar_out=solar_preds)
            if ML_INPUTS_ON && !isempty(ml_pilots0)
                try
                    ml_solar = Dict{String,Dict{DateTime,Float64}}()
                    ml_res, ml_load = build_ml_inputs(ml_pilots0, first_utc, last_utc,
                                                      candidates; asof=vintage_asof,
                                                      fixed_lag=fixed_lag, solar_out=ml_solar)
                    for (z, zp) in ml_res
                        preds[z] = zp
                        solar_preds[z] = get(ml_solar, z, Dict{DateTime,Float64}())
                        res_src[z] = "ml"
                    end
                    for (z, zp) in ml_load; fill_pred[z] = zp; load_src[z] = "ml"; end
                catch e
                    Euphemia._rethrow_fill_guard(e)   # a fill miss fails the job (not "packs kept")
                    @warn "retro ML overlay failed for lead $lead — packs kept" exception=(e, catch_backtrace())
                end
            end
            scenario = weather_scenario(preds, fill_pred; solar_preds=solar_preds)
            install_thermometer!(fill_pred, first_utc, last_utc)
            # Self-diagnosing inputs (#431 R3): where each weather fetch's data came
            # from and what is still missing, once per chunk.
            for l in weather_fetch_summary()
                println("  📡 weather $l")
            end

            clear_cache = Dict{Date,Union{Nothing,Dict{String,Dict{DateTime,Float64}}}}()
            for day in chunk
                if retro_should_stop(now(UTC), deadline, day_secs)
                    println("  🛑 clean stop before $day lead=$lead: the next day would not finish by " *
                            "$deadline UTC (slowest day so far $(isempty(day_secs) ? "n/a" : round(maximum(day_secs); digits=0)) s). " *
                            "Re-dispatch to resume (days already written are skipped).")
                    stopped = true
                    break
                end
                t_day = time()
                status = (function ()
                    expected = expected_market_day_hours(day)
                    covered = model_covered_for_day(day, fill_pred)
                    res_covered = res_covered_for_day(day, preds)
                    uncovered = [z for z in ZONES if !(z in covered) || !(z in res_covered)]
                    if !isempty(uncovered)
                        println("  ⛔ $day lead=$lead: weather-track inputs cannot cover " *
                                "$(length(uncovered)) zone(s) ($(join(sort(uncovered), ","))) — skipped")
                        # Per input: which one failed, from which source, how many
                        # market-window hours it has (#431 R3).
                        for r in input_coverage_reasons(day, uncovered, fill_pred, preds;
                                                        load_src=load_src, res_src=res_src)
                            println("       ↳ $r")
                        end
                        return :skip
                    end
                    if alongside
                        # Alongside: resumable on THIS campaign's rows only (live rows never
                        # count), and no clear at all when a live slice holds the same cv.
                        if !FORCE_RERUN && issubset(Set(ZONES), existing_retro_zones(day, lead, INPUT_MODE, RESET_TAG, CV))
                            println("  ⏭️  $day lead=$lead already written for $RESET_TAG — skipping"); return :skip
                        end
                        if live_slice_has_cv(day, lead, INPUT_MODE, CV)
                            println("  ⏭️  $day lead=$lead: a LIVE cv$CV slice exists (the real record) — not reconstructed")
                            return :skip
                        end
                    elseif !FORCE_RERUN
                        present = existing_forecast_zones(day, lead, INPUT_MODE)
                        issubset(Set(ZONES), present) &&
                            (println("  ⏭️  $day lead=$lead already present — skipping (FORCE_RERUN to rewrite)"); return :skip)
                    end
                    SKIP_CLEAR && (println("  SKIP_CLEAR: $day lead=$lead eligible, not cleared"); return :skip)

                    # As-of contract (#368 phase 2): the retro issuance is the reconstructed
                    # D−lead 06:30 UTC instant (the same `retro_of` stamped on the row), so
                    # the outage vintage, fuel close and trailing windows are the ones that
                    # existed then — not the delivery-relative ones.
                    retro_ctx = Euphemia.ForecastContext(day, DateTime(day - Day(lead)) + Hour(6) + Minute(30),
                                                         lead, :fixed_10utc, "retro:$RESET_TAG")
                    Euphemia.reset_asof_audit!()
                    prev_hourly, curr_hourly = Euphemia.with_context(retro_ctx) do
                        p = clear_utc_day!(clear_cache, day - Day(1); scenario=scenario)
                        c = p === nothing ? nothing : clear_utc_day!(clear_cache, day; scenario=scenario)
                        (p, c)
                    end
                    print_asof_audit(day, lead)
                    prev_hourly === nothing && (println("  ❌ $day lead=$lead: UTC $(day-Day(1)) clear failed"); return :fail)
                    curr_hourly === nothing && (println("  ❌ $day lead=$lead: UTC $day clear failed"); return :fail)

                    zone_hourly = Dict{String,Dict{DateTime,Float64}}()
                    empty_hourly = Dict{DateTime,Float64}()
                    for zone in union(keys(prev_hourly), keys(curr_hourly))
                        st = stitch_market_day(day, get(prev_hourly, zone, empty_hourly),
                                               get(curr_hourly, zone, empty_hourly); res_minutes=CLEAR_RES)
                        isempty(st.missing_slots) && (zone_hourly[zone] = st.stitched)
                    end
                    isempty(zone_hourly) &&
                        (println("  ❌ $day lead=$lead: no complete zone-day — nothing written"); return :fail)

                    # Honest stamping: prediction_made_utc = ACTUAL compute time (now);
                    # retro_of_utc = the natural D−lead ~06:30 UTC instant reconstructed.
                    retro_of = DateTime(day - Day(lead)) + Hour(6) + Minute(30)
                    n = write_forecast!(day, lead, now(UTC), zone_hourly, INPUT_MODE;
                                        is_retro=true, reset_tag=RESET_TAG, retro_of_utc=retro_of,
                                        alongside=alongside)
                    n_total += n
                    if !alongside   # alongside campaigns never capture books (the live day's books stay)
                        try
                            lock(_BOOKS_LOCK) do; flush_books!(_BOOKS, day); end
                        catch e
                            @warn "retro book export failed (forecast unaffected)" day error = sprint(showerror, e)
                        end
                    end
                    n > 0 && println("  ✅ $day lead=$lead — wrote $n retro rows across " *
                                     "$(length(zone_hourly)) zone(s) (retro_of_utc=$retro_of)")
                    return n > 0 ? :written : :skip

                end)()
                dt = time() - t_day
                status === :written && push!(day_secs, dt)
                println("  ⏱  $day lead=$lead: $(round(dt; digits=1)) s ($status)" *
                        (isempty(day_secs) ? "" : " — mean written day $(round(sum(day_secs) / length(day_secs); digits=1)) s over $(length(day_secs))"))
            end
        end
    end
    isempty(day_secs) || println("  ⏱  timing: $(length(day_secs)) day(s) written, mean $(round(sum(day_secs) / length(day_secs); digits=1)) s, " *
                                 "max $(round(maximum(day_secs); digits=1)) s per market day")
    stopped && println("  🛑 stopped cleanly at the deadline — re-dispatch to resume")
    Euphemia.MeritOrderBook.clear_thermometer_overrides!()
    println("\n" * "=" ^ 70)
    println("RETRO BACKFILL COMPLETE — $n_total retro rows written (reset_tag=$RESET_TAG)")
    println("=" ^ 70)
end

# Dispatch: an explicit RETRO_ASOF selects the data-reset reconstruction; else
# the normal live forward run. EUPHEMIA_FORECAST_NO_AUTORUN lets a test load the
# writer (write_forecast!) without triggering a run.
if isempty(get(ENV, "EUPHEMIA_FORECAST_NO_AUTORUN", ""))
    if RETRO_ASOF !== nothing
        run_retro()
    else
        main()
    end
end
