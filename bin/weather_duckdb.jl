# Open-meteo answers from a local DuckDB of exported weather vintages (flag-gated, default off).
#
#   EUPHEMIA_WEATHER_DUCKDB=<path>   (unset/empty = HTTP, today's behaviour)
#
# When set, every open-meteo FORECAST-family request (`.../v1/forecast`: the live
# forecast API and the previous-runs API, local or public) made by the three weather
# fetchers (`fetch_weather` RES pack, `fetch_load_weather` load, `fetch_ml_res_weather`
# ML RES) is answered from that file instead of HTTP. The shim sits at the HTTP layer
# (`_openmeteo_get` / `_load_openmeteo_get` call `weather_duckdb_answer` first), parses
# the request URL and synthesizes the JSON open-meteo would have returned: same
# locations in request order (one object for one location, an array otherwise), the
# requested hours, the requested variable names (`_previous_dayN` suffix included),
# `null` where the exported instance had no value. No fetcher logic changes, so the
# parsed Dicts are identical to the HTTP path's whenever the file holds what the
# instance served (bin/export_weather_vintages.jl writes it from that instance).
#
# Fails loudly (error, never silent nulls) when the request needs a (cell, variable,
# day) the file does not cover, more than one model, or a non-UTC timezone. The ERA5
# archive (`/v1/archive`, load-model fitting) and any other URL pass through to HTTP.
#
# Layout (written by bin/export_weather_vintages.jl):
#   weather_vintages(lat DOUBLE, lon DOUBLE, var VARCHAR, time_utc TIMESTAMP, value DOUBLE)
#       non-null values only; `var` is the requested name, e.g. "temperature_2m_previous_day1"
#   weather_vintages_coverage(lat, lon, var, start_date DATE, end_date DATE)
#       the UTC days exported per cell × variable (an absent row inside a covered
#       range is a null the instance served)
#   weather_vintages_meta(key VARCHAR, value VARCHAR)   -- models, source URL
#
# The weather tape: every daily_forecast.jl run keeps each forecast-family answer it got over
# HTTP in this same layout, written at exit to weather-tape.duckdb next to its results DuckDB
# (weather_tape_file; in daily-forecast.yml run-local/weather-tape.duckdb, uploaded as the
# `weather-tape` artifact). A later re-run of that run (the daily shadow, bin/asof_replay.jl) is
# answered the very values it used: EUPHEMIA_WEATHER_DUCKDB=<the tape>. A run answered from a
# file (EUPHEMIA_WEATHER_DUCKDB) makes no HTTP request and so writes no tape. A tape already there
# (an earlier attempt in the same run dir) is merged into, the later answer winning. Recording
# never fails the run; what it could not record is logged, and the re-run then fails loudly on
# that request rather than fetch another vintage.
#
# Included from weather_vintage.jl (itself included more than once): plain function
# definitions and an isdefined-guarded global only, no consts.

using Dates, DuckDB, JSON   # `using DuckDB` also brings DBInterface into scope

"The EUPHEMIA_WEATHER_DUCKDB path, or \"\" (HTTP)."
weather_duckdb_path() = strip(get(ENV, "EUPHEMIA_WEATHER_DUCKDB", ""))

isdefined(@__MODULE__, :WEATHER_DUCKDB_STATE) ||
    global WEATHER_DUCKDB_STATE = Dict{String,Any}()   # path => (con, coverage, models)
isdefined(@__MODULE__, :WEATHER_DUCKDB_LOCK) || global WEATHER_DUCKDB_LOCK = ReentrantLock()

"""
    parse_openmeteo_request(url) -> NamedTuple or nothing

Split an open-meteo request URL into (base, path, lats, lons, latstr, lonstr, hourly,
models, start_date, end_date, timezone). `nothing` when the URL has no query. Pure.
"""
function parse_openmeteo_request(url::AbstractString)
    i = findfirst('?', url)
    i === nothing && return nothing
    base = url[1:prevind(url, i)]
    q = Dict{String,String}()
    for kv in split(url[nextind(url, i):end], '&'; keepempty=false)
        k, v = occursin('=', kv) ? split(kv, '='; limit=2) : (kv, "")
        q[String(k)] = String(v)
    end
    latstr = split(get(q, "latitude", ""), ','; keepempty=false)
    lonstr = split(get(q, "longitude", ""), ','; keepempty=false)
    return (base=base, path=String(last(split(base, "://"; limit=2))),
            latstr=String.(latstr), lonstr=String.(lonstr),
            lats=parse.(Float64, latstr), lons=parse.(Float64, lonstr),
            hourly=String.(split(get(q, "hourly", ""), ','; keepempty=false)),
            models=get(q, "models", ""), start_date=get(q, "start_date", ""),
            end_date=get(q, "end_date", ""), timezone=get(q, "timezone", ""))
