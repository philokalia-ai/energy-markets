#!/usr/bin/env julia
# asof_replay.jl — re-run the real bin/daily_forecast.jl main() as it would have run at an issue instant, from a
# read-only DuckDB extract: THE as-of rule of the replays (replay-1126, replay-1203) and of the daily shadow
# (.github/workflows/forecast-shadow.yml), in one place.
#
# The extract holds every row ingested up to its build (02:00 UTC). A row counts as known at the issue when the
# publisher's own stamp is at or before it, which is what the store would have held had every pull been on time:
#   entsoe.offered_transfer_capacities_{implicit,explicit}   update_time_utc <= issue        (ENTSO-E export stamp)
#   jao.max_exchanges, jao.hub_net_positions                  last_modified_utc <= issue; a row with no stamp (Core)
#                                                              counts once jao.fetch_log.first_seen_at of its (ccr,
#                                                              business day) is at or before the issue, from
#                                                              JAO_FIRST_SEEN_DAY on; before it, or with no first_seen_at,
#                                                              as published (`asof_predicate`)
#   entsoe.unavailability_{of_production_and_generation_units,in_the_transmission_grid}
#                                                              version_publication_timestamp_utc < issue
#   simulations.input_corrections                             created_at <= issue
# Every other table is read as the extract holds it; the run's own realized horizon is pinned to the day before the
# issue (`latest_actual_load_date`), and the clock (`now(UTC)`) to the issue.
#
# usage: julia --project=. bin/asof_replay.jl --extract PATH --issue YYYY-MM-DDTHH:MM:SS --results PATH --work DIR
#                                             [--prices-csv PATH] [--history IDENTITY]
#   The caller sets the run profile's environment (bin/forecast_profile_env.sh). Writes only --results (a run-local
#   results DuckDB, as the workflow's), a throwaway overlay in --work and, with --prices-csv, the lead-1 prices it
#   wrote (zone, date_time_utc, price_eur_mwh; bin/forecast_health.py --shadow). The extract is attached READ_ONLY.
#   Exits non-zero when main() wrote no forecast prices at the issue: an empty re-run is a failure, never a result.
#   The live slices main() logs as transfer ops are closed ("never transferred"): a replay never writes the live
#   record. With --history IDENTITY (bin/physics_identity.sh) the slices it wrote are logged as `history_slice` ops,
#   the only pending ops of --results, for bin/transfer_run_results.jl to write to simulations.forecast_history: the
#   as-of physics history (docs/asof-history.md, .github/workflows/asof-history.yml). It needs the writer's tape.
#   Weather by the day (FIRST_TAPE_DAY): a lead-1 day before the first tape reads the lag-1 vintage export (every
#   request pinned to lag 1) and its history rows say weather = 'lag1'; from that day on only the writer's tape.
#   EUPHEMIA_WEATHER_DUCKDB: the weather tape of the run being re-run (every daily_forecast.jl run keeps the open-meteo
#   answers it used next to its results DuckDB; bin/weather_duckdb.jl), so the re-run reads the very weather the live
#   run read and a drift is the network, outages or load inputs, never a newer weather vintage. A request the live
#   run did not make fails loudly. Answered from that file, the re-run makes no HTTP request and keeps no tape itself.
using DuckDB, Dates

"""
The first delivery day whose product writer kept a weather tape (#496: every run keeps one). A re-run of an earlier
day has no tape to read, and its as-of weather is the lag-1 vintage: the GFS run of the day before, exported from the
pipeline's open-meteo by bin/export_weather_vintages.jl (`WEATHER_VINTAGES_LAGS=1`), every request pinned to lag 1.
From this day on the weather is the writer's tape and nothing else. The day decides; nothing else does.
.github/workflows/asof-history.yml reads this line.
"""
const FIRST_TAPE_DAY = Date("2026-12-07")

