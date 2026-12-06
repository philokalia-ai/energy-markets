#!/usr/bin/env julia
# asof_replay.jl — re-run the real bin/daily_forecast.jl main() as it would have run at an issue instant, from a
# read-only DuckDB extract: THE as-of rule of the replays (replay-1126, replay-1203) and of the daily shadow
# (.github/workflows/forecast-shadow.yml), in one place.
#
# The extract holds every row ingested up to its build (02:00 UTC). A row counts as known at the issue when the
# publisher's own stamp is at or before it, which is what the store would have held had every pull been on time:
#   entsoe.offered_transfer_capacities_{implicit,explicit}   update_time_utc <= issue        (ENTSO-E export stamp)
#   jao.max_exchanges, jao.hub_net_positions                  last_modified_utc <= issue, or NULL: the Core rows
#                                                              carry no stamp and count as published (`asof_predicate`)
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
#   EUPHEMIA_WEATHER_DUCKDB: the weather tape of the run being re-run (every daily_forecast.jl run keeps the open-meteo
#   answers it used next to its results DuckDB; bin/weather_duckdb.jl), so the re-run reads the very weather the live
#   run read and a drift is the network, outages or load inputs, never a newer weather vintage. A request the live
#   run did not make fails loudly. Answered from that file, the re-run makes no HTTP request and keeps no tape itself.
using DuckDB, Dates

"""
    asof_predicate(schema, table, issue) -> String

The as-of rule: the SQL predicate that keeps the rows of `schema.table` known at `issue` ("" = the whole table).
"""
function asof_predicate(s::AbstractString, t::AbstractString, issue::DateTime)
    ts = "TIMESTAMP '$(issue)'"
    s == "entsoe" && t in ("offered_transfer_capacities_implicit", "offered_transfer_capacities_explicit") &&
        return "update_time_utc <= $ts"
    s == "jao" && t in ("max_exchanges", "hub_net_positions") &&
        return "(last_modified_utc <= $ts OR last_modified_utc IS NULL)"
    s == "entsoe" && t in ("unavailability_of_production_and_generation_units", "unavailability_in_the_transmission_grid") &&
        return "version_publication_timestamp_utc < $ts"
    s == "simulations" && t == "input_corrections" && return "created_at <= $ts"
    return ""
end

"""
    asof_overlay(extract, path, issue)

A DuckDB file at `path` with one view per table of `extract` (attached READ_ONLY), filtered by `asof_predicate`.
"""
function asof_overlay(extract::AbstractString, path::AbstractString, issue::DateTime)
    isfile(path) && rm(path)
    db = DuckDB.DB(path); con = DBInterface.connect(db)
    try
        DBInterface.execute(con, "ATTACH '$(replace(extract, "'" => "''"))' AS src (READ_ONLY)")
        for r in collect(DBInterface.execute(con, "SELECT table_schema AS s, table_name AS t FROM information_schema.tables " *
                                                  "WHERE table_catalog = 'src'"))
            p = asof_predicate(r.s, r.t, issue)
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
    println("AS-OF REPLAY issue=$(ISSUE) now(UTC)=$(now(UTC)) INPUT_MODE=$(INPUT_MODE) extract=$(O["extract"]) " *
            "weather=$(get(ENV, "EUPHEMIA_WEATHER_DUCKDB", "(none)"))")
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
            error("--history needs the writer run's weather tape (EUPHEMIA_WEATHER_DUCKDB)")
        ids = Euphemia.record_history_slices!(O["history"], ISSUE)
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
