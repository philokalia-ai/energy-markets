import numpy as np
import pytest

from euphemia_v2.checks import check
from euphemia_v2.links import Links
from euphemia_v2.settings import SETTINGS


@pytest.fixture(scope="module")
def links(raw):
    return Links(check(raw)[0])


def test_capacity_is_that_of_the_day_before(links):
    cal, d = links.cal, links.cal.index("2024-07-05")
    k = links.s.links.index(("DE_LU", "FR"))
    links.s.capacity[k, cal.hours_of(d)] = 1.0  # published on the day itself: not known yet
    links.s.capacity[k, cal.hours_of(d - 1)] = 2222.0
    assert (links.capacity(d)[:, k] == 2222).all()


def test_a_missing_day_takes_the_newest_older_one(links):
    cal, d = links.cal, links.cal.index("2024-06-20")
    k = links.s.links.index(("NL", "DE_LU"))
    links.s.capacity[k, cal.hours_of(d - 1)] = np.nan
    links.s.capacity[k, cal.hours_of(d - 2)] = 3333.0
    assert (links.capacity(d)[:, k] == 3333).all()


def test_a_link_without_flow_for_a_year_is_closed_in_both_directions(links):
    d = links.cal.index("2024-07-05")
    pair = [links.s.links.index(p) for p in (("PL", "DE_LU"), ("DE_LU", "PL"))]
    assert links.exist(d).all()
    links.s.flow[pair[0]] = 0
    assert links.exist(d).all()  # still used the other way
    links.s.flow[pair[1]] = 0
    assert not links.exist(d)[pair].any() and (links.capacity(d)[:, pair] == 0).all()


def test_size_from_flows_counts_a_flow_as_capacity_only_when_the_link_was_full(links):
    d, k, rng = links.cal.index("2024-07-05"), links.s.links.index(("GR", "BG")), np.random.default_rng(0)
    capacity = rng.choice([800.0, 1000.0, 1200.0], links.cal.n_hours)
    wish = rng.uniform(0, 2400, links.cal.n_hours)
    links.s.flow[k] = np.minimum(capacity, wish)
    links.rise[k] = np.where(wish > capacity, 5.0, 0.0)
    assert (links.sized(d)[:, k] == 1000).all()  # the median capacity, although most flows are smaller
    links.rise[k] = 0.0  # never seen full: the largest flow
    recent = links.cal.day <= d - SETTINGS.gate.output_lag
    assert (links.sized(d)[:, k] <= links.s.flow[k, recent].max()).all() and (links.sized(d)[:, k] > 1190).all()
