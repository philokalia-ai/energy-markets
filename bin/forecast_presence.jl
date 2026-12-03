#!/usr/bin/env julia
# forecast_presence.jl — what a daily-forecast run left in Postgres, read from its run-local results DuckDB only
# (no Postgres access): ceres' retry loop dispatches daily-forecast.yml once per attempt and decides from this
# artifact whether the lead-1 slice exists, instead of querying Postgres.
#
# A slice counts as present when its rows are in the results DB and either came from the fill's seed (they were
# in Postgres at fill time) or were written by an op of this run that the transfer applied (transfer_ops.done_at
# set: marked only after the Postgres commit). A write whose transfer did not commit is reported, not counted.
#
# PROVISIONAL slices (bin/daily_forecast.jl PROVISIONAL_REASONS): `lead1.final` counts only the plain `MODE`
# slice. A provisional lead-1 slice (`MODE+<reason>…`) is reported under `lead1.provisional` — its reasons, and its
# records when this run wrote it (they live in its transfer op). `lead1.present` is what the dispatcher (ceres
# em_forecast_loop.sh) acts on — "no data retry needed": the plain slice, or a provisional slice none of whose
# reasons a data retry can fix (DATA_RETRY_REASONS):
#   - model (`entsoe+model`: a zone's missing D-1 feed filled with the weather model's prediction): present stays
#     false, so the dispatcher keeps re-pulling the D-1 feeds and retrying exactly as for a missing day; the
#     provisional slice stands if they never arrive (also `carry`, the reason of slices written before the model
#     fill replaced the carry of the last known value);
#   - network (`weather+network`: the morning slice cleared while the delivery day's network was incomplete):
#     present is true. The lead1 profile's 08:55/09:55 slots (which pull JAO) write the plain slice; the
#     dispatcher's re-pulls (ATC, load, wind/solar — not JAO) would only rewrite the provisional slice.
# `lead1.replaced`: the provisional modes this run's plain lead-1 write dropped (transferred ops only); the
# workflow re-emits the postsim Timestral overlay when it is non-empty.
#
# usage: julia --project=. bin/forecast_presence.jl --results-db PATH --input-mode MODE --lead1-date YYYY-MM-DD
#                                                   --out presence.json [--profile P] [--dispatch-id ID]
# Prints one summary line (also for $GITHUB_STEP_SUMMARY) and writes the JSON:
#   {dispatch_id, run_profile, input_mode, lead1_date,
#    lead1: {present, final, rows, zones, replaced: [mode, ...],
#            provisional: {input_mode, rows, zones, reasons, records: [{reason, ...}]} | null},
#    slices: [{market_date, lead_days, input_mode, rows, zones, source: seeded|transferred|not_transferred}]}
using DuckDB, DataFrames, Dates, JSON

"Provisional reasons a data retry by the dispatcher (re-pulling the D-1 feeds) can fix; any other reason is owned
by a later slot (network: the lead1 profile) and needs no retry."
const DATA_RETRY_REASONS = ("model", "carry")

function parse_cli(argv)
    o = Dict{String,String}("profile" => "", "dispatch-id" => "")
    i = 1
    while i <= length(argv)
        startswith(argv[i], "--") || error("unexpected argument $(argv[i])")
        o[argv[i][3:end]] = argv[i+1]; i += 2
    end
    for k in ("results-db", "input-mode", "lead1-date", "out")
        haskey(o, k) || error("--$k is required")
    end
    return o
end

q(con, sql, args=Any[]) = DataFrame(isempty(args) ? DBInterface.execute(con, sql) :
                                    DBInterface.execute(DBInterface.prepare(con, sql), args))

