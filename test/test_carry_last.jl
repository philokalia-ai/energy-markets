# Carry of the last known value (owner decision 2026-12-01; bin/daily_forecast.jl CARRY,
# src/merit_order/book_build.jl _merge_load_carry! / _merge_res_carry!). A zone whose D-1 load or
# wind/solar forecast is missing/short on the entsoe track's lead-1 day takes, per UTC day, the most
# recent earlier complete UTC day, slot for slot by time of day, only in the slots the TSO did not
# publish. DB-free merge tests + the plan/series/hooks against a tiny temp DuckDB. Own process:
#   julia --project=. test/test_carry_last.jl
using Test, Dates, DuckDB, DataFrames

const TMP = mktempdir()
const INPUTS = joinpath(TMP, "inputs.duckdb")
const D = Date(2026, 12, 1)            # the lead-1 market day; its window is UTC D-1 22:00 .. D 22:00
q15(d) = [DateTime(d) + Minute(15k) for k in 0:95]
ld(t) = 5000.0 + 10 * hour(t) + minute(t) / 15                 # distinct per quarter
let db = DuckDB.DB(INPUTS); con = DBInterface.connect(db); x(s, a=Any[]) = DBInterface.execute(con, s, a)
    x("CREATE SCHEMA entsoe")
    x("""CREATE TABLE entsoe.day_ahead_total_load_forecast (date_time_utc TIMESTAMP, resolution_code VARCHAR,
         area_map_code VARCHAR, area_type_code VARCHAR, total_load_mw DOUBLE, update_time_utc TIMESTAMP)""")
    x("""CREATE TABLE entsoe.generation_forecasts_for_wind_and_solar (date_time_utc TIMESTAMP, resolution_code VARCHAR,
         area_map_code VARCHAR, area_type_code VARCHAR, production_type VARCHAR,
         day_ahead_generation_forecast_mw DOUBLE)""")
    ins_load(z, t, v) = x("INSERT INTO entsoe.day_ahead_total_load_forecast VALUES (?, 'PT15M', ?, 'BZN', ?, ?)",
                          Any[t, z, v, t - Day(1)])
    ins_res(z, t, p, v) = x("INSERT INTO entsoe.generation_forecasts_for_wind_and_solar VALUES (?, 'PT60M', ?, 'BZN', ?, ?)",
                            Any[t, z, p, v])
    # RS load: complete on D-5 .. D-3 (D-3 is the latest complete day); D-2 short (10 h); nothing for D-1 / D
    for d in (D - Day(5)):Day(1):(D - Day(3)), t in q15(d)
        ins_load("RS", t, ld(t) + (d == D - Day(3) ? 1000 : 0))
    end
    for t in q15(D - Day(2))[1:40]; ins_load("RS", t, 1.0); end
    # HU load: complete every day (never short)
    for d in (D - Day(5)):Day(1):D, t in q15(d); ins_load("HU", t, 3000.0); end
    # RS RES: hourly Solar + Wind Onshore complete on D-2, nothing after
    for h in 0:23
        ins_res("RS", DateTime(D - Day(2)) + Hour(h), "Solar", 10.0h)
        ins_res("RS", DateTime(D - Day(2)) + Hour(h), "Wind Onshore", 500.0 + h)
    end
    # ME: load published 40 days ago only — beyond the 28-day lookback
    for t in q15(D - Day(40)); ins_load("ME", t, 1.0); end
    DBInterface.close!(con); close(db)
end
ENV["EUPHEMIA_DATA_STORE"] = "duckdb"; ENV["EUPHEMIA_DUCKDB_PATH"] = INPUTS; ENV["EUPHEMIA_DUCKDB_READONLY"] = "true"
ENV["EUPHEMIA_FORECAST_NO_AUTORUN"] = "1"; ENV["INPUT_MODE"] = "entsoe"
using Euphemia
const MOB = Euphemia.MeritOrderBook
include(joinpath(@__DIR__, "..", "bin", "daily_forecast.jl"))

slot(d, h, m) = Dates.format(DateTime(d) + Hour(h) + Minute(m), "yyyymmdd-HHMM")
cs(src_min, vals; key="") = Euphemia.CarriedSeries(D - Day(3), Dict(key => src_min), Dict(key => vals))

