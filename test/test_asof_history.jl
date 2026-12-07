# The as-of history's results-DB side (docs/asof-history.md): an as-of replay closes the live slices its main()
# logged ("never transferred") and records its slice as a `history_slice` op under a physics identity; the transfer
# renders that op against simulations.forecast_history only. DB-free: temp DuckDB files. Own process (it configures
# the data store), from runtests.jl or directly:  julia --project=. test/test_asof_history.jl
using Test, Dates, DataFrames, DuckDB, JSON

const TMP = mktempdir()
const INPUTS = joinpath(TMP, "inputs.duckdb")
const RESULTS = joinpath(TMP, "results.duckdb")
let db = DuckDB.DB(INPUTS); con = DBInterface.connect(db)   # a filled input extract: just the realized horizon
    DBInterface.execute(con, "CREATE SCHEMA entsoe")
    DBInterface.execute(con, "CREATE TABLE entsoe.actual_total_load (date_time_utc TIMESTAMP, area_map_code VARCHAR, actual_total_load_mw DOUBLE)")
    DBInterface.execute(con, "INSERT INTO entsoe.actual_total_load VALUES (TIMESTAMP '2026-11-23 23:00:00', 'GR', 5000.0)")
    DBInterface.close!(con); close(db)
end
ENV["EUPHEMIA_DATA_STORE"] = "duckdb"; ENV["EUPHEMIA_DUCKDB_PATH"] = INPUTS
ENV["EUPHEMIA_DUCKDB_READONLY"] = "true"; ENV["EUPHEMIA_RESULTS_WRITABLE"] = "true"
ENV["EUPHEMIA_RESULTS_DB"] = RESULTS
ENV["EUPHEMIA_FORECAST_NO_AUTORUN"] = "1"; ENV["INPUT_MODE"] = "weather"
using Euphemia
lock(() -> Euphemia._duckdb_drop_connection!(), Euphemia._DUCKDB_LOCK)
Euphemia.mark_run_local_fill!(INPUTS; windows=[("entsoe", "actual_total_load", Date(1900, 1, 1), Date(2999, 12, 31))])
include(joinpath(@__DIR__, "..", "bin", "daily_forecast.jl"))   # write_forecast!, CV

R(sql, args=Any[]) = Euphemia._results_exec(sql, args)
ops(where="TRUE") = R("SELECT op_id, kind, params, done_at, outcome FROM results_db.simulations.transfer_ops WHERE $where ORDER BY op_id")
hours(md) = [DateTime(md - Day(1), Time(22)) + Hour(h) for h in 0:23]
slice(md, zones, p) = Dict(z => Dict(h => p for h in hours(md)) for z in zones)
const ID = "0123456789ab"

@testset "as-of history: replay ops closed, history_slice recorded" begin
    Euphemia.ensure_run_results_tables!()
    Euphemia.mark_results_seeded!(Euphemia._READBACK_TABLES)
    md = Date(2026, 11, 25); issue = DateTime(2026, 11, 24, 9, 5, 33)
    @test write_forecast!(md, 1, issue, slice(md, ["GR", "RO"], 120.0), "weather") == 48   # what main() writes
    @test write_forecast!(md + Day(1), 2, issue, slice(md + Day(1), ["GR"], 90.0), "weather") == 24
    @test nrow(ops("done_at IS NULL")) == 2

    @test Euphemia.close_replay_ops!() == 2
    o = ops()
    @test all(!ismissing, o.done_at) && all(==("asof replay: never transferred"), o.outcome)
    @test Euphemia.close_replay_ops!() == 0                                  # idempotent

    @test_throws ArgumentError Euphemia.record_history_slices!("not-an-id", issue, "tape")
    @test_throws ArgumentError Euphemia.record_history_slices!(ID, issue, "lag0")
    ids = Euphemia.record_history_slices!(ID, issue, "lag1")
    @test length(ids) == 2                                                   # one per (market_date, lead, mode)
    pend = ops("done_at IS NULL")
    @test pend.op_id == ids && all(==("history_slice"), pend.kind)
    p = JSON.parse(pend.params[1])
    @test p["identity"] == ID && p["market_date"] == "2026-11-25" && p["lead_days"] == 1 && p["input_mode"] == "weather"
    @test p["weather"] == "lag1"
    rows = R("SELECT * FROM results_db.simulations.transfer_history_rows ORDER BY transfer_op_id, bidding_zone, date_time_utc")
    @test nrow(rows) == 72 && all(==(ID), rows.identity) && all(==("lag1"), rows.weather)
    @test sort(unique(rows[rows.transfer_op_id .== ids[1], :bidding_zone])) == ["GR", "RO"]
    @test all(rows.prediction_made_utc .== issue) && all(rows.code_version .== CV)
    @test isempty(Euphemia.record_history_slices!(ID, issue + Hour(1), "tape"))   # nothing written at another issue
