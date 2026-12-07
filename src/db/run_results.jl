# run_results.jl — the run-local results DuckDB for the forecast writers, and its transfer-op log
# (owner rule 2026-11-23: DuckDB between Postgres and Julia; Julia never writes Postgres except the one
# bulk transfer step). Included by ../dbutils.jl inside `module Euphemia`, after duckdb_store.jl.
#
# Under EUPHEMIA_DATA_STORE=duckdb a run reads its inputs from the filled run-local DuckDB and writes every
# `simulations.*` result into the writable results file (EUPHEMIA_RESULTS_DB, ATTACHed as `results_db`):
#   - energy_prices / optimization_runs / transmission_flows (duckdb_store.jl, unchanged);
#   - forecast_prices, forecast_prices_pre_reset, forecast_scores, input_corrections (this file).
# The fill seeds the last four with the slices the job reads back (no-clobber checks, scoring, cv32 deltas),
# so later steps of the same job read the state Postgres would have. Each writer applies its own slice
# semantics locally AND appends one row to `results_db.simulations.transfer_ops` (kind + slice keys/params as
# JSON; never row data). The rows it wrote carry that op's id in `transfer_op_id` (a local column, never sent).
# bin/transfer_run_results.jl replays the pending ops, in op_id order, against Postgres in ONE transaction,
# re-evaluating every guard there, then marks them done.

"Forecast-side result tables that live in the results DuckDB (reads and writes redirected to `results_db`)."
const RUN_RESULT_TABLES = ("forecast_prices", "forecast_prices_pre_reset", "forecast_scores", "input_corrections")

"""Columns the fill copies from Postgres into each run-result table (the Postgres column names; timestamptz
columns arrive as naive UTC `TIMESTAMP`, the extract convention). `transfer_op_id` is local only."""
const RUN_RESULT_COLUMNS = Dict(
    "forecast_prices" => ["id", "market_date", "date_time_utc", "bidding_zone", "price_eur_mwh",
        "prediction_made_utc", "lead_days", "clearing_mode", "code_version", "input_mode",
        "optimization_run_id", "created_at", "is_retro", "reset_tag", "retro_of_utc", "resolution_code"],
    "forecast_prices_pre_reset" => ["backup_id", "market_date", "date_time_utc", "bidding_zone",
        "price_eur_mwh", "prediction_made_utc", "lead_days", "clearing_mode", "code_version", "input_mode",
        "is_retro", "reset_tag", "retro_of_utc", "superseded_at_utc", "resolution_code"],
    "forecast_scores" => ["market_date", "bidding_zone", "lead_days", "code_version", "input_mode",
        "n_hours", "mae", "bias", "corr", "n_collapse_actual", "n_collapse_pred", "collapse_hits",
        "collapse_false_alarms", "collapse_hit_rate", "collapse_false_alarm_rate", "is_retro", "reset_tag",
        "scored_at", "n_q15", "mae_q15", "bias_q15", "corr_q15", "shape_floor_q15", "q15_forecast_res",
        "n_le0_q15_actual", "n_le0_q15_pred", "le0_q15_hits"],
    "input_corrections" => ["bidding_zone", "target", "date_time_utc", "corrected_mw", "model_tag"])

