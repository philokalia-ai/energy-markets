# The as-of rule of JAO rows without a publisher stamp (Core): bin/asof_replay.jl `asof_predicate` / `asof_overlay`
# on a DuckDB extract fixture holding jao.max_exchanges, jao.hub_net_positions and jao.fetch_log (ceres #741).
#
# Run:  julia --project=. test/test_asof_jao.jl          (test/runtests.jl runs it in its own process)
using Test, Dates, DuckDB

include(joinpath(@__DIR__, "..", "bin", "asof_replay.jl"))   # its main block runs only as the program

const MX = "CREATE TABLE jao.max_exchanges (ccr VARCHAR, date_time_utc TIMESTAMP, border_from VARCHAR, " *
           "border_to VARCHAR, max_exchange_mw DOUBLE, fetched_at TIMESTAMP, last_modified_utc TIMESTAMP)"
const NP = "CREATE TABLE jao.hub_net_positions (ccr VARCHAR, date_time_utc TIMESTAMP, hub VARCHAR, min_np_mw DOUBLE, " *
           "max_np_mw DOUBLE, fetched_at TIMESTAMP, last_modified_utc TIMESTAMP)"
const FL = "CREATE TABLE jao.fetch_log (ccr VARCHAR, day DATE, n_rows INTEGER, fetched_at TIMESTAMP, first_seen_at TIMESTAMP)"

"An extract at `path`: one row per hour given (ccr, UTC hour, last_modified or nothing), and the fetch log rows."
function extract!(path, hours; fetch_log=nothing)
    db = DuckDB.DB(path); con = DBInterface.connect(db)
    x(sql, a=Any[]) = DBInterface.execute(con, sql, a)
    x("CREATE SCHEMA jao"); x(MX); x(NP)
    for (ccr, h, lm) in hours
        x("INSERT INTO jao.max_exchanges VALUES (?, ?, 'DE', 'FR', 1000.0, ?, ?)", Any[ccr, h, h, lm])
        x("INSERT INTO jao.hub_net_positions VALUES (?, ?, 'DE', -5000.0, 5000.0, ?, ?)", Any[ccr, h, h, lm])
    end
    if fetch_log !== nothing
        x(FL)
        for (ccr, d, seen) in fetch_log
            x("INSERT INTO jao.fetch_log VALUES (?, ?, 3600, ?, ?)", Any[ccr, d, something(seen, DateTime(2026, 12, 9)), seen])
        end
    end
    DBInterface.close!(con); close(db)
    return path
end

"The (ccr, UTC hour) rows of jao.`t` known at `issue` through the as-of overlay of `extract`."
function known(extract, issue; t="max_exchanges")
    ovl = asof_overlay(extract, joinpath(mktempdir(), "ovl.duckdb"), issue)
    db = DuckDB.DB(ovl); con = DBInterface.connect(db)
    try
        DBInterface.execute(con, "ATTACH '$extract' AS src (READ_ONLY)")
        return Set((String(r.ccr), DateTime(r.date_time_utc)) for r in
                   DBInterface.execute(con, "SELECT ccr, date_time_utc FROM jao.$t"))
    finally
        DBInterface.close!(con); close(db)
    end
end

dt(s) = DateTime(s)

@testset "the JAO business day of a UTC hour (Europe/Brussels, no ICU)" begin
    con = DBInterface.connect(DuckDB.DB())
    bd(h) = only(collect(DBInterface.execute(con, "SELECT $(jao_business_day("x")) AS d FROM (SELECT TIMESTAMP '$h' AS x)"))).d
    @test bd("2026-12-07 22:00:00") == Date(2026, 12, 7) && bd("2026-12-07 23:00:00") == Date(2026, 12, 8)   # CET
    @test bd("2026-07-07 21:00:00") == Date(2026, 7, 7) && bd("2026-07-07 22:00:00") == Date(2026, 7, 8)     # CEST
    # 2026: summer time from 29 Mar 01:00 UTC to 25 Oct 01:00 UTC
    @test bd("2026-03-29 00:00:00") == Date(2026, 3, 29) && bd("2026-03-28 23:00:00") == Date(2026, 3, 29)
    @test bd("2026-03-29 22:00:00") == Date(2026, 3, 30)
    @test bd("2026-10-24 22:00:00") == Date(2026, 10, 25) && bd("2026-10-25 22:00:00") == Date(2026, 10, 25)
    @test bd("2026-10-25 23:00:00") == Date(2026, 10, 26)
    # every hour of 2026 against Julia's own rule
    eu_summer(x) = (ls(m) = (d = Date(year(x), m, 31); d - Day(dayofweek(d) % 7));
                    DateTime(ls(3)) + Hour(1) <= x < DateTime(ls(10)) + Hour(1))
    hrs = DateTime(2026, 1, 1):Hour(1):DateTime(2026, 12, 31, 23)
    got = [r.d for r in DBInterface.execute(con, "SELECT $(jao_business_day("x")) AS d FROM " *
           "generate_series(TIMESTAMP '2026-01-01', TIMESTAMP '2026-12-31 23:00', INTERVAL 1 HOUR) t(x) ORDER BY x")]
    @test got == [Date(x + Hour(eu_summer(x) ? 2 : 1)) for x in hrs]
