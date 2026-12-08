"""
Euphemia Test Suite

Run with: julia --project=. test/runtests.jl
Or:       julia -e 'using Pkg; Pkg.test()'

Test Categories:
1. Core Unit Tests - Always run, no external dependencies
2. Integration Tests - Require database connection
3. Comparison Tests - Long-running analysis (run separately)
"""

using Test
using Euphemia
using Dates
using JuMP

println("=" ^ 70)
println("EUPHEMIA TEST SUITE")
println("=" ^ 70)
println()

# =============================================================================
# CORE UNIT TESTS
# These tests run on synthetic data and should always pass
# =============================================================================

@testset "Euphemia Core Tests" begin

    # -------------------------------------------------------------------------
    # Generator Inference Tests
    # Tests for inferring ramp rates, p_min, uptime/downtime from synthetic data
    # -------------------------------------------------------------------------
    # -------------------------------------------------------------------------
    # Data Fetching Tests
    # DB integration tests for generators, loads, renewables, transfer capacities
    # -------------------------------------------------------------------------
    @testset "Data Fetching" begin
        println("\n" * "=" ^ 60)
        println("Running Data Fetching Tests...")
        println("=" ^ 60)
        include(joinpath(@__DIR__, "test_data_fetching.jl"))
    end

    # -------------------------------------------------------------------------
    # Data Store Selection + Writable Offline Results
    # Pure backend-selection logic and the DuckDB writable results roundtrip
    # (self-contained: builds a synthetic DuckDB extract, needs no Postgres)
    # -------------------------------------------------------------------------
    @testset "Data Store Selection" begin
        println("\n" * "=" ^ 60)
        println("Running Data Store Selection Tests...")
        println("=" ^ 60)
        include(joinpath(@__DIR__, "test_data_store_selection.jl"))
    end

    # -------------------------------------------------------------------------
    # Market conduct plug-ins (src/merit_order/conduct.jl)
    # (self-contained: hand-built contexts, no database) — TranchesConduct is
    # bitwise the pre-plug-in ladder, CompetitiveConduct the
    # deleted EUPHEMIA_CONDUCT_LAYER=off arm, ShapeConduct level-neutral
    # -------------------------------------------------------------------------
    @testset "Market Conduct" begin
        include(joinpath(@__DIR__, "test_market_conduct.jl"))
    end

    # -------------------------------------------------------------------------
    # DuckDB query-path performance changes
    # (self-contained: synthetic flows extract, no Postgres) — proves the
    # day-level physical-flow cache is behavior-identical to the original SQL
    # -------------------------------------------------------------------------
    @testset "DuckDB Perf Paths" begin
        println("\n" * "=" ^ 60)
        println("Running DuckDB Perf Path Tests...")
        println("=" ^ 60)
        include(joinpath(@__DIR__, "test_duckdb_perf_paths.jl"))
    end

    # -------------------------------------------------------------------------
    # Physics-consistency data audit
    # (self-contained: synthetic extract with planted violations, no Postgres)
    # -------------------------------------------------------------------------
    @testset "Physics Audit" begin
        println("\n" * "=" ^ 60)
        println("Running Physics Audit Tests...")
        println("=" ^ 60)
        include(joinpath(@__DIR__, "test_physics_audit.jl"))
    end

    # -------------------------------------------------------------------------
    # Initial Conditions Tests
    # Tests for generator initial state determination for UC optimization
    # -------------------------------------------------------------------------
    # -------------------------------------------------------------------------
    # UC Enhancements Tests
    # Tests for cost breakdown, solver tuning, and batch query optimization
    # -------------------------------------------------------------------------
    # -------------------------------------------------------------------------
    # UC Caching Tests
    # Tests for caching Unit Commitment results in the database
    # -------------------------------------------------------------------------
    # -------------------------------------------------------------------------
    # Network Module Tests
    # Tests for network topology, transfer capacity, and ATC constraints
    # -------------------------------------------------------------------------
    @testset "Network Module" begin
        println("\n" * "=" ^ 60)
        println("Running Network Module Tests...")
        println("=" ^ 60)
        include(joinpath(@__DIR__, "test_network_module.jl"))
        include(joinpath(@__DIR__, "test_jao_scaling_order.jl"))
    end

    # -------------------------------------------------------------------------
    # Multi-Zone MPCC Tests
    # Tests for multi-zone market clearing with transmission flows
    # -------------------------------------------------------------------------
    @testset "Multi-Zone MPCC" begin
        println("\n" * "=" ^ 60)
        println("Running Multi-Zone MPCC Tests...")
        println("=" ^ 60)
        include(joinpath(@__DIR__, "test_multi_zone_mpcc.jl"))
    end

    # -------------------------------------------------------------------------
    # MPCC Market Clearing Tests
    # Tests for core MPCC solver functionality
    # -------------------------------------------------------------------------
    @testset "MPCC Market Clearing" begin
        println("\n" * "=" ^ 60)
        println("Running MPCC Market Clearing Tests...")
        println("=" ^ 60)
        include(joinpath(@__DIR__, "test_mpcc.jl"))
    end

    @testset "Scenario Hooks" begin
        println("\n" * "=" ^ 60)
        println("Running Scenario Hooks Tests...")
        println("=" ^ 60)
        include(joinpath(@__DIR__, "test_scenario_hooks.jl"))
    end

    @testset "Multi-Zone Scenario API" begin
        println("\n" * "=" ^ 60)
        println("Running Multi-Zone Scenario API Tests...")
        println("=" ^ 60)
        # Pure ZoneScenario-resolution tests always run; the book-level guards
        # (SEE 5-zone, EU 39-zone, fleet_modifier, targeting) run when a DuckDB
        # EU extract is available (EUPHEMIA_EU_EXTRACT or data/public/…), else
        # skip cleanly. The solve-based two-pass propagation check is gated
        # behind MZ_SCENARIO_SOLVE=1.
        include(joinpath(@__DIR__, "test_multi_zone_scenario.jl"))
    end

    @testset "Zone Profiles" begin
        println("\n" * "=" ^ 60)
        println("Running Zone Profile Tests...")
        println("=" ^ 60)
        include(joinpath(@__DIR__, "test_zone_profiles.jl"))
    end

    @testset "Forecast Tracking" begin
        println("\n" * "=" ^ 60)
        println("Running Forecast Tracking Tests...")
        println("=" ^ 60)
        # Pure logic only (eligibility gate, lead-day arithmetic, realized-day
        # write guard, scoring math, JSON serializer) — no DB, no solver.
        include(joinpath(@__DIR__, "test_forecast_tracking.jl"))
        # Naive baselines + rMAE for the scoreboard (#431): pure, no DB.
        include(joinpath(@__DIR__, "test_naive_baselines.jl"))
        # The "since_freeze" scoreboard window (#431 G): pure, no DB.
        include(joinpath(@__DIR__, "test_scoreboard_windows.jl"))
        # EUPHEMIA_REQUIRE_JAO counts the delivery day's own JAO hours: pure, no DB.
        include(joinpath(@__DIR__, "test_require_jao.jl"))
        # cv44 retro backfill (#431 R1): write plan, chunks, deadline, windows. Pure.
        include(joinpath(@__DIR__, "test_retro_backfill.jl"))
        include(joinpath(@__DIR__, "test_tsfm_backfill_scores.jl"))
        # Quarter-hour (cv46) days in the exporters: per-day resolution, replication, actuals rule. Pure.
        include(joinpath(@__DIR__, "test_quarter_exports.jl"))
        # Weekly-persistence horizon: proxy completeness at the source's own resolution (cv46). Own process:
        # bin/horizon_forecast.jl defines script consts.
        @test success(`$(Base.julia_cmd()) --startup-file=no --project=$(dirname(Base.active_project())) $(joinpath(@__DIR__, "test_horizon_zone_complete.jl"))`)
    end

    @testset "Forecast Context (as-of contract)" begin
        println("\n" * "=" ^ 60)
        println("Running Forecast Context Tests...")
        println("=" ^ 60)
        # Gate rule / DST fixtures, scoping, classification (pure) + two
        # DB-backed identity checks (fuel close, outage table).
        include(joinpath(@__DIR__, "test_forecast_context.jl"))
    end

    @testset "In-merit truthing merit test (cv43)" begin
        # DB-free: synthetic closes seeded in the as-of caches; the D−30 merit
        # test inside a ForecastContext (review P1 of #401).
        include(joinpath(@__DIR__, "test_inmerit_truth.jl"))
    end

    @testset "Outage intervals (#370)" begin
        println("\n" * "=" ^ 60)
        println("Running Outage Interval Tests...")
        println("=" ^ 60)
        include(joinpath(@__DIR__, "test_outage_intervals.jl"))
    end

    @testset "cv40 review fixes" begin
        println("\n" * "=" ^ 60)
        println("Running cv40 Review-Fix Tests...")
        println("=" ^ 60)
        include(joinpath(@__DIR__, "test_cv40_fixes.jl"))
    end

    @testset "Registry unit bound" begin
        println("\n" * "=" ^ 60)
        println("Running Registry Unit Bound Tests...")
        println("=" ^ 60)
        include(joinpath(@__DIR__, "test_registry_unit_bound.jl"))
    end

    @testset "Registry feed-anchored rescue window" begin
        println("\n" * "=" ^ 60)
        println("Running Registry Feed-Anchor Tests...")
        println("=" ^ 60)
        include(joinpath(@__DIR__, "test_registry_feed_anchor.jl"))
    end

    @testset "Negative offered capacity floored" begin
        include(joinpath(@__DIR__, "test_negative_atc.jl"))
    end

    @testset "Pipelined backfill store restoration" begin
        include(joinpath(@__DIR__, "test_pipeline_store_restore.jl"))
    end

    @testset "Pass 2 reuses pass-1 transfer capacity (DB-free)" begin
        include(joinpath(@__DIR__, "test_pass2_network_reuse.jl"))
    end

    @testset "Day caches return hits (temp DuckDB)" begin
        include(joinpath(@__DIR__, "test_day_cache_hits.jl"))
    end

    @testset "Slot resolution labels from spacing (cv46 D1)" begin
        include(joinpath(@__DIR__, "test_resolution_labels.jl"))
    end

    @testset "Precompile workload leaves no state (fresh process)" begin
        include(joinpath(@__DIR__, "test_precompile_state.jl"))
    end

    @testset "pg_attach helper (no network, no DB)" begin
        include(joinpath(@__DIR__, "test_pg_attach.jl"))
    end

    @testset "Fill manifest + strict read guard (temp DuckDB)" begin
        include(joinpath(@__DIR__, "test_fill_manifest.jl"))
        # post-fill guard: required tables non-empty, recent realized feeds present (replay-1126 Q2)
        include(joinpath(@__DIR__, "test_fill_guard_recent.jl"))
    end

    @testset "Fill guard reaches the outer catches (own process: loads bin/daily_forecast.jl)" begin
        @test success(`$(Base.julia_cmd()) --startup-file=no --project=$(dirname(Base.active_project())) $(joinpath(@__DIR__, "test_fill_guard_outer.jl"))`)
    end

    @testset "forecast presence artifact from the results DuckDB (own process)" begin
        @test success(`$(Base.julia_cmd()) --startup-file=no --project=$(dirname(Base.active_project())) $(joinpath(@__DIR__, "test_forecast_presence.jl"))`)
    end

    @testset "model fill of a missing D-1 input: plan, hooks, thermometer (own process: loads bin/daily_forecast.jl)" begin
        @test success(`$(Base.julia_cmd()) --startup-file=no --project=$(dirname(Base.active_project())) $(joinpath(@__DIR__, "test_model_fill.jl"))`)
    end

    @testset "network provisional: the rule and the store-backed network state (own process: loads bin/daily_forecast.jl)" begin
        @test success(`$(Base.julia_cmd()) --startup-file=no --project=$(dirname(Base.active_project())) $(joinpath(@__DIR__, "test_network_provisional.jl"))`)
    end

    @testset "horizon_forecast on the DuckDB store + slice-wide transfer delete (own process)" begin
        @test success(`$(Base.julia_cmd()) --startup-file=no --project=$(dirname(Base.active_project())) $(joinpath(@__DIR__, "test_horizon_duckdb.jl"))`)
    end

    @testset "as-of history: replay ops closed, history_slice op and its transfer (own process)" begin
        @test success(`$(Base.julia_cmd()) --startup-file=no --project=$(dirname(Base.active_project())) $(joinpath(@__DIR__, "test_asof_history.jl"))`)
    end

    @testset "as-of rule of unstamped JAO rows: jao.fetch_log first_seen_at (own process)" begin
        @test success(`$(Base.julia_cmd()) --startup-file=no --project=$(dirname(Base.active_project())) $(joinpath(@__DIR__, "test_asof_jao.jl"))`)
    end

    @testset "Postgres guard: no LibPQ connection under the DuckDB store (own process)" begin
        @test success(`$(Base.julia_cmd()) --startup-file=no --project=$(dirname(Base.active_project())) $(joinpath(@__DIR__, "test_pg_guard.jl"))`)
    end

    @testset "Solar-regime gate: issued weather solar" begin
        include(joinpath(@__DIR__, "test_solar_gate_issued.jl"))
    end

    @testset "Weather RES" begin
        println("\n" * "=" ^ 60)
        println("Running Weather RES Tests...")
        println("=" ^ 60)
        # Pure logic only (power curve, sun elevation, feature vectors,
        # ensemble averaging, open-meteo response parsing on literal JSON)
        # — no network, no DB, no solver.
        include(joinpath(@__DIR__, "test_weather_res.jl"))
    end

    @testset "Weather gap-fill + retro skip diagnosis" begin
        # #431 R3: public gap-fill of a self-hosted previous-runs primary (stub
        # HTTP closure) and the per-input ⛔ reasons — no network, no DB.
        include(joinpath(@__DIR__, "test_weather_gapfill.jl"))
    end

    @testset "Weather vintages from DuckDB" begin
        # EUPHEMIA_WEATHER_DUCKDB shim + exporter pure parts on a temp DuckDB built
        # from literal open-meteo JSON — no network, no extract.
        include(joinpath(@__DIR__, "test_weather_duckdb.jl"))
    end

    @testset "Weather Load Model" begin
        println("\n" * "=" ^ 60)
        println("Running Weather Load Model Tests...")
        println("=" ^ 60)
        # Pure logic only (feature vectors, EU-DST local time, Easter/holiday
        # computus, ridge fit/predict, open-meteo parsing) — no network/DB.
        include(joinpath(@__DIR__, "test_weather_load.jl"))
    end

    @testset "ML Input Models" begin
        println("\n" * "=" ^ 60)
        println("Running ML Input Model Tests...")
        println("=" ^ 60)
        # Pure logic only (LightGBM tree evaluation + NaN/zero-split routing,
        # feature math, cap95 percentile, the deliberate train/serve holiday
        # imperfection, ship config) — no network, no DB, no solver. The full
        # equivalence vs python LightGBM is test/scripts/ml_inputs_equivalence.jl.
        include(joinpath(@__DIR__, "test_ml_inputs.jl"))
    end

    @testset "Extract Refresh Logic" begin
        println("\n" * "=" ^ 60)
        println("Running Extract Refresh Logic Tests...")
        println("=" ^ 60)
        # Pure logic + in-memory DuckDB only (where-clause construction,
        # watermark bounds, ERA5 cell fetch window, seed/append machinery with
        # a stubbed source) — no Postgres, no network, no extract file.
        include(joinpath(@__DIR__, "test_extract_refresh_logic.jl"))
    end

    @testset "15-min Resolution" begin
        println("\n" * "=" ^ 60)
        println("Running 15-min Resolution (upsample) Tests...")
        println("=" ^ 60)
        include(joinpath(@__DIR__, "test_15min_resolution.jl"))
    end

    @testset "Zone-strategy export" begin
        println("\n" * "=" ^ 60)
        println("Running zone-strategy export tests...")
        println("=" ^ 60)
        # Keeps the generated calibration table honest: every field described, the
        # honesty section's named mechanisms real, grouping on the profile itself.
        include(joinpath(@__DIR__, "test_zone_strategy_export.jl"))
    end

    @testset "Book-methodology export" begin
        println("\n" * "=" ^ 60)
        println("Running book-methodology export tests...")
        println("=" ^ 60)
        # Pillar 5: every methodology number is generated, not hand-authored. Guards
        # cost-model / form-constant / provenance / glossary / cv-ledger coverage.
        include(joinpath(@__DIR__, "test_book_methodology_export.jl"))
    end

    @testset "Boundaries export" begin
        println("\n" * "=" ^ 60)
        println("Running boundaries export tests...")
        println("=" ^ 60)
        # Pillar 6: the elastic boundary structure is walked from ZONE_PROFILES's
        # BoundaryBook structs; effects + the fixed-neighbour list are cited. Guards
        # book-name resolution, GB two-book carbon legs, UA firm slice, effect
        # citations, and that fixed neighbours are real & struct-free.
        include(joinpath(@__DIR__, "test_boundaries_export.jl"))
    end

    @testset "Experimental RES offers (pure, DB-free)" begin
        include(joinpath(@__DIR__, "test_res_offers.jl"))
    end

    @testset "DA target policy (#431; temp DuckDB, no Postgres)" begin
        include(joinpath(@__DIR__, "test_da_target.jl"))
    end

    @testset "Price reconstruction (pure, DB-free)" begin
        println("\n" * "=" ^ 60)
        println("Running competitive price reconstruction unit tests...")
        println("=" ^ 60)
        # The arithmetic that decides every published price, now callable without
        # a solver. Two testsets deliberately pin PRESERVED defects so a Phase-2
        # fix has to change a test on purpose.
        include(joinpath(@__DIR__, "test_price_reconstruction.jl"))
    end

    @testset "LP certificate (DB-free)" begin
        # The MPCC solve: two LPs when the welfare-LP dispatch certifies, the MIP otherwise.
        include(joinpath(@__DIR__, "test_lp_certificate.jl"))
    end

    @testset "Complex orders (DB-free)" begin
        # Energy-limited LinkedHourlyOrder families: master LP + fix-and-reprice.
        include(joinpath(@__DIR__, "test_complex_orders.jl"))
    end

    @testset "cv45 knobs (DB-free)" begin
        include(joinpath(@__DIR__, "test_cv45_knobs.jl"))
    end

    @testset "cv46 P1 Nordic water value (DB-free)" begin
        include(joinpath(@__DIR__, "test_cv46_nordic_wv.jl"))
    end

    @testset "cv46 15-minute clear resolution (DB-free)" begin
        include(joinpath(@__DIR__, "test_clear_resolution.jl"))
    end

    @testset "cv46 fills on the series resolution (DB-free)" begin
        include(joinpath(@__DIR__, "test_fill_resolution.jl"))
    end

    @testset "Code review 2026-07" begin
        println("\n" * "=" ^ 60)
        println("Running July 2026 code-review regression tests...")
        println("=" ^ 60)
        # DB-free. Two @test_broken entries document defects that are real,
        # reproduced, and deliberately NOT fixed here because they change every
        # price and need their own code_version + backfill
        # (docs/experiments/review-2026-07.md).
        include(joinpath(@__DIR__, "test_review_2026_07.jl"))
    end

end

# =============================================================================
# SUMMARY
# =============================================================================

println("\n" * "=" ^ 70)
println("TEST SUITE COMPLETED")
println("=" ^ 70)
