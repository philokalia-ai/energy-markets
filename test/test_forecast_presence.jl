# bin/forecast_presence.jl: the dispatcher's view of what a daily-forecast run left in Postgres, from the run-local
# results DuckDB only. Seeded rows and rows of transferred ops count; rows of an op whose transfer did not commit
# are reported, not counted. DB-free. Own process:  julia --project=. test/test_forecast_presence.jl
using Test, Dates, DuckDB, DataFrames, JSON

const TMP = mktempdir()
const RES = joinpath(TMP, "results.duckdb")
let db = DuckDB.DB(RES); con = DBInterface.connect(db); x(s) = DBInterface.execute(con, s)
    x("CREATE SCHEMA simulations")
    x("""CREATE TABLE simulations.forecast_prices (market_date DATE, date_time_utc TIMESTAMP, bidding_zone VARCHAR,
         price_eur_mwh DOUBLE, lead_days INTEGER, input_mode VARCHAR, is_retro BOOLEAN, transfer_op_id BIGINT)""")
    x("CREATE TABLE simulations.transfer_ops (op_id BIGINT, kind VARCHAR, params VARCHAR, created_at TIMESTAMP, done_at TIMESTAMP, outcome VARCHAR)")
    ins(md, lead, mode, zones, op; retro=false) = for z in zones, h in 0:23
        x("INSERT INTO simulations.forecast_prices VALUES (DATE '$md', TIMESTAMP '$md 00:00:00' + INTERVAL $h HOUR, '$z', 1.0, $lead, '$mode', $retro, $(op === nothing ? "NULL" : op))")
    end
    ins(Date(2026, 11, 26), 2, "weather", ["GR", "BG"], nothing)            # seeded (in Postgres at fill time)
    ins(Date(2026, 11, 25), 1, "weather", ["GR", "BG", "RO"], 1)            # written + transferred
    ins(Date(2026, 11, 27), 3, "weather", ["GR"], 2)                        # written, transfer did not commit
    ins(Date(2026, 11, 25), 1, "entsoe", ["GR"], nothing)                   # other track
    ins(Date(2026, 11, 25), 1, "weather", ["HU"], nothing; retro=true)      # retro rows never count
    ins(Date(2026, 11, 28), 1, "entsoe+carry", ["GR", "RS"], 3)             # a carried lead-1 day (provisional)
    x("INSERT INTO simulations.transfer_ops VALUES (1, 'forecast_slice', '{}', now(), now(), 'ok'), (2, 'forecast_slice', '{}', now(), NULL, NULL)")
    x("""INSERT INTO simulations.transfer_ops VALUES (3, 'forecast_slice',
         '{"provisional":[{"reason":"carry","zone":"RS","feed":"load","utc_day":"2026-11-28","from":"2026-11-26"}]}', now(), now(), 'ok')""")
    # the network provisional: the morning slice of 29 Nov (provisional, no data retry), and 30 Nov replaced by a plain
    # lead1-slot write (op 5 names what it replaced)
    ins(Date(2026, 11, 29), 1, "weather+network", ["GR", "FI"], 4)
    ins(Date(2026, 11, 30), 1, "weather", ["GR", "FI", "SE1"], 5)
    x("""INSERT INTO simulations.transfer_ops VALUES (4, 'forecast_slice',
         '{"provisional":[{"reason":"network","utc_day":"2026-11-29","links":84,"links_prev_day":108,"jao_ready":false,"jao":"nordic 0/22 h"}],"replaces":[]}', now(), now(), 'ok'),
         (5, 'forecast_slice', '{"provisional":[],"replaces":["weather+network"]}', now(), now(), 'ok')""")
    DBInterface.close!(con); close(db)
end

jl = joinpath(Sys.BINDIR, Base.julia_exename())
run_presence(mode, d1) = read(`$jl --startup-file=no --project=$(dirname(@__DIR__)) $(joinpath(@__DIR__, "..", "bin", "forecast_presence.jl")) --results-db $RES --input-mode $mode --lead1-date $d1 --out $(joinpath(TMP, "p-$mode-$d1.json")) --profile morning --dispatch-id ceres-123`, String)

@testset "forecast_presence: lead-1 from the results DB, transferred writes only" begin
    out = run_presence("weather", "2026-11-25")
    @test occursin("lead-1 2026-11-25 weather: PRESENT (72 rows, 3 zones)", out)
    @test occursin("NOT transferred: 1", out)
    p = JSON.parsefile(joinpath(TMP, "p-weather-2026-11-25.json"))
    @test p["dispatch_id"] == "ceres-123" && p["run_profile"] == "morning" && p["lead1"]["present"] == true
    src = Dict((s["market_date"], s["lead_days"]) => s["source"] for s in p["slices"])
    @test src[("2026-11-25", 1)] == "transferred" && src[("2026-11-26", 2)] == "seeded" &&
          src[("2026-11-27", 3)] == "not_transferred"
    @test all(startswith(s["input_mode"], "weather") for s in p["slices"])   # the track and its provisional twins
    # a day with only an untransferred write, and a track without lead 1, are MISSING
    @test occursin("MISSING", run_presence("weather", "2026-11-27"))
    out2 = run_presence("entsoe", "2026-11-25")
    @test occursin("PRESENT (24 rows, 1 zones)", out2)
    @test JSON.parsefile(joinpath(TMP, "p-entsoe-2026-11-25.json"))["lead1"]["provisional"] === nothing
    # a provisional (carried) lead-1 day is NOT present (the dispatcher keeps retrying) but is reported with reasons
    out3 = run_presence("entsoe", "2026-11-28")
    @test occursin("lead-1 2026-11-28 entsoe: MISSING | PROVISIONAL slice entsoe+carry (2 zones; carry RS load 2026-11-28←2026-11-26)", out3)
    c = JSON.parsefile(joinpath(TMP, "p-entsoe-2026-11-28.json"))["lead1"]
    @test c["present"] == false && c["provisional"]["zones"] == 2 && c["provisional"]["rows"] == 48
    @test c["provisional"]["input_mode"] == "entsoe+carry" && c["provisional"]["reasons"] == ["carry"]
    @test c["provisional"]["records"] == [Dict("reason" => "carry", "zone" => "RS", "feed" => "load",
                                               "utc_day" => "2026-11-28", "from" => "2026-11-26")]
    @test c["final"] == false && isempty(c["replaced"])
    # a network-only provisional lead-1 slice needs no data retry: present (the dispatcher stops), not final
    out4 = run_presence("weather", "2026-11-29")
    @test occursin("lead-1 2026-11-29 weather: PRESENT as provisional (no data retry; a later slot writes the plain slice) | " *
                   "PROVISIONAL slice weather+network (2 zones; network UTC 2026-11-29: 84/108 links, JAO not ready)", out4)
    n = JSON.parsefile(joinpath(TMP, "p-weather-2026-11-29.json"))["lead1"]
    @test n["present"] == true && n["final"] == false && n["provisional"]["reasons"] == ["network"]
    # the plain slice that replaced it: final, and `replaced` names the provisional mode (→ the postsim re-emission)
    out5 = run_presence("weather", "2026-11-30")
    @test occursin("PRESENT (72 rows, 3 zones) | replaced weather+network", out5)
    r = JSON.parsefile(joinpath(TMP, "p-weather-2026-11-30.json"))["lead1"]
    @test r["present"] && r["final"] && r["replaced"] == ["weather+network"] && r["provisional"] === nothing
    @test isempty(JSON.parsefile(joinpath(TMP, "p-weather-2026-11-25.json"))["lead1"]["replaced"])
end
