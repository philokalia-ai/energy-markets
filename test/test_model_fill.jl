# Model fill of a missing D-1 input (owner decision 2026-12-03, replay-1203 Q3; bin/daily_forecast.jl MODEL FILL).
# A zone whose D-1 load or wind/solar forecast is missing/short on the entsoe track's lead-1 day takes the weather
# track's own model prediction on each UTC day of the window where the feed is not complete, merged by the book
# only into the slots the TSO did not publish. The selection is pure; the plan, the hooks and the thermometer run
# against a tiny temp DuckDB with the model builders stubbed (no weather fetch). Own process:
#   julia --project=. test/test_model_fill.jl
using Test, Dates, DuckDB, DataFrames

const TMP = mktempdir()
const INPUTS = joinpath(TMP, "inputs.duckdb")
const D = Date(2026, 12, 1)            # the lead-1 market day; its window is UTC D-1 22:00 .. D 22:00
q15(d) = [DateTime(d) + Minute(15k) for k in 0:95]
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
    # RS load: UTC D-1 complete; nothing for UTC D → short in the window. (A partly published UTC day is completed
    # by get_loads itself — absent slots take the latest same-time value — so the fill matters for missing days.)
    for t in q15(D - Day(1)); ins_load("RS", t, 4000.0); end
    # HU load: complete every day (never short)
    for d in (D - Day(3)):Day(1):D, t in q15(d); ins_load("HU", t, 3000.0); end
    # RS RES: hourly Solar + Wind Onshore complete on D-2, nothing after (the RES baseline requires it)
    for h in 0:23
        ins_res("RS", DateTime(D - Day(2)) + Hour(h), "Solar", 10.0h)
        ins_res("RS", DateTime(D - Day(2)) + Hour(h), "Wind Onshore", 500.0 + h)
    end
    DBInterface.close!(con); close(db)
end
ENV["EUPHEMIA_DATA_STORE"] = "duckdb"; ENV["EUPHEMIA_DUCKDB_PATH"] = INPUTS; ENV["EUPHEMIA_DUCKDB_READONLY"] = "true"
ENV["EUPHEMIA_FORECAST_NO_AUTORUN"] = "1"; ENV["INPUT_MODE"] = "entsoe"; ENV["EUPHEMIA_ML_INPUTS"] = "off"
using Euphemia
const MOB = Euphemia.MeritOrderBook
include(joinpath(@__DIR__, "..", "bin", "daily_forecast.jl"))

hours(u) = [DateTime(u) + Hour(h) for h in 0:23]
mload(t) = 5000.0 + hour(t)                       # the model load
mres(t) = 700.0 + hour(t)                         # the model wind+solar
msol(t) = 6 <= hour(t) <= 15 ? 50.0 : 0.0         # its solar part
# stubbed builders (same signatures as the originals): the model covers RS and HU on both UTC days, ME never
const CALLS = Any[]
load_load_models() = Dict("zones" => Dict())
function build_load_fills(pack, zones_to_fill::Vector{String}, first_utc::Date, last_utc::Date,
                          candidates::AbstractSet{Date}; asof::Date=Date(now(UTC)), fixed_lag=nothing)
    push!(CALLS, (:load, zones_to_fill, first_utc, last_utc, asof))
    Dict(z => Dict(t => mload(t) for u in first_utc:Day(1):last_utc for t in hours(u)) for z in zones_to_fill if z != "ME")
end
function build_weather_predictions(first_utc_day::Date, last_utc_day::Date, candidates::AbstractSet{Date};
                                   asof::Date=Date(now(UTC)), fixed_lag=nothing, solar_out=nothing,
                                   zones::Vector{String}=ZONES)
    push!(CALLS, (:res, zones, first_utc_day, last_utc_day, asof))
    out = Dict(z => Dict(t => mres(t) for u in first_utc_day:Day(1):last_utc_day for t in hours(u)) for z in zones)
    solar_out === nothing || for z in zones
        solar_out[z] = Dict(t => msol(t) for u in first_utc_day:Day(1):last_utc_day for t in hours(u))
    end
    return out
end