"""
    asof_weather(issue, weather_file) -> "tape" | "lag1"

The weather an as-of re-run of the lead-1 day of `issue` reads (see FIRST_TAPE_DAY), checked against the file it is
given (EUPHEMIA_WEATHER_DUCKDB; a tape says `source = weather tape` in weather_vintages_meta, an export does not).
"""
function asof_weather(issue::DateTime, wx::AbstractString)
    day = Date(issue) + Day(1)
    kind = day < FIRST_TAPE_DAY ? "lag1" : "tape"
    isempty(wx) && kind == "lag1" &&
        error("$day is before the first tape ($FIRST_TAPE_DAY): its re-run needs the lag-1 vintage export " *
              "(EUPHEMIA_WEATHER_DUCKDB; bin/export_weather_vintages.jl)")
    isempty(wx) && return kind
    con = DBInterface.connect(DuckDB.DB, ":memory:")
    src = try
        DBInterface.execute(con, "ATTACH '$(replace(wx, "'" => "''"))' AS wx (READ_ONLY)")
        r = collect(DBInterface.execute(con, "SELECT value FROM wx.weather_vintages_meta WHERE key = 'source'"))
        isempty(r) ? "" : String(r[1].value)
    finally
        DBInterface.close!(con)
    end
    if kind == "tape" && src != "weather tape"
        error("$day has a writer's tape (from $FIRST_TAPE_DAY on): $wx is not one (source $(repr(src)))")
    elseif kind == "lag1" && src == "weather tape"
        error("$day is before the first tape ($FIRST_TAPE_DAY): its weather is the lag-1 vintage export, not a tape")
    end
    return kind
end

"""
The first JAO business day whose `jao.fetch_log.first_seen_at` (ceres, pankgeorg/ceres#741) is when its rows first
reached the store. ceres stamps from its first pull after that merge (6 Dec 2026 19:36Z), which re-fetched 4–7 Dec,
already stored: their stamp is that pull, hours after they arrived. From 8 Dec the first fetch stamps the day. Before
this day the rows without a publisher stamp count as published at any issue, as they always did.
"""
const JAO_FIRST_SEEN_DAY = Date("2026-12-08")

"""
    jao_business_day(col) -> SQL

The JAO business day (Europe/Brussels date) of the naive-UTC hour `col`. A (ccr, UTC day) fetch first holds the hours
of its own business day; the late-evening UTC hours of the next one arrive with that day's publication, whose pull
re-fetches the UTC day just before stamping the next. So `first_seen_at` of the business day is when the hour
arrived. EU summer time (UTC+2) runs from the last Sunday of March to the last Sunday of October, 01:00 UTC; plain
SQL, no ICU extension.
"""
function jao_business_day(col::AbstractString)
    last_sunday(m) = "(make_date(year($col), $m, 31) - CAST(dayofweek(make_date(year($col), $m, 31)) AS INTEGER))"
    summer = "($col >= $(last_sunday(3)) + INTERVAL 1 HOUR AND $col < $(last_sunday(10)) + INTERVAL 1 HOUR)"
    return "CAST($col + CASE WHEN $summer THEN INTERVAL 2 HOUR ELSE INTERVAL 1 HOUR END AS DATE)"
end

"""
    asof_predicate(schema, table, issue; fetch_log=true) -> String

The as-of rule: the SQL predicate that keeps the rows of `schema.table` known at `issue` ("" = the whole table).
JAO rows without a publisher stamp (Core) count from `first_seen_at` of their (ccr, business day) in the extract's
`jao.fetch_log`; with `fetch_log = false` (an extract without it, see `asof_overlay`) as published.
"""
function asof_predicate(s::AbstractString, t::AbstractString, issue::DateTime; fetch_log::Bool=true)
    ts = "TIMESTAMP '$(issue)'"
    s == "entsoe" && t in ("offered_transfer_capacities_implicit", "offered_transfer_capacities_explicit") &&
        return "update_time_utc <= $ts"
    s == "jao" && t in ("max_exchanges", "hub_net_positions") && !fetch_log &&
        return "(last_modified_utc <= $ts OR last_modified_utc IS NULL)"
    s == "jao" && t in ("max_exchanges", "hub_net_positions") &&
        return "(last_modified_utc <= $ts OR (last_modified_utc IS NULL AND NOT EXISTS (SELECT 1 FROM " *
               "src.jao.fetch_log f WHERE f.ccr = $t.ccr AND f.day = $(jao_business_day("$t.date_time_utc")) " *
               "AND f.day >= DATE '$(JAO_FIRST_SEEN_DAY)' AND f.first_seen_at > $ts)))"
    s == "entsoe" && t in ("unavailability_of_production_and_generation_units", "unavailability_in_the_transmission_grid") &&
        return "version_publication_timestamp_utc < $ts"
    s == "simulations" && t == "input_corrections" && return "created_at <= $ts"
    return ""
end

"""
    asof_overlay(extract, path, issue)

A DuckDB file at `path` with one view per table of `extract` (attached READ_ONLY), filtered by `asof_predicate`.
An extract without `jao.fetch_log` (built before it was carried) keeps the old JAO rule only while it holds no
unstamped JAO row of JAO_FIRST_SEEN_DAY or later: such a row needs its `first_seen_at`, so the overlay refuses.
"""
function asof_overlay(extract::AbstractString, path::AbstractString, issue::DateTime)
    isfile(path) && rm(path)
    db = DuckDB.DB(path); con = DBInterface.connect(db)
    try
        DBInterface.execute(con, "ATTACH '$(replace(extract, "'" => "''"))' AS src (READ_ONLY)")
        tables = collect(DBInterface.execute(con, "SELECT table_schema AS s, table_name AS t FROM information_schema.tables " *
                                                  "WHERE table_catalog = 'src'"))
        have = Set((String(r.s), String(r.t)) for r in tables)
        fetch_log = ("jao", "fetch_log") in have
        if !fetch_log
            for t in ("max_exchanges", "hub_net_positions")
                ("jao", t) in have || continue
                n = only(collect(DBInterface.execute(con, "SELECT count(*) AS n FROM src.jao.$t WHERE last_modified_utc IS NULL " *
                    "AND $(jao_business_day("date_time_utc")) >= DATE '$(JAO_FIRST_SEEN_DAY)'"))).n
                n == 0 || error("$extract holds $n unstamped jao.$t row(s) of $JAO_FIRST_SEEN_DAY or later but no " *
                                "jao.fetch_log: their as-of rule needs first_seen_at (bin/refresh_duckdb_extract.jl carries it)")
            end
        end
        for r in tables
            p = asof_predicate(r.s, r.t, issue; fetch_log=fetch_log)
            DBInterface.execute(con, "CREATE SCHEMA IF NOT EXISTS \"$(r.s)\"")
            DBInterface.execute(con, "CREATE VIEW \"$(r.s)\".\"$(r.t)\" AS SELECT * FROM src.\"$(r.s)\".\"$(r.t)\"" *
                                     (isempty(p) ? "" : " WHERE $p"))
            isempty(p) || println("AS-OF $(r.s).$(r.t): $p")
        end
    finally
        DBInterface.close!(con); close(db)
    end
    return path
end

function parse_cli(argv)
    o = Dict{String,String}()
    i = 1
    while i <= length(argv)
        startswith(argv[i], "--") || error("unexpected argument $(argv[i])")
        o[argv[i][3:end]] = argv[i+1]; i += 2
    end
    for k in ("extract", "issue", "results", "work")
        haskey(o, k) || error("--$k is required")
    end
    return o
end

if abspath(PROGRAM_FILE) == @__FILE__
    const O = parse_cli(ARGS)
    const ISSUE = DateTime(O["issue"])
    mkpath(O["work"])
    const WEATHER = asof_weather(ISSUE, get(ENV, "EUPHEMIA_WEATHER_DUCKDB", ""))
    const OVL = asof_overlay(O["extract"], joinpath(O["work"], "asof-overlay.duckdb"), ISSUE)
    # the overlay is the run's input store (writable only because DuckDB views need a writable catalog; the extract
    # stays READ_ONLY under it); every result goes to the results DuckDB, as in the workflow
    ENV["EUPHEMIA_DATA_STORE"] = "duckdb"; ENV["EUPHEMIA_DUCKDB_PATH"] = OVL; ENV["EUPHEMIA_DUCKDB_READONLY"] = "false"
    ENV["EUPHEMIA_RESULTS_DB"] = O["results"]; ENV["EUPHEMIA_RESULTS_WRITABLE"] = "true"
    ENV["EUPHEMIA_FORECAST_NO_AUTORUN"] = "1"
    using Euphemia
    let con = Euphemia._duckdb_connection()
        # the overlay's views read the extract as `src`: attach it (READ_ONLY) on the run's own connection
        DBInterface.execute(con, "ATTACH '$(replace(O["extract"], "'" => "''"))' AS src (READ_ONLY)")
        Euphemia.ensure_run_results_tables!()
        # the no-clobber checks read the results DB only: the replay always computes its slice
        for t in ("forecast_prices", "forecast_scores")
            DBInterface.execute(con, "CREATE OR REPLACE VIEW simulations.$t AS SELECT * FROM results_db.simulations.$t")
        end
    end
    Dates.now(::Type{Dates.UTC}) = ISSUE
    include(joinpath(@__DIR__, "daily_forecast.jl"))
    emit_input_corrections!(day::Date; dry_run::Bool=false) = 0   # the corrections stored by the issue (as-of view)
    latest_actual_load_date() = Date(ISSUE) - Day(1)       # the realized horizon at the issue
    if WEATHER == "lag1"   # before the first tape: every weather request at the lag-1 vintage (as the retro path)
        vintage_groups(first_utc::Date, last_utc::Date, candidates::AbstractSet{Date}; asof::Date=Date(now(UTC)),
                       fixed_lag::Union{Nothing,Int}=nothing) = Tuple{Vector{Date},Int}[(collect(first_utc:Day(1):last_utc), 1)]
    end
    println("AS-OF REPLAY issue=$(ISSUE) now(UTC)=$(now(UTC)) INPUT_MODE=$(INPUT_MODE) extract=$(O["extract"]) " *
            "weather=$(get(ENV, "EUPHEMIA_WEATHER_DUCKDB", "(none)")) ($WEATHER)")
    main()
    # A re-run that wrote no prices has re-run nothing (e.g. a weather file the run refused, a day skipped): fail, so
    # the shadow and the history builder never take an empty re-run for a comparison or a history day.
    let con = Euphemia._duckdb_connection()
        n = only(collect(DBInterface.execute(con, "SELECT count(*) AS n FROM results_db.simulations.forecast_prices " *
                                                  "WHERE prediction_made_utc = ?", [ISSUE]))).n
        n > 0 || error("AS-OF REPLAY issue=$(ISSUE): main() wrote no forecast prices — nothing was re-run")
        println("AS-OF REPLAY wrote $n forecast price rows")
    end
    # the slices main() logged are live writes of a past issue: never transferable from a replay's results DuckDB
    println("AS-OF REPLAY closed $(Euphemia.close_replay_ops!()) live transfer op(s): never transferred")
    if haskey(O, "history")
        # the as-of history (docs/asof-history.md): only on the writer's own weather, never on a newer vintage
        isempty(get(ENV, "EUPHEMIA_WEATHER_DUCKDB", "")) &&
            error("--history needs the writer run's weather tape (EUPHEMIA_WEATHER_DUCKDB)")   # (lag1: checked above)
        ids = Euphemia.record_history_slices!(O["history"], ISSUE, WEATHER)
        isempty(ids) && error("AS-OF REPLAY: no lead slice at the issue to record as history")
        println("AS-OF REPLAY history: $(length(ids)) history_slice op(s) for identity $(O["history"]) " *
                "(bin/transfer_run_results.jl writes them to simulations.forecast_history)")
    end
    if haskey(O, "prices-csv")
        con = Euphemia._duckdb_connection()
        DBInterface.execute(con, "SET TimeZone = 'UTC'")
        DBInterface.execute(con, """COPY (SELECT bidding_zone AS zone,
                strftime(date_time_utc, '%Y-%m-%dT%H:%M:%SZ') AS date_time_utc, price_eur_mwh
            FROM results_db.simulations.forecast_prices WHERE lead_days = 1 AND is_retro = false ORDER BY 1, 2)
            TO '$(replace(O["prices-csv"], "'" => "''"))' (HEADER)""")
        println("AS-OF REPLAY prices -> $(O["prices-csv"])")
    end
end