end

"Whether `weather_duckdb_answer` serves this request (forecast family only). Pure."
is_openmeteo_forecast_request(req) =
    req !== nothing && endswith(req.base, "/v1/forecast")

_wx_num(io, x) = (x === nothing || !isfinite(x)) ? print(io, "null") : print(io, x)

"""
    synthesize_openmeteo_json(lats, lons, vars, hours, value) -> String

The open-meteo JSON body for these locations (request order; one object for one
location, an array otherwise), hourly `time` = `hours` (\"yyyy-mm-ddTHH:MM\") and one
array per name in `vars`; `value(k, var, hour)` returns a Float64 or `nothing` (→ null)
for location index `k`. Floats print in Julia's shortest round-trip form, so
JSON.parse returns the same Float64 that was stored. Pure.
"""
function synthesize_openmeteo_json(lats::AbstractVector, lons::AbstractVector,
                                   vars::AbstractVector, hours::AbstractVector, value)
    io = IOBuffer()
    n = length(lats)
    n > 1 && print(io, '[')
    tstr = join(("\"" * Dates.format(h, "yyyy-mm-ddTHH:MM") * "\"" for h in hours), ',')
    for k in 1:n
        k > 1 && print(io, ',')
        print(io, "{\"latitude\":", lats[k], ",\"longitude\":", lons[k],
              ",\"utc_offset_seconds\":0,\"timezone\":\"GMT\",\"hourly\":{\"time\":[", tstr, ']')
        for v in vars
            print(io, ",\"", v, "\":[")
            for (j, h) in enumerate(hours)
                j > 1 && print(io, ',')
                _wx_num(io, value(k, v, h))
            end
            print(io, ']')
        end
        print(io, "}}")
    end
    n > 1 && print(io, ']')
    return String(take!(io))
end

function _weather_duckdb_state(path::AbstractString)
    get!(WEATHER_DUCKDB_STATE, String(path)) do
        isfile(path) || error("EUPHEMIA_WEATHER_DUCKDB=$path: no such file")
        db = DuckDB.DB(String(path); readonly=true)
        con = DBInterface.connect(db)
        # many backfill workers each open the file: keep every reader's memory small
        # (`SET threads` is refused below the process's external Julia threads)
        DBInterface.execute(con, "SET memory_limit = '" *
            replace(get(ENV, "EUPHEMIA_WEATHER_DUCKDB_MEMORY", "1GB"), "'" => "") * "'")
        cov =Dict{Tuple{Float64,Float64,String},Vector{Tuple{Date,Date}}}()
        for r in Tables_rows(DBInterface.execute(con,
                "SELECT lat, lon, var, start_date, end_date FROM weather_vintages_coverage"))
            push!(get!(Vector{Tuple{Date,Date}}, cov, (Float64(r[1]), Float64(r[2]), String(r[3]))),
                  (Date(r[4]), Date(r[5])))
        end
        meta = Dict{String,String}(String(r[1]) => String(r[2]) for r in Tables_rows(
            DBInterface.execute(con, "SELECT key, value FROM weather_vintages_meta")))
        (con=con, coverage=cov, models=get(meta, "models", "gfs_seamless"))
    end
end

"Rows of a DuckDB result as tuples (no DataFrames dependency here)."
function Tables_rows(res)
    cols = DuckDB.Tables.columns(res)
    names_ = DuckDB.Tables.columnnames(cols)
    vecs = [DuckDB.Tables.getcolumn(cols, nm) for nm in names_]
    return [Tuple(v[i] for v in vecs) for i in 1:(isempty(vecs) ? 0 : length(vecs[1]))]
end

