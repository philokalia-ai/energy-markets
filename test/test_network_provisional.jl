# The NETWORK provisional (replay-1126 Q4; bin/daily_forecast.jl NETWORK): an early (morning) lead-1 weather slice
# is 'weather+network' while the delivery UTC day's network is incomplete at issue — JAO not ready for it
# (jao_day_ready) or fewer published in-footprint links than the UTC day before. The rule and the store-backed
# state against a tiny temp DuckDB. Own process:
#   julia --project=. test/test_network_provisional.jl
using Test, Dates, DuckDB, DataFrames

const TMP = mktempdir()
const INPUTS = joinpath(TMP, "inputs.duckdb")
const D = Date(2026, 12, 1)            # a market day; UTC D-1 (30 Nov) is complete, UTC D is not
let db = DuckDB.DB(INPUTS); con = DBInterface.connect(db); x(s, a=Any[]) = DBInterface.execute(con, s, a)
    x("CREATE SCHEMA entsoe"); x("CREATE SCHEMA jao"); x("CREATE SCHEMA simulations")
    for t in ("offered_transfer_capacities_implicit", "offered_transfer_capacities_explicit")
        x("""CREATE TABLE entsoe.$t (date_time_utc TIMESTAMP, out_map_code VARCHAR, in_map_code VARCHAR,
             contract_type VARCHAR, capacity_mw DOUBLE, update_time_utc TIMESTAMP)""")
    end
    x("""CREATE TABLE jao.max_exchanges (date_time_utc TIMESTAMP, ccr VARCHAR, border_from VARCHAR, border_to VARCHAR,
         max_exchange_mw DOUBLE, last_modified_utc TIMESTAMP)""")
    x("""CREATE TABLE simulations.forecast_prices (market_date DATE, date_time_utc TIMESTAMP, bidding_zone VARCHAR,
         price_eur_mwh DOUBLE, lead_days INTEGER, input_mode VARCHAR, is_retro BOOLEAN)""")
    atc(s, d, u; ct="Day-ahead", tbl="implicit") =
        for h in 0:23
            x("INSERT INTO entsoe.offered_transfer_capacities_$tbl VALUES (?, ?, ?, ?, 500.0, ?)",
              Any[DateTime(u) + Hour(h), s, d, ct, DateTime(u) - Day(1)])
        end
    jao(u, hours) = for h in hours, (a, b) in (("FI", "SE1"), ("SE1", "FI"))
        x("INSERT INTO jao.max_exchanges VALUES (?, 'nordic', ?, ?, 1200.0, ?)", Any[DateTime(u) + Hour(h), a, b, DateTime(u)])
    end
    # UTC 30 Nov (complete): EE<->FI, EE<->LV Day-ahead ATC, JAO FI<->SE1 every hour → 6 links
    for (s, d) in (("EE", "FI"), ("FI", "EE"), ("EE", "LV"), ("LV", "EE")); atc(s, d, D - Day(1)); end
    jao(D - Day(1), 0:23)
    # UTC 1 Dec (the morning state): only EE<->FI Day-ahead (published two days ahead), an Intraday EE->LV row
    # (never a published Day-ahead capacity), an explicit LV->EE Day-ahead row, JAO for 2 hours only
    for (s, d) in (("EE", "FI"), ("FI", "EE")); atc(s, d, D); end
    atc("EE", "LV", D; ct="Intraday"); atc("LV", "EE", D; tbl="explicit")
    jao(D, 0:1)
    # UTC 2 Dec (complete again): all four ATC links + JAO every hour
    for (s, d) in (("EE", "FI"), ("FI", "EE"), ("EE", "LV"), ("LV", "EE")); atc(s, d, D + Day(1)); end
    jao(D + Day(1), 0:23)
    # a provisional twin and a plain slice of other days, for existing_provisional_modes
    x("INSERT INTO simulations.forecast_prices VALUES (?, ?, 'FI', 1.0, 1, 'weather+network', false)", Any[D, DateTime(D)])
    x("INSERT INTO simulations.forecast_prices VALUES (?, ?, 'FI', 1.0, 1, 'weather', false)", Any[D + Day(1), DateTime(D + Day(1))])
    x("INSERT INTO simulations.forecast_prices VALUES (?, ?, 'FI', 1.0, 1, 'weather+network', true)", Any[D + Day(1), DateTime(D + Day(1))])
    DBInterface.close!(con); close(db)
end
ENV["EUPHEMIA_DATA_STORE"] = "duckdb"; ENV["EUPHEMIA_DUCKDB_PATH"] = INPUTS; ENV["EUPHEMIA_DUCKDB_READONLY"] = "true"
ENV["EUPHEMIA_FORECAST_NO_AUTORUN"] = "1"; ENV["INPUT_MODE"] = "weather"; ENV["ZONES"] = "EE,FI,LV,SE1"
ENV["EUPHEMIA_LEAD1_EARLY"] = "true"
using Euphemia
include(joinpath(@__DIR__, "..", "bin", "daily_forecast.jl"))

@testset "network provisional: the rule, the deadline, the reasons" begin
    @test network_incomplete(84, 108, true) && network_incomplete(108, 108, false) && network_incomplete(3, 108, false)
    @test !network_incomplete(108, 108, true) && !network_incomplete(109, 108, true)
    @test LEAD1_EARLY && "network" in PROVISIONAL_REASONS && provisional_mode("weather", ["network"]) == "weather+network"
    # finality = the postsim overlay's gate (bin/emit_tsfm_overlay.py gate_utc): D-1 12:00 Brussels
    @test provisional_deadline(D) == DateTime(2026, 11, 30, 11)                 # winter: 11:00 UTC
    @test provisional_deadline(Date(2026, 7, 15)) == DateTime(2026, 7, 14, 10)  # summer: 10:00 UTC
end

@testset "network state from the store: published links and JAO, before any fallback" begin
    @test published_links(D - Day(1), ZONES) == 6
    @test published_links(D, ZONES) == 5                  # EE<->FI + explicit LV->EE + JAO FI<->SE1; not Intraday EE->LV
    @test published_links(D, ["EE", "FI"]) == 2           # footprint-internal pairs only
    s = network_state(D, athens_market_day_window(D)[2])
    @test s["reason"] == "network" && s["utc_day"] == "2026-12-01" && s["incomplete"]
    @test s["links"] == 5 && s["links_prev_day"] == 6 && !s["jao_ready"] && occursin("nordic 2/22 h", s["jao"])
    s2 = network_state(D + Day(1), athens_market_day_window(D + Day(1))[2])
    @test !s2["incomplete"] && s2["jao_ready"] && s2["links"] == 6 && s2["links_prev_day"] == 5
    # the provisional twins of a slice (live only)
    @test existing_provisional_modes(D, 1, "weather") == ["weather+network"]
    @test isempty(existing_provisional_modes(D + Day(1), 1, "weather"))
end