# DuckDB DDL. No UNIQUE/PRIMARY KEY on purpose: the writers delete-then-insert slices inside one DuckDB
# transaction, which DuckDB's eager constraint check rejects on re-inserted keys; uniqueness is the writers'
# job here (same keys as Postgres) and Postgres enforces its constraints at transfer.
const _RUN_RESULTS_DDL = [
    """CREATE TABLE IF NOT EXISTS results_db.simulations.forecast_prices (
        id BIGINT, market_date DATE NOT NULL, date_time_utc TIMESTAMP NOT NULL, bidding_zone VARCHAR NOT NULL,
        price_eur_mwh DOUBLE NOT NULL, prediction_made_utc TIMESTAMP NOT NULL, lead_days INTEGER NOT NULL,
        clearing_mode VARCHAR, code_version INTEGER NOT NULL, input_mode VARCHAR NOT NULL,
        optimization_run_id BIGINT, created_at TIMESTAMP, is_retro BOOLEAN NOT NULL, reset_tag VARCHAR,
        retro_of_utc TIMESTAMP, resolution_code VARCHAR NOT NULL DEFAULT 'PT60M', transfer_op_id BIGINT)""",
    """CREATE TABLE IF NOT EXISTS results_db.simulations.forecast_prices_pre_reset (
        backup_id BIGINT, market_date DATE NOT NULL, date_time_utc TIMESTAMP NOT NULL,
        bidding_zone VARCHAR NOT NULL, price_eur_mwh DOUBLE NOT NULL, prediction_made_utc TIMESTAMP NOT NULL,
        lead_days INTEGER NOT NULL, clearing_mode VARCHAR, code_version INTEGER NOT NULL,
        input_mode VARCHAR NOT NULL, is_retro BOOLEAN, reset_tag VARCHAR, retro_of_utc TIMESTAMP,
        superseded_at_utc TIMESTAMP, resolution_code VARCHAR NOT NULL DEFAULT 'PT60M', transfer_op_id BIGINT)""",
    """CREATE TABLE IF NOT EXISTS results_db.simulations.forecast_scores (
        market_date DATE NOT NULL, bidding_zone VARCHAR NOT NULL, lead_days INTEGER NOT NULL,
        code_version INTEGER NOT NULL, input_mode VARCHAR NOT NULL, n_hours INTEGER, mae DOUBLE, bias DOUBLE,
        corr DOUBLE, n_collapse_actual INTEGER, n_collapse_pred INTEGER, collapse_hits INTEGER,
        collapse_false_alarms INTEGER, collapse_hit_rate DOUBLE, collapse_false_alarm_rate DOUBLE,
        is_retro BOOLEAN NOT NULL, reset_tag VARCHAR, scored_at TIMESTAMP, n_q15 INTEGER, mae_q15 DOUBLE,
        bias_q15 DOUBLE, corr_q15 DOUBLE, shape_floor_q15 DOUBLE, q15_forecast_res VARCHAR,
        n_le0_q15_actual INTEGER, n_le0_q15_pred INTEGER, le0_q15_hits INTEGER, transfer_op_id BIGINT)""",
    """CREATE TABLE IF NOT EXISTS results_db.simulations.input_corrections (
        bidding_zone VARCHAR NOT NULL, target VARCHAR NOT NULL, date_time_utc TIMESTAMP NOT NULL,
        corrected_mw DOUBLE, model_tag VARCHAR, transfer_op_id BIGINT)""",
    # Append-only copy of the rows each forecast_slice op wrote (by op): a later op of the same run may delete
    # them from forecast_prices locally (e.g. a supersede), but the transfer must replay every op with the rows it
    # wrote, so Postgres sees the same intermediate state (and the same supersede backup) as the run did.
    """CREATE TABLE IF NOT EXISTS results_db.simulations.transfer_forecast_rows (
        transfer_op_id BIGINT NOT NULL, market_date DATE NOT NULL, date_time_utc TIMESTAMP NOT NULL,
        bidding_zone VARCHAR NOT NULL, price_eur_mwh DOUBLE NOT NULL, prediction_made_utc TIMESTAMP NOT NULL,
        lead_days INTEGER NOT NULL, clearing_mode VARCHAR, code_version INTEGER NOT NULL, input_mode VARCHAR NOT NULL,
        is_retro BOOLEAN NOT NULL, reset_tag VARCHAR, retro_of_utc TIMESTAMP,
        resolution_code VARCHAR NOT NULL DEFAULT 'PT60M')""",
    # Rows of a score_restore op (bin/forecast_scores_snapshot.jl restore): the snapshot's hourly columns and
    # scored_at for each campaign key, plus the campaign's scored_at that the row must still carry.
    """CREATE TABLE IF NOT EXISTS results_db.simulations.transfer_score_restore (
        transfer_op_id BIGINT NOT NULL, market_date DATE NOT NULL, bidding_zone VARCHAR NOT NULL,
        lead_days INTEGER NOT NULL, code_version INTEGER NOT NULL, input_mode VARCHAR NOT NULL,
        is_retro BOOLEAN NOT NULL, n_hours INTEGER, mae DOUBLE, bias DOUBLE, corr DOUBLE,
        n_collapse_actual INTEGER, n_collapse_pred INTEGER, collapse_hits INTEGER, collapse_false_alarms INTEGER,
        collapse_hit_rate DOUBLE, collapse_false_alarm_rate DOUBLE, reset_tag VARCHAR,
        snapshot_scored_at VARCHAR NOT NULL, campaign_scored_at VARCHAR NOT NULL)""",
    "CREATE SEQUENCE IF NOT EXISTS results_db.simulations.transfer_ops_seq START 1",
    """CREATE TABLE IF NOT EXISTS results_db.simulations.transfer_ops (
        op_id BIGINT NOT NULL, kind VARCHAR NOT NULL, params VARCHAR NOT NULL,
        created_at TIMESTAMP NOT NULL, done_at TIMESTAMP, outcome VARCHAR)""",
    # One random id per results DuckDB: the transfer records (run_uuid, op_id) in Postgres inside its own
    # transaction, so an op is applied exactly once even if the local done marks are lost.
    # Rows of a history_slice op (bin/asof_replay.jl --history): the as-of physics history of one physics identity
    # (docs/asof-history.md), bound for simulations.forecast_history, never for forecast_prices.
    """CREATE TABLE IF NOT EXISTS results_db.simulations.transfer_history_rows (
        transfer_op_id BIGINT NOT NULL, identity VARCHAR NOT NULL, market_date DATE NOT NULL,
        date_time_utc TIMESTAMP NOT NULL, bidding_zone VARCHAR NOT NULL, price_eur_mwh DOUBLE NOT NULL,
        prediction_made_utc TIMESTAMP NOT NULL, lead_days INTEGER NOT NULL, code_version INTEGER NOT NULL,
        input_mode VARCHAR NOT NULL, resolution_code VARCHAR NOT NULL, weather VARCHAR NOT NULL)""",
    "CREATE TABLE IF NOT EXISTS results_db.simulations.transfer_meta (run_uuid VARCHAR NOT NULL)",
]