end

@testset "transfer --dry-run renders only the history_slice ops, against forecast_history" begin
    Euphemia._results_exec("CHECKPOINT")
    lock(Euphemia._DUCKDB_LOCK) do
        Euphemia._duckdb_drop_connection!()
    end
    GC.gc(); GC.gc()
    jl = joinpath(Sys.BINDIR, Base.julia_exename())
    env = Dict(k => ENV[k] for k in ("PATH", "HOME", "USER", "LANG", "JULIA_DEPOT_PATH", "JULIA_NUM_THREADS",
                                     "EUPHEMIA_DUCKDB_EXT_DIR", "TMPDIR") if haskey(ENV, k))
    cmd = `$jl --startup-file=no --project=$(dirname(@__DIR__)) $(joinpath(@__DIR__, "..", "bin", "transfer_run_results.jl")) --dry-run --results-db $RESULTS`
    out = read(setenv(cmd, env), String)
    @test occursin("2 pending op(s)", out)
    @test occursin("op 3 history_slice: 48 row(s) to stage", out) && occursin("op 4 history_slice: 24 row(s) to stage", out)
    @test occursin("CREATE TABLE IF NOT EXISTS simulations.forecast_history", out)
    @test occursin("DELETE FROM simulations.forecast_history WHERE identity = '$ID' AND market_date = DATE '2026-11-25' " *
                   "AND lead_days = 1 AND input_mode = 'weather';", out)
    @test !occursin("simulations.forecast_prices", out)                     # the live record is never touched
    @test occursin("ADD COLUMN IF NOT EXISTS weather text NOT NULL DEFAULT 'tape'", out)
    @test occursin("weather NOT IN ('tape', 'lag1')", out)
    @test !occursin("-- op 1 ", out) && !occursin("-- op 2 ", out)          # the closed replay ops are not replayed
end

@testset "the weather of an as-of re-run is decided by the day (asof_replay.jl asof_weather)" begin
    include(joinpath(@__DIR__, "..", "bin", "asof_replay.jl"))   # its main block runs only as the program
    mk(path, meta) = (db = DuckDB.DB(path); c = DBInterface.connect(db);
                      DBInterface.execute(c, "CREATE TABLE weather_vintages_meta (key VARCHAR, value VARCHAR)");
                      for (k, v) in meta; DBInterface.execute(c, "INSERT INTO weather_vintages_meta VALUES ('$k', '$v')"); end;
                      DBInterface.close!(c); close(db); path)
    tape = mk(joinpath(TMP, "tape.duckdb"), ["models" => "gfs_seamless", "source" => "weather tape"])
    lag1 = mk(joinpath(TMP, "lag1.duckdb"), ["models" => "gfs_seamless"])
    @test FIRST_TAPE_DAY == Date(2026, 12, 7)
    @test asof_weather(DateTime(2026, 12, 6, 9, 5, 33), tape) == "tape"      # the 7 Dec product: its tape
    @test asof_weather(DateTime(2026, 12, 5, 9, 4, 3), lag1) == "lag1"       # 6 Dec: before the first tape
    @test_throws ErrorException asof_weather(DateTime(2026, 12, 6, 9, 5, 33), lag1)   # a tape day never reads lag 1
    @test_throws ErrorException asof_weather(DateTime(2026, 12, 5, 9, 4, 3), tape)    # an early day never reads a tape
    @test_throws ErrorException asof_weather(DateTime(2026, 12, 5, 9, 4, 3), "")      # nor HTTP
    @test asof_weather(DateTime(2026, 12, 6, 9, 5, 33), "") == "tape"         # (no file: the run's own HTTP, as before)
end