@testset "carry merge: slot for slot, resolution-aware, never over a published slot" begin
    qv = Dict(Time(0) + Minute(15k) => 100.0 + k for k in 0:95)          # a quarter source
    hv = Dict(Time(h) => 1000.0 + h for h in 0:23)                        # an hourly source
    # nothing published: the series takes the source's resolution, every slot
    l = Load[]
    @test MOB._merge_load_carry!(l, cs(15, qv), "RS", D) == 96
    @test all(x.resolution_code == "PT15M" for x in l) && l[2].timeslot == slot(D, 0, 15) && l[2].value == 101.0
    # quarter series, hours 00-11 published: the source fills 12-23 only, the published quarters untouched
    l = [Load(slot(D, h, m), "PT15M", "RS", -1.0) for h in 0:11 for m in (0, 15, 30, 45)]
    @test MOB._merge_load_carry!(l, cs(60, hv), "RS", D) == 48                    # coarser source replicated
    @test count(x -> x.value == -1.0, l) == 48 && all(x.value == 1013.0 for x in l if startswith(x.timeslot, slot(D, 13, 0)[1:11]))
    # hourly series with 12 published hours, quarter source: averaged into the hour
    l = [Load(slot(D, h, 0), "PT60M", "RS", -1.0) for h in 0:11]
    @test MOB._merge_load_carry!(l, cs(15, qv), "RS", D) == 12
    @test only(x.value for x in l if x.timeslot == slot(D, 12, 0)) == 100.0 + (48 + 49 + 50 + 51) / 4
    @test all(x.resolution_code == "PT60M" for x in l)
    # a full published day: nothing added (inert)
    l = [Load(slot(D, h, 0), "PT60M", "RS", 7.0) for h in 0:23]
    @test MOB._merge_load_carry!(l, cs(15, qv), "RS", D) == 0 && all(x.value == 7.0 for x in l)

    # RES per production type: Solar published, Wind Onshore missing → only wind added, types kept
    r = [RenewablesGenerationForecast(slot(D, h, 0), "PT60M", "RS", "Solar", 5.0) for h in 0:23]
    c = Euphemia.CarriedSeries(D - Day(2), Dict("Solar" => 60, "Wind Onshore" => 60),
                               Dict("Solar" => Dict(Time(h) => 99.0 for h in 0:23),
                                    "Wind Onshore" => Dict(Time(h) => 500.0 + h for h in 0:23)))
    @test MOB._merge_res_carry!(r, c, "RS", D) == 24
    @test all(x.aggregated_generation_forecast == 5.0 for x in r if x.production_type == "Solar")
    @test sort([x.aggregated_generation_forecast for x in r if x.production_type == "Wind Onshore"]) == [500.0 + h for h in 0:23]
    @test !any(x.production_type == "WeatherFill" for x in r)
end

@testset "carry plan: most recent complete UTC day, ≤ $(CARRY_MAX_BACK_DAYS) days, per window UTC day" begin
    @test carry_source(Set([D - Day(3), D - Day(5)]), D) == D - Day(3)
    @test carry_source(Set([D - Day(29)]), D) === nothing
    comp = Dict("load" => Dict("RS" => Set([D - Day(3)]), "HU" => Set([D - Day(1)])))
    carries, unc = carry_plan(D, [("RS", "load"), ("HU", "load"), ("ME", "load")], comp)
    @test [(c.zone, c.utc_day, c.from) for c in carries] ==
          [("RS", D - Day(1), D - Day(3)), ("RS", D, D - Day(3)), ("HU", D, D - Day(1))]   # HU's D-1 is complete
    @test unc == [("ME", "load")]
end

@testset "carry from the store: complete days, the readers' series, the book hooks" begin
    zones = ["RS", "HU", "ME"]
    comp = feed_complete_days("load", zones, D - Day(1 + CARRY_MAX_BACK_DAYS), D)
    @test comp["RS"] == Set([D - Day(5), D - Day(4), D - Day(3)]) && D in comp["HU"] && isempty(comp["ME"])
    rcomp = feed_complete_days("wind/solar", ["RS"], D - Day(1 + CARRY_MAX_BACK_DAYS), D)
    @test rcomp["RS"] == Set([D - Day(2)])
    carries, unc = carry_plan(D, [("RS", "load"), ("RS", "wind/solar"), ("ME", "load")],
                              Dict("load" => comp, "wind/solar" => rcomp))
    @test unc == [("ME", "load")]
    @test Set((c.feed, c.utc_day, c.from) for c in carries) ==
          Set([("load", D - Day(1), D - Day(3)), ("load", D, D - Day(3)),
               ("wind/solar", D - Day(1), D - Day(2)), ("wind/solar", D, D - Day(2))])
    s = carried_series("RS", "load", D - Day(3))
    @test s.res_min == Dict("" => 15) && s.values[""][Time(12, 15)] == ld(DateTime(D, Time(12, 15))) + 1000
    scen, recs = carry_inputs(carries)
    @test collect(keys(scen)) == ["RS"] && length(recs) == 4
    @test recs[1] == Dict{String,Any}("reason" => "carry", "zone" => "RS", "feed" => "load", "utc_day" => string(D - Day(1)),
                                      "from" => string(D - Day(3)))
    sc = scen["RS"]
    @test sc.load_fill("RS", D) isa Euphemia.CarriedSeries && sc.load_fill("RS", D).from == D - Day(3)
    @test sc.load_fill("RS", D + Day(1)) === nothing                  # only the carried UTC days
    @test sc.res_fill("RS", D).values["Wind Onshore"][Time(7)] == 507.0
    # the :v3 thermometer reads the carried load for the carried (zone, UTC day)
    @test MOB._thermometer_override("RS", D) == [ld(DateTime(D) + Hour(h)) + 1000 + 1.5 for h in 0:23]
    @test MOB._thermometer_override("HU", D) === nothing
    MOB.clear_thermometer_overrides!()
    # the RES baseline looks back RES_BASELINE_DAYS realized days: RS had wind/solar on D-2 only, so a
    # one-day baseline (D-1) would not require it — and the day would clear RS at zero wind/solar
    @test !("RS" in res_forecast_zones(athens_market_day_window(D - Day(1))..., ZONES))
    @test "RS" in res_baseline_zones(D - Day(1)) && !("RS" in res_baseline_zones(D - Day(1) + Day(RES_BASELINE_DAYS + 1)))
end
