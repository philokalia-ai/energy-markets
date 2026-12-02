# Post-fill sanity guard (src/db/fill_manifest.jl `fill_guard_problems`, called by bin/fill_run_duckdb.jl
# before the run directory is published). DB-free for Postgres: throw-away DuckDB files with a synthetic
# `_fill.windows`. The 25 Nov 2026 case: a concurrent ETL reload deleted the Oct+Nov rows of
# entsoe.aggregated_generation_per_type while the evening forecast read it.
#
# Standalone:  julia --project=. test/test_fill_guard_recent.jl

using Test, Dates, Euphemia
using DuckDB
import DuckDB.DBInterface as DBInterface

const ZG = ["AT", "BE", "DE_LU", "FI", "SE1", "SE2", "LT", "LV", "EE", "PL"]
const REF = Date(2026, 11, 26)

"A filled inputs file: aggregated generation hourly for `zones` over [REF-120, REF) minus `drop`,
plus ttf (rows `ttf_rows`), with the matching `_fill.windows` rows."
function guard_db(; zones=ZG, drop=(z, t) -> false, ttf_rows=3, ttf_kind="full", with_ttf=true)
    path = joinpath(mktempdir(), "inputs.duckdb")
    db = DuckDB.DB(path); con = DBInterface.connect(db)
    DBInterface.execute(con, "CREATE SCHEMA _fill")
    DBInterface.execute(con, "CREATE TABLE _fill.windows (schema_name VARCHAR, table_name VARCHAR, kind VARCHAR, lo DATE, hi DATE, n_rows BIGINT, seconds DOUBLE)")
    DBInterface.execute(con, "CREATE SCHEMA entsoe"); DBInterface.execute(con, "CREATE SCHEMA yfinance")
    DBInterface.execute(con, "CREATE TABLE entsoe.aggregated_generation_per_type (date_time_utc TIMESTAMP, area_map_code VARCHAR, production_type VARCHAR, actual_generation_output_mw DOUBLE)")
    app = DuckDB.Appender(db, "aggregated_generation_per_type", "entsoe")
    n = 0
    for z in zones, h in 0:(120 * 24 - 1)
        t = DateTime(REF - Day(120)) + Hour(h)
        drop(z, t) && continue
        DuckDB.append(app, t); DuckDB.append(app, z); DuckDB.append(app, "Fossil Gas"); DuckDB.append(app, 100.0)
        DuckDB.end_row(app); n += 1
    end
    DuckDB.close(app)
    DBInterface.execute(con, "INSERT INTO _fill.windows VALUES ('entsoe', 'aggregated_generation_per_type', 'window', DATE '$(REF - Day(400))', DATE '$(REF + Day(1))', $n, 0.0)")
    if with_ttf
        DBInterface.execute(con, "CREATE TABLE yfinance.ttf_f (date DATE, close DOUBLE)")
        for i in 1:ttf_rows
            DBInterface.execute(con, "INSERT INTO yfinance.ttf_f VALUES (DATE '$(REF - Day(i))', 30.0)")
        end
        DBInterface.execute(con, "INSERT INTO _fill.windows VALUES ('yfinance', 'ttf_f', '$ttf_kind', DATE '1900-01-01', DATE '2999-12-31', $ttf_rows, 0.0)")
    end
    return db, con
end
problems(con; days=[REF], asof=REF) = Euphemia.fill_guard_problems(con; days=days, asof=asof, zones=ZG)

@testset "fill guard: recent realized feeds and required tables" begin
    # healthy fill: nothing to report
    db, con = guard_db(); @test isempty(problems(con)); DBInterface.close!(con); close(db)

    # 25 Nov 2026: the Oct+Nov rows were deleted mid-reload -> every zone silent in the recent window
    db, con = guard_db(drop=(z, t) -> t >= DateTime(2026, 10, 1))
    p = problems(con)
    @test any(occursin("10 of 10 zones have no rows", x) for x in p)
    @test any(occursin("rows/day", x) for x in p)
    DBInterface.close!(con); close(db)

    # a few silent zones (a TSO feed gap, e.g. DK1/DK2 in Nov 2026) are tolerated; many are not
    db, con = guard_db(drop=(z, t) -> z in ("AT", "BE", "FI") && t >= DateTime(REF - Day(7)))
    @test isempty(problems(con)); DBInterface.close!(con); close(db)
    db, con = guard_db(drop=(z, t) -> z in ("AT", "BE", "FI", "SE1", "SE2", "LT") && t >= DateTime(REF - Day(7)))
    p = problems(con)
    @test length(p) >= 1 && occursin("6 of 10 zones have no rows", p[1]) && occursin("AT,BE,FI,LT,SE1,SE2", p[1])
    DBInterface.close!(con); close(db)

    # every zone present but the recent volume collapsed (a partial re-upload)
    db, con = guard_db(drop=(z, t) -> t >= DateTime(REF - Day(7)) && Dates.hour(t) % 4 != 0)
    p = problems(con)
    @test length(p) == 1 && occursin("rows/day", p[1])
    DBInterface.close!(con); close(db)

    # future delivery days (the forecast's D..D+7) are checked at the fill's as-of day, not in the future
    db, con = guard_db()
    @test isempty(problems(con; days=[REF + Day(1), REF + Day(7)], asof=REF))
    DBInterface.close!(con); close(db)

    # a reference day older than the filled history (empty baseline) is skipped, not failed
    db, con = guard_db()
    @test isempty(problems(con; days=[REF - Day(300)], asof=REF))
    DBInterface.close!(con); close(db)

    # required tables: empty or absent fails; a table this profile did not fill is not checked
    db, con = guard_db(ttf_rows=0)
    @test problems(con) == ["yfinance.ttf_f is empty after the fill (0 rows)"]
    DBInterface.close!(con); close(db)
    db, con = guard_db(ttf_kind="absent")
    @test problems(con) == ["yfinance.ttf_f is absent in the source"]
    DBInterface.close!(con); close(db)
    db, con = guard_db(with_ttf=false)
    @test isempty(problems(con)); DBInterface.close!(con); close(db)
end