"""Per (market_date, lead_days, input_mode) slice from `lead1_date` on: rows/zones and where they come from."""
function presence(path::AbstractString, input_mode::AbstractString, lead1_date::Date)
    con = DBInterface.connect(DuckDB.DB, ":memory:")
    try
        DBInterface.execute(con, "ATTACH '$(replace(path, "'" => "''"))' AS r (READ_ONLY)")
        has_ops = !isempty(q(con, "SELECT 1 FROM information_schema.tables WHERE table_catalog = 'r' " *
                                  "AND table_schema = 'simulations' AND table_name = 'transfer_ops'"))
        done = has_ops ? "LEFT JOIN r.simulations.transfer_ops o ON o.op_id = f.transfer_op_id" :
                         "LEFT JOIN (SELECT NULL::BIGINT AS op_id, NULL::TIMESTAMP AS done_at) o ON false"
        df = q(con, """
            SELECT f.market_date, f.lead_days, f.input_mode,
                   CASE WHEN f.transfer_op_id IS NULL THEN 'seeded'
                        WHEN o.done_at IS NOT NULL THEN 'transferred' ELSE 'not_transferred' END AS source,
                   COUNT(*) AS rows, COUNT(DISTINCT f.bidding_zone) AS zones
            FROM r.simulations.forecast_prices f $done
            WHERE f.market_date >= \$1 AND f.is_retro = false AND f.input_mode LIKE \$2 || '%'
            GROUP BY ALL ORDER BY ALL""", Any[lead1_date, input_mode])
        return df
    finally
        DBInterface.close!(con)
    end
end

"""The provisional modes dropped by this run's TRANSFERRED ops that wrote the plain `mode` slice of `d1` lead 1."""
function replaced_modes(path::AbstractString, mode::AbstractString, d1::Date)
    con = DBInterface.connect(DuckDB.DB, ":memory:")
    try
        DBInterface.execute(con, "ATTACH '$(replace(path, "'" => "''"))' AS r (READ_ONLY)")
        isempty(q(con, "SELECT 1 FROM information_schema.tables WHERE table_catalog = 'r' " *
                       "AND table_schema = 'simulations' AND table_name = 'transfer_ops'")) && return String[]
        ops = q(con, """
            SELECT DISTINCT o.params FROM r.simulations.forecast_prices f
            JOIN r.simulations.transfer_ops o ON o.op_id = f.transfer_op_id
            WHERE f.market_date = \$1 AND f.lead_days = 1 AND f.input_mode = \$2 AND f.is_retro = false
              AND o.done_at IS NOT NULL""", Any[d1, mode])
        out = Set{String}()
        for p in ops.params
            union!(out, String.(get(JSON.parse(String(p)), "replaces", Any[])))
        end
        return sort(collect(out))
    finally
        DBInterface.close!(con)
    end
end

"""The provisional records (each with a "reason") of the ops that wrote the `pmode` slice of `d1` lead 1 in this
results DB (empty when the slice was seeded from Postgres: the records travel with the writing run's op only)."""
function provisional_records(path::AbstractString, pmode::AbstractString, d1::Date)
    con = DBInterface.connect(DuckDB.DB, ":memory:")
    try
        DBInterface.execute(con, "ATTACH '$(replace(path, "'" => "''"))' AS r (READ_ONLY)")
        isempty(q(con, "SELECT 1 FROM information_schema.tables WHERE table_catalog = 'r' " *
                       "AND table_schema = 'simulations' AND table_name = 'transfer_ops'")) && return Any[]
        ops = q(con, """
            SELECT DISTINCT o.params FROM r.simulations.forecast_prices f
            JOIN r.simulations.transfer_ops o ON o.op_id = f.transfer_op_id
            WHERE f.market_date = \$1 AND f.lead_days = 1 AND f.input_mode = \$2 AND f.is_retro = false""",
            Any[d1, pmode])
        out = Any[]
        for p in ops.params
            append!(out, get(JSON.parse(String(p)), "provisional", Any[]))
        end
        return out
    finally
        DBInterface.close!(con)
    end
end

function main()
    o = parse_cli(ARGS)
    d1 = Date(o["lead1-date"]); mode = o["input-mode"]
    df = presence(o["results-db"], mode, d1)
    l1 = df[(df.market_date .== d1) .& (df.lead_days .== 1) .& (df.input_mode .== mode) .& (df.source .!= "not_transferred"), :]
    lp = df[(df.market_date .== d1) .& (df.lead_days .== 1) .& startswith.(df.input_mode, mode * "+") .&
            (df.source .!= "not_transferred"), :]
    provisional = nothing
    if nrow(lp) > 0 && sum(lp.rows) > 0
        pmode = String(lp.input_mode[argmax(lp.rows)])
        provisional = Dict("input_mode" => pmode, "rows" => Int(sum(lp.rows)), "zones" => Int(maximum(lp.zones)),
                           "reasons" => split(pmode, "+")[2:end],
                           "records" => provisional_records(o["results-db"], pmode, d1))
    end
    final = nrow(l1) > 0 && sum(l1.rows) > 0
    no_retry = provisional !== nothing && !any(in(DATA_RETRY_REASONS), provisional["reasons"])
    lead1 = Dict("present" => final || no_retry, "final" => final,
                 "rows" => isempty(l1) ? 0 : Int(sum(l1.rows)), "zones" => isempty(l1) ? 0 : Int(maximum(l1.zones)),
                 "replaced" => final ? replaced_modes(o["results-db"], mode, d1) : String[],
                 "provisional" => provisional)
    out = Dict("dispatch_id" => o["dispatch-id"], "run_profile" => o["profile"], "input_mode" => mode,
               "lead1_date" => string(d1), "lead1" => lead1,
               "slices" => [Dict("market_date" => string(r.market_date), "lead_days" => Int(r.lead_days),
                                 "input_mode" => String(r.input_mode), "rows" => Int(r.rows), "zones" => Int(r.zones),
                                 "source" => String(r.source)) for r in eachrow(df)])
    open(o["out"], "w") do io; JSON.print(io, out, 2); end
    nt = count(==("not_transferred"), df.source)
    rtxt(r) = r["reason"] == "model" ? "model $(r["zone"]) $(r["feed"]) $(r["utc_day"])" :
              r["reason"] == "network" ? "network UTC $(r["utc_day"]): $(r["links"])/$(r["links_prev_day"]) links, " *
                                         "JAO $(r["jao_ready"] ? "ready" : "not ready")" : String(r["reason"])
    cnote = provisional === nothing ? "" :
        " | PROVISIONAL slice $(provisional["input_mode"]) ($(provisional["zones"]) zones" *
        (isempty(provisional["records"]) ? "" : "; " * join(rtxt.(provisional["records"]), ", ")) * ")"
    state = final ? "PRESENT ($(lead1["rows"]) rows, $(lead1["zones"]) zones)" :
            no_retry ? "PRESENT as provisional (no data retry; a later slot writes the plain slice)" : "MISSING"
    rnote = isempty(lead1["replaced"]) ? "" : " | replaced $(join(lead1["replaced"], ", "))"
    println("lead-1 $(d1) $(mode): ", state, cnote, rnote,
            " | slices this run transferred: ", count(==("transferred"), df.source),
            nt > 0 ? " | NOT transferred: $nt" : "")
end

abspath(PROGRAM_FILE) == @__FILE__() && main()