"""
    ensure_run_results_tables!()

Create the forecast-side result tables and the transfer-op log in the writable results DuckDB
(`EUPHEMIA_RESULTS_DB`). Idempotent. Called by the writers, and by the fill before it seeds the read-back
slices (with `RUN_RESULT_COLUMNS`).
"""
function ensure_run_results_tables!()
    DATA_STORE[] === :duckdb || error("ensure_run_results_tables!: the results DuckDB needs EUPHEMIA_DATA_STORE=duckdb")
    _duckdb_assert_writable()
    for ddl in _RUN_RESULTS_DDL
        _results_exec(ddl)
    end
    return nothing
end

"`true` when result writes go to the run-local results DuckDB (and are replayed by the transfer step)."
results_to_duckdb() = DATA_STORE[] === :duckdb

"""
    log_transfer_op!(kind, params) -> op_id

Append one pending op to `results_db.simulations.transfer_ops`: its `kind` and the slice keys / parameters the
transfer needs (a `Dict` serialised as JSON; no row data). Returns the op id the writer stamps on its rows.
"""
function log_transfer_op!(kind::AbstractString, params::AbstractDict)
    ensure_run_results_tables!()
    # The run_uuid is created by the first op a results file logs, not by the DDL: the fill (and run_retro_backfill's
    # per-chunk copies of the seeded file) must not share one, or their ops would collide in transfer_log.
    if Int(_results_exec("SELECT COUNT(*) AS n FROM results_db.simulations.transfer_meta").n[1]) == 0
        _results_exec("INSERT INTO results_db.simulations.transfer_meta VALUES (\$1)",
                      Any[string(rand(UInt128); base=16, pad=32)])
    end
    id = Int64(_results_exec("SELECT nextval('results_db.simulations.transfer_ops_seq') AS id").id[1])
    _results_exec("INSERT INTO results_db.simulations.transfer_ops (op_id, kind, params, created_at) " *
                  "VALUES (\$1, \$2, \$3, now()::TIMESTAMP)", Any[id, String(kind), JSON.json(params)])
    return id