"True when `ranges` (inclusive Date pairs) cover every day of d0..d1. Pure."
function _wx_covers(ranges::AbstractVector, d0::Date, d1::Date)
    for d in d0:Day(1):d1
        any(r -> r[1] <= d <= r[2], ranges) || return false
    end
    return true
end

"""
    weather_duckdb_answer(url) -> String or nothing

`nothing` when EUPHEMIA_WEATHER_DUCKDB is unset or the URL is not an open-meteo
forecast-family request (the caller then does HTTP). Otherwise the synthesized
JSON body from the file, or an error when the file does not cover the request.
"""
function weather_duckdb_answer(url::AbstractString)
    path = weather_duckdb_path()
    isempty(path) && return nothing
    req = parse_openmeteo_request(url)
    is_openmeteo_forecast_request(req) || return nothing
    return lock(WEATHER_DUCKDB_LOCK) do
        st = _weather_duckdb_state(path)
        length(req.lats) == length(req.lons) && !isempty(req.lats) ||
            error("weather duckdb: bad latitude/longitude lists in $url")
        isempty(req.hourly) && error("weather duckdb: no hourly variables in $url")
        req.timezone in ("UTC", "GMT") || error("weather duckdb: timezone must be UTC (got '$(req.timezone)')")
        m = isempty(req.models) ? st.models : req.models
        m == st.models || error("weather duckdb: file holds models=$(st.models); request asks models=$m")
        all(v -> occursin(r"^[a-z0-9_]+$", v), req.hourly) || error("weather duckdb: bad variable list in $url")
        d0, d1 = Date(req.start_date), Date(req.end_date)
        d0 <= d1 || error("weather duckdb: start_date after end_date in $url")
        cells = collect(zip(req.lats, req.lons))
        for c in cells, v in req.hourly
            rs = get(st.coverage, (c[1], c[2], v), nothing)
            (rs !== nothing && _wx_covers(rs, d0, d1)) ||
                error("weather duckdb: $path does not cover $v at $(c) for $d0..$d1 " *
                      "(export it with bin/export_weather_vintages.jl, or unset EUPHEMIA_WEATHER_DUCKDB)")
        end
        hours = collect(DateTime(d0):Hour(1):DateTime(d1) + Hour(23))
        # Cell filter on the URL's own decimal strings, parsed by DuckDB's
        # correctly-rounded string→DOUBLE cast (= Julia's parse): exact equality.
        latin = join(("CAST('" * s * "' AS DOUBLE)" for s in unique(req.latstr)), ",")
        varin = join(("'" * v * "'" for v in req.hourly), ",")
        sql = """SELECT lat, lon, var, time_utc, value FROM weather_vintages
                 WHERE var IN ($varin) AND lat IN ($latin)
                   AND time_utc >= TIMESTAMP '$(d0)' AND time_utc < TIMESTAMP '$(d1 + Day(1))'"""
        vals = Dict{Tuple{Float64,Float64,String},Dict{DateTime,Float64}}()
        want = Set(cells)
        for r in Tables_rows(DBInterface.execute(st.con, sql))
            c = (Float64(r[1]), Float64(r[2]))
            c in want || continue
            get!(Dict{DateTime,Float64}, vals, (c[1], c[2], String(r[3])))[DateTime(r[4])] = Float64(r[5])
        end
        empty_ = Dict{DateTime,Float64}()
        synthesize_openmeteo_json(req.latstr, req.lonstr, req.hourly, hours,
            (k, v, h) -> get(get(vals, (cells[k][1], cells[k][2], v), empty_), h, nothing))
    end
end

"""
    weather_vintage_rows(body, cells, vars, hours) -> (lat, lon, var, time_utc, value, n_null)

Long rows of one open-meteo answer (non-null values only, as the JSON's Float64) and the
number of null cell-var-hours. Errors when the answer's shape or hours differ from the
request. Pure.
"""
function weather_vintage_rows(body::AbstractString, cells, vars, hours)
    parsed = JSON.parse(String(body))
    locs = parsed isa AbstractVector ? parsed : [parsed]
    length(locs) == length(cells) || error("open-meteo returned $(length(locs)) locations for $(length(cells)) cells")
    lat = Float64[]; lon = Float64[]; var = String[]; t = DateTime[]; val = Float64[]
    nnull = 0
    for (c, loc) in zip(cells, locs)
        hb = loc["hourly"]
        times = [DateTime(String(s), dateformat"yyyy-mm-ddTHH:MM") for s in hb["time"]]
        times == hours || error("open-meteo answered hours $(first(times))..$(last(times)) for $(first(hours))..$(last(hours))")
        for v in vars
            arr = get(hb, v, nothing)
            arr === nothing && error("open-meteo answer lacks variable $v")
            for (i, h) in enumerate(hours)
                x = arr[i]
                if x === nothing
                    nnull += 1
                else
                    push!(lat, c[1]); push!(lon, c[2]); push!(var, v); push!(t, h); push!(val, Float64(x))
                end
            end
        end
    end
    return (lat=lat, lon=lon, var=var, time_utc=t, value=val, n_null=nnull)