@testset "model fill selection: the incomplete UTC days of the window, all 24 hours predicted" begin
    full = Dict(z => Dict(t => 1.0 for u in (D - Day(1), D) for t in hours(u)) for z in ("RS", "HU"))
    half = Dict("RS" => Dict(t => 1.0 for t in hours(D)[1:12]))
    comp = Dict("load" => Dict("RS" => Set([D - Day(1)]), "HU" => Set{Date}()))
    fills, unf = model_fill_select(D, [("RS", "load"), ("HU", "load"), ("ME", "load")], comp, Dict("load" => full))
    @test [(f.zone, f.utc_day) for f in fills] == [("RS", D), ("HU", D - Day(1)), ("HU", D)]   # RS's D-1 is complete
    @test unf == [("ME", "load")]                                                            # no prediction at all
    fills, unf = model_fill_select(D, [("RS", "load")], Dict("load" => Dict("RS" => Set{Date}())), Dict("load" => half))
    @test isempty(fills) && unf == [("RS", "load")]                                           # a partial prediction
end

@testset "model fill from the store: plan, hooks, records, thermometer" begin
    empty!(CALLS)
    short = [("RS", "load"), ("RS", "wind/solar"), ("ME", "load")]
    fills, unf, preds = model_fill_plan(D, short; asof=D - Day(1))
    @test unf == [("ME", "load")]
    @test Set((f.zone, f.feed, f.utc_day) for f in fills) ==
          Set([("RS", "load", D), ("RS", "wind/solar", D - Day(1)), ("RS", "wind/solar", D)])   # RS load D-1 complete
    # the builders predict only the short zones, over the window's UTC days, at the run's vintage
    @test (:load, ["ME", "RS"], D - Day(1), D, D - Day(1)) in CALLS && (:res, ["RS"], D - Day(1), D, D - Day(1)) in CALLS
    filter!(f -> f.zone != "ME", fills)
    scen, recs = model_fill_inputs(fills, preds)
    @test collect(keys(scen)) == ["RS"] && length(recs) == 3
    @test Dict{String,Any}("reason" => "model", "zone" => "RS", "feed" => "load", "utc_day" => string(D)) in recs
    sc = scen["RS"]
    @test sc.load_fill("RS", D - Day(1)) === nothing                    # a complete UTC day is left alone
    @test sc.load_fill("RS", D)["$(Dates.format(D, "yyyymmdd"))-1300"] == mload(DateTime(D) + Hour(13))
    rows = sc.res_fill("RS", D)
    @test (Dates.format(DateTime(D) + Hour(9), "yyyymmdd-HHMM"), 50.0, "Solar") in rows   # solar kept typed
    @test sum(r[2] for r in rows if startswith(r[1], Dates.format(DateTime(D) + Hour(9), "yyyymmdd-HH"))) == mres(DateTime(D) + Hour(9))
    # the book merges them only into the slots the TSO did not publish: none on UTC D, all 96 on D-1
    @test isempty(Euphemia.get_loads("RS", D))
    loads = Euphemia.get_loads("RS", D - Day(1))
    @test length(loads) == 96 && MOB._merge_load_fill!(loads, sc.load_fill("RS", D) |>
          d -> Dict(replace(k, Dates.format(D, "yyyymmdd") => Dates.format(D - Day(1), "yyyymmdd")) => v for (k, v) in d),
          "RS") == 0 && all(l.value == 4000.0 for l in loads)
    # the :v3 thermometer reads the merged load of the filled UTC day (all model hours on D)
    @test MOB._thermometer_override("RS", D) == [mload(DateTime(D) + Hour(h)) for h in 0:23]
    @test MOB._thermometer_override("RS", D - Day(1)) === nothing && MOB._thermometer_override("HU", D) === nothing
    MOB.clear_thermometer_overrides!()
    # the RES baseline looks back RES_BASELINE_DAYS realized days: RS had wind/solar on D-2 only, so a
    # one-day baseline (D-1) would not require it — and the day would clear RS at zero wind/solar
    @test !("RS" in res_forecast_zones(athens_market_day_window(D - Day(1))..., ZONES))
    @test "RS" in res_baseline_zones(D - Day(1)) && !("RS" in res_baseline_zones(D - Day(1) + Day(RES_BASELINE_DAYS + 1)))
end

@testset "the gate and the mode with model-filled zones" begin
    ok, reason = eligibility_verdict(["RS", "HU"], Dict("RS" => 12, "HU" => 24), Set(["RS"]), Set{String}(), 10;
                                     load_model_zones=Set(["RS"]), res_model_zones=Set(["RS"]))
    @test ok && occursin("load model-filled: RS", reason) && occursin("wind/solar model-filled: RS", reason)
    @test "model" in PROVISIONAL_REASONS && !("carry" in PROVISIONAL_REASONS)
    @test provisional_mode("entsoe", ["model"]) == "entsoe+model"
end