end

"Run `f()` inside one transaction on the results DuckDB (all of a writer's local statements, or none)."
function results_transaction(f)
    ensure_run_results_tables!()
    _results_exec("BEGIN TRANSACTION")
    try
        r = f()
        _results_exec("COMMIT")
        return r
    catch
        try _results_exec("ROLLBACK") catch end
        rethrow()
    end
end

"""
    close_replay_ops!() -> n

An as-of replay (bin/asof_replay.jl) runs the live writers, which log their slices as pending transfer ops. A
replay's slice is never a live write: mark every pending op done, outcome "asof replay: never transferred", so no
transfer of this results DuckDB can apply it (bin/transfer_run_results.jl skips done ops).
"""
function close_replay_ops!()
    ensure_run_results_tables!()
    n = Int(_results_exec("SELECT COUNT(*) AS n FROM results_db.simulations.transfer_ops WHERE done_at IS NULL").n[1])
    _results_exec("UPDATE results_db.simulations.transfer_ops SET done_at = now()::TIMESTAMP, " *
                  "outcome = 'asof replay: never transferred' WHERE done_at IS NULL")
    return n
end

"""
    record_history_slices!(identity, issue, weather) -> Vector{Int}

The as-of history (docs/asof-history.md): log one pending `history_slice` op per (market_date, lead_days,
input_mode) of the live (non-retro) forecast rows this run wrote at `issue`, with those rows copied to
`transfer_history_rows` under the physics `identity` (bin/physics_identity.sh). The transfer replaces that
identity's slice in simulations.forecast_history. Call after `close_replay_ops!`: these are then the results
DuckDB's only pending ops. `weather` says what the re-run read (bin/asof_replay.jl `asof_weather`): "tape" (the
writer's) or "lag1" (the lag-1 vintage, a day before the first tape). Returns the op ids.
"""
function record_history_slices!(identity::AbstractString, issue::DateTime, weather::AbstractString)
    occursin(r"^[0-9a-f]{12,40}$", identity) || throw(ArgumentError("bad physics identity $(repr(identity))"))
    weather in ("tape", "lag1") || throw(ArgumentError("weather must be tape or lag1, not $(repr(weather))"))
    ensure_run_results_tables!()
    slices = _results_exec("SELECT DISTINCT market_date, lead_days, input_mode FROM results_db.simulations.forecast_prices " *
                           "WHERE prediction_made_utc = \$1 AND is_retro = false ORDER BY 1, 2, 3", Any[issue])
    ids = Int[]
    results_transaction() do
        for r in eachrow(slices)
            id = log_transfer_op!("history_slice", Dict("identity" => String(identity), "market_date" => string(r.market_date),
                "lead_days" => Int(r.lead_days), "input_mode" => String(r.input_mode), "issue" => string(issue),
                "weather" => String(weather)))
            _results_exec("""INSERT INTO results_db.simulations.transfer_history_rows
                SELECT \$1, \$2, market_date, date_time_utc, bidding_zone, price_eur_mwh, prediction_made_utc, lead_days,
                       code_version, input_mode, resolution_code, \$7
                FROM results_db.simulations.forecast_prices
                WHERE prediction_made_utc = \$3 AND is_retro = false AND market_date = \$4 AND lead_days = \$5
                  AND input_mode = \$6""", Any[id, String(identity), issue, r.market_date, Int(r.lead_days), String(r.input_mode),
                                               String(weather)])
            push!(ids, id)
        end
    end
    return ids
end