end

@testset "as-of rule of unstamped JAO rows (jao.fetch_log first_seen_at)" begin
    @test JAO_FIRST_SEEN_DAY == Date(2026, 12, 8)
    dir = mktempdir()
    hours = [
        ("core", dt("2026-12-06T23:00"), nothing),   # business day 7 Dec (Brussels), before JAO_FIRST_SEEN_DAY
        ("core", dt("2026-12-07T10:00"), nothing),   # 7 Dec
        ("core", dt("2026-12-07T23:00"), nothing),   # business day 8 Dec: arrives with 8 Dec, not with UTC 7 Dec
        ("core", dt("2026-12-08T10:00"), nothing),   # 8 Dec
        ("core", dt("2026-12-08T23:00"), nothing),   # business day 9 Dec
        ("core", dt("2026-12-09T10:00"), nothing),   # 9 Dec
        ("core", dt("2026-12-10T10:00"), nothing),   # 10 Dec: no first_seen_at
        ("nordic", dt("2026-12-08T10:00"), dt("2026-12-07T09:30")),   # stamped by its publisher
        ("nordic", dt("2026-12-09T10:00"), nothing),  # unstamped Nordic: its own CCR's log
    ]
    log = [
        ("core", Date(2026, 12, 7), dt("2026-12-06T19:36:44")),   # re-fetched by the first stamping pull: not its arrival
        ("core", Date(2026, 12, 8), dt("2026-12-07T08:40:00")),
        ("core", Date(2026, 12, 9), dt("2026-12-08T08:45:00")),
        ("core", Date(2026, 12, 10), nothing),                     # stamp missing: as published
        ("nordic", Date(2026, 12, 9), dt("2026-12-08T10:10:00")),
    ]
    x = extract!(joinpath(dir, "x.duckdb"), hours; fetch_log=log)

    # the 7 Dec product (issue 6 Dec 09:05): business days before 8 Dec as before, though 7 Dec's stamp is later
    k = known(x, dt("2026-12-06T09:05:33"))
    @test ("core", dt("2026-12-06T23:00")) in k && ("core", dt("2026-12-07T10:00")) in k
    @test !(("core", dt("2026-12-07T23:00")) in k)    # business day 8 Dec, first seen 7 Dec 08:40
    @test !(("core", dt("2026-12-08T10:00")) in k)
    @test ("core", dt("2026-12-10T10:00")) in k       # no first_seen_at: today's rule
    @test !(("nordic", dt("2026-12-08T10:00")) in k)  # stamped rows: their stamp, as before
    @test !(("nordic", dt("2026-12-09T10:00")) in k)  # nordic 9 Dec first seen 8 Dec 10:10

    # issue 7 Dec 08:30, before 8 Dec arrived (08:40); then 7 Dec 09:05, after
    k = known(x, dt("2026-12-07T08:30:00"))
    @test !(("core", dt("2026-12-07T23:00")) in k) && !(("core", dt("2026-12-08T10:00")) in k)
    k = known(x, dt("2026-12-07T09:05:00"))
    @test ("core", dt("2026-12-07T23:00")) in k && ("core", dt("2026-12-08T10:00")) in k
    @test !(("core", dt("2026-12-08T23:00")) in k) && !(("core", dt("2026-12-09T10:00")) in k)
    @test !(("nordic", dt("2026-12-08T10:00")) in k)  # stamped 7 Dec 09:30: its own stamp, not the fetch log
    @test ("nordic", dt("2026-12-08T10:00")) in known(x, dt("2026-12-07T09:30:00"))
    k = known(x, dt("2026-12-08T09:00:00"))
    @test ("core", dt("2026-12-08T23:00")) in k && ("core", dt("2026-12-09T10:00")) in k
    @test !(("nordic", dt("2026-12-09T10:00")) in k)  # its own CCR: 10:10 > 09:00, whatever core says
    @test ("nordic", dt("2026-12-09T10:00")) in known(x, dt("2026-12-08T10:10:00"))

    # hub net positions: the same rule
    @test known(x, dt("2026-12-07T08:30:00"); t="hub_net_positions") == known(x, dt("2026-12-07T08:30:00"))
    @test known(x, dt("2026-12-07T09:05:00"); t="hub_net_positions") == known(x, dt("2026-12-07T09:05:00"))

    # the rule before JAO_FIRST_SEEN_DAY is the old one: identical row sets with and without the fetch log
    early = [h for h in hours if h[2] < dt("2026-12-07T23:00")]
    a = extract!(joinpath(dir, "a.duckdb"), early; fetch_log=log)
    b = extract!(joinpath(dir, "b.duckdb"), early)     # an extract built before the fetch log was carried
    for issue in (dt("2026-09-11T08:18:29"), dt("2026-12-05T09:04:03"), dt("2026-12-06T09:05:33"))
        @test known(a, issue) == known(b, issue)
    end
    # an extract without the fetch log but with unstamped rows of 8 Dec or later: refused, never the old rule
    c = extract!(joinpath(dir, "c.duckdb"), hours)
    @test_throws ErrorException known(c, dt("2026-12-07T09:05:00"))
end