end

function weather_vintages_schema!(con)
    for s in ("CREATE TABLE IF NOT EXISTS weather_vintages (lat DOUBLE, lon DOUBLE, var VARCHAR, time_utc TIMESTAMP, value DOUBLE)",
              "CREATE TABLE IF NOT EXISTS weather_vintages_coverage (lat DOUBLE, lon DOUBLE, var VARCHAR, start_date DATE, end_date DATE)",
              "CREATE TABLE IF NOT EXISTS weather_vintages_meta (key VARCHAR, value VARCHAR)",
              "CREATE TABLE IF NOT EXISTS weather_vintages_chunks (start_date DATE, end_date DATE, lag INTEGER, n_cells INTEGER, n_cellvars INTEGER, n_values BIGINT, n_null BIGINT, source VARCHAR, finished_at TIMESTAMP)")
        DBInterface.execute(con, s)
    end
end

isdefined(@__MODULE__, :WEATHER_TAPE) || global WEATHER_TAPE = Dict{String,Any}()
isdefined(@__MODULE__, :WEATHER_TAPE_PATH) || global WEATHER_TAPE_PATH = Ref("")

"Where a run whose results DuckDB is `results_db` keeps its weather tape: the same directory."
weather_tape_file(results_db::AbstractString) = joinpath(dirname(abspath(results_db)), "weather-tape.duckdb")

"""
    weather_tape_start!(path)

Record this process's open-meteo forecast answers for the tape at `path` (bin/daily_forecast.jl
main: weather_tape_file of its results DuckDB). Before it, nothing is recorded.
"""
weather_tape_start!(path::AbstractString) = (WEATHER_TAPE_PATH[] = String(path); nothing)
weather_tape_path() = WEATHER_TAPE_PATH[]

"The tape being recorded at `path` (created on first use, written at exit). Caller holds the lock."
_weather_tape_entry(path::AbstractString) = get!(WEATHER_TAPE, String(path)) do
    atexit(() -> weather_tape_write(String(path)))
    Dict{String,Any}("rows" => Any[], "coverage" => Tuple{Float64,Float64,String,Date,Date}[],
                     "models" => Set{String}(), "unrecorded" => 0)
end

"""
    weather_tape_record(url, body)

Keep one HTTP answer of an open-meteo forecast-family request for the run's weather tape
(weather_tape_start!). No-op before the tape is started or for other URLs (the ERA5 archive). Never
throws: a body it cannot read is counted and logged at exit.
"""
function weather_tape_record(url::AbstractString, body::AbstractString)
    path = weather_tape_path()
    isempty(path) && return nothing
    try
        req = parse_openmeteo_request(url)
        is_openmeteo_forecast_request(req) || return nothing
        req.timezone in ("UTC", "GMT") || error("timezone $(req.timezone)")
        d0, d1 = Date(req.start_date), Date(req.end_date)
        rows = weather_vintage_rows(body, collect(zip(req.lats, req.lons)), req.hourly,
                                    collect(DateTime(d0):Hour(1):DateTime(d1) + Hour(23)))
        lock(WEATHER_DUCKDB_LOCK) do
            t = _weather_tape_entry(path)
            push!(t["rows"], rows)
            for (la, lo) in zip(req.lats, req.lons), v in req.hourly
                push!(t["coverage"], (la, lo, v, d0, d1))
            end
            isempty(req.models) || push!(t["models"], req.models)
        end
    catch e
        lock(() -> _weather_tape_entry(path)["unrecorded"] += 1, WEATHER_DUCKDB_LOCK)
        @warn "weather tape: answer not recorded ($url)" exception=e
    end
    return nothing
