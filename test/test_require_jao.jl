# EUPHEMIA_REQUIRE_JAO counts the delivery day's own JAO hours (replay-1126). The pure rule is
# evaluated straight from bin/daily_forecast.jl (that file is a script with heavy includes).
using Test
let src = read(joinpath(@__DIR__, "..", "bin", "daily_forecast.jl"), String)
    for ex in Meta.parseall(src).args
        ex isa Expr || continue
        f = ex.head == :macrocall ? ex.args[end] : ex
        f isa Expr && f.head == :function && f.args[1] isa Expr && f.args[1].head == :call &&
            f.args[1].args[1] == :jao_day_ready && Core.eval(@__MODULE__, f)
    end
end

@testset "REQUIRE_JAO: delivery day's own publication" begin
    # 26 Nov at 08:30Z: only the 2 hours of 25 Nov 22:00-23:59 (previous JAO day) existed -> own hours 0
    ok, why = jao_day_ready(Dict("nordic" => (0, 24), "core" => (0, 24)), 22)
    @test !ok
    # the old check passed here; a partial publication still fails
    @test !first(jao_day_ready(Dict("nordic" => (10, 24)), 22))
    # full own publication for both CCRs
    ok, why = jao_day_ready(Dict("nordic" => (22, 24), "core" => (22, 24)), 22)
    @test ok && occursin("nordic 22/22", why)
    # one CCR missing while the other is out -> not ready
    @test !first(jao_day_ready(Dict("nordic" => (22, 24), "core" => (0, 24)), 22))
    # a CCR that did not publish the previous day either is not required
    @test first(jao_day_ready(Dict("nordic" => (22, 24), "core" => (0, 0)), 22))
    # nothing at all
    @test !first(jao_day_ready(Dict{String,Tuple{Int,Int}}(), 22))
    # slack: 20 of 22 is enough
    @test first(jao_day_ready(Dict("nordic" => (20, 24)), 22))
end
