import numpy as np
import pytest

from euphemia_v2.clearing import HIGH, LOW, clear, duality_gap


def two_zones(capacity):
    """Zone 0 is long and cheap, zone 1 short and dear: net supply -100 + 10 p and -900 + 10 p MW."""
    p = np.array([0.0, 50.0, 100.0, 150.0])
    mw = np.stack([-100 + 10 * p, -900 + 10 * p])[None]
    links = np.array([0, 1]), np.array([1, 0]), np.array([[capacity, capacity]])
    return np.broadcast_to(p, mw.shape), mw, *links


def test_two_zones_with_and_without_a_full_link():
    problem = two_zones(1000.0)
    price, flow, net = clear(*problem, 0.02)
    assert np.allclose(price, 50, atol=0.02) and np.allclose(net, [[400, -400]], atol=0.3)
    problem = two_zones(100.0)
    price, flow, net = clear(*problem, 0.02)
    assert np.allclose(price, [[20, 80]], atol=0.02) and np.allclose(flow, [[100, 0]])
    assert 0 <= duality_gap(price, flow, net, *problem)[0] < 0.01


def test_shortage_and_surplus_stop_at_the_market_limits():
    p, mw, a, b, c = two_zones(0.0)
    for shift, limit in ((-5000, HIGH), (5000, LOW)):
        price, flow, net = clear(p, mw + shift, a, b, c, 0.02)
        assert np.allclose(price, limit) and abs(duality_gap(price, flow, net, p, mw + shift, a, b, c)[0]) < 1e-6


def random_market(seed, hours=6, zones=12, points=40):
    rng = np.random.default_rng(seed)
    price = np.sort(np.r_[-500, rng.uniform(-100, 400, points - 2), 4000])
    mw = np.cumsum(rng.exponential(150, (hours, zones, points)) * (rng.random((hours, zones, points)) < 0.7), -1)
    mw -= rng.uniform(0.2, 0.7, (hours, zones, 1)) * mw[..., -1:]
    start, stop = np.array([(a, b) for a in range(zones) for b in range(zones) if a != b and (a + b) % 3]).T
    return np.broadcast_to(price, mw.shape), mw, start, stop, rng.uniform(0, 600, (hours, len(start)))


@pytest.mark.parametrize("seed", range(4))
def test_the_gap_proves_the_optimum(seed):
    problem = random_market(seed)
    price, flow, net = clear(*problem, 0.02)
    gap = duality_gap(price, flow, net, *problem)
    assert (gap > -1e-6).all() and gap.max() < 2
    coarse = clear(*problem, 1.0)
    assert duality_gap(*coarse, *problem).sum() > gap.sum()


def test_the_gap_sees_a_wrong_price_and_a_wrong_flow():
    problem = random_market(9)
    price, flow, net = clear(*problem, 0.02)
    good = duality_gap(price, flow, net, *problem)
    dear = price.copy()
    dear[0, 3] += 5
    assert duality_gap(dear, flow, net, *problem)[0] > good[0] + 50
    k = np.flatnonzero(flow[1] > 50)[0]
    less, net_less = flow.copy(), net.copy()
    less[1, k] -= 50
    net_less[1, problem[2][k]] -= 50
    net_less[1, problem[3][k]] += 50
    assert duality_gap(price, less, net_less, *problem)[1] > good[1] + 0.02
    assert np.allclose(duality_gap(price, less, net_less, *problem)[2:], good[2:])
    over = flow.copy()
    over[0, 0] = problem[4][0, 0] + 1
    with pytest.raises(RuntimeError, match="outside its limits"):
        duality_gap(price, over, net, *problem)