end

"""
    weather_tape_write(path) -> number of values written

Write the recorded answers to `path` in the EUPHEMIA_WEATHER_DUCKDB layout, merged into the tape
already there (an earlier attempt in the same run dir; one transaction). Two answers for one
cell, variable and hour keep the later one; how many disagreed is logged and kept in the meta
table (`conflicts`, summed over the attempts), as are `unrecorded` answers. Never throws.
"""
function weather_tape_write(path::AbstractString)
    t = lock(() -> pop!(WEATHER_TAPE, String(path), nothing), WEATHER_DUCKDB_LOCK)
    t === nothing && return 0
    try
        length(t["models"]) <= 1 || error("answers of several models: $(join(t["models"], ", "))")
        mkpath(dirname(abspath(path)))
        db = DuckDB.DB(String(path)); con = DBInterface.connect(db)
        try
            weather_vintages_schema!(con)
            DBInterface.execute(con, "BEGIN TRANSACTION")
            # what an earlier attempt kept: older than every answer of this one (seq 0)
            meta = Dict(String(r[1]) => String(r[2]) for r in
                        Tables_rows(DBInterface.execute(con, "SELECT key, value FROM weather_vintages_meta")))
            haskey(meta, "models") && push!(t["models"], meta["models"])
            length(t["models"]) <= 1 || error("answers of several models: $(join(t["models"], ", "))")
            DBInterface.execute(con, "CREATE TEMP TABLE tape (seq BIGINT, lat DOUBLE, lon DOUBLE, var VARCHAR, time_utc TIMESTAMP, value DOUBLE)")
            DBInterface.execute(con, "INSERT INTO tape SELECT 0, lat, lon, var, time_utc, value FROM weather_vintages")
            for tbl in ("weather_vintages", "weather_vintages_meta")
                DBInterface.execute(con, "DELETE FROM $tbl")
            end
            ap = DuckDB.Appender(con, "tape")
            seq = 0
            for r in t["rows"], i in eachindex(r.value)
                seq += 1
                for x in (seq, r.lat[i], r.lon[i], r.var[i], r.time_utc[i], r.value[i])
                    DuckDB.append(ap, x)
                end
                DuckDB.end_row(ap)
            end
            DuckDB.close(ap)
            ap = DuckDB.Appender(con, "weather_vintages_coverage")
            for c in unique(t["coverage"])
                foreach(x -> DuckDB.append(ap, x), c); DuckDB.end_row(ap)
            end
            DuckDB.close(ap)
            DBInterface.execute(con, "CREATE TEMP TABLE cov AS SELECT DISTINCT * FROM weather_vintages_coverage")
            DBInterface.execute(con, "DELETE FROM weather_vintages_coverage")
            DBInterface.execute(con, "INSERT INTO weather_vintages_coverage SELECT * FROM cov")
            conflicts = Tables_rows(DBInterface.execute(con,
                "SELECT count(*) FROM (SELECT 1 FROM tape GROUP BY lat, lon, var, time_utc HAVING min(value) <> max(value))"))[1][1] +
                parse(Int, get(meta, "conflicts", "0"))
            unrecorded = t["unrecorded"] + parse(Int, get(meta, "unrecorded", "0"))
            DBInterface.execute(con, """INSERT INTO weather_vintages SELECT lat, lon, var, time_utc, arg_max(value, seq)
                FROM tape GROUP BY ALL ORDER BY var, time_utc, lat, lon""")
            models = isempty(t["models"]) ? "gfs_seamless" : first(t["models"])
            for (k, v) in (("models", models), ("source", "weather tape"), ("conflicts", string(conflicts)),
                           ("unrecorded", string(unrecorded)))
                DBInterface.execute(con, "INSERT INTO weather_vintages_meta VALUES ('$k', '$v')")
            end
            DBInterface.execute(con, "COMMIT")
            println("🌦 weather tape: $seq values from $(length(t["rows"])) answer(s) -> $path" *
                    (isempty(meta) ? "" : " (merged into the earlier attempt's)") *
                    " (conflicting values: $conflicts, unrecorded answers: $unrecorded)")
            return seq
        finally
            DBInterface.close!(con); close(db)
        end
    catch e
        @warn "weather tape: not written ($path)" exception=e
        return 0
    end
end
