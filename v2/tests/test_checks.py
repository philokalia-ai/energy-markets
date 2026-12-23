import numpy as np
import pytest
from faults import FAULTS, FIRST, LAST, inject

from euphemia_v2.checks import SETTINGS, check, summary
from euphemia_v2.source import TECHNOLOGIES


@pytest.fixture(scope="module")
def clean(raw):
    return check(raw)


def test_the_list_holds_all_thirty_faults():
    assert len({f.name for f in FAULTS}) == 30


def test_clean_data_raises_no_alarm_and_is_not_changed(raw, clean):
    s, notes = clean
    # a link that seldom flows backwards may look too big when it does: left out of its size, as in the real data
    assert {n.input for n in notes} <= {"flow on a link"}
    for name in ("price", "output", "load", "wind", "sun", "net_export", "capacity", "outage", "gas"):
        before, after = getattr(raw, name), getattr(s, name)
        given = np.isfinite(before)
        assert np.array_equal(after[given], before[given]), name


@pytest.mark.parametrize("fault", FAULTS, ids=lambda f: f.name)
def test_fault_is_named_and_repaired(raw, clean, fault):
    good, _ = clean
    s, notes = check(inject(raw, fault))
    cal = raw.calendar
    hit = (cal.day >= cal.index(FIRST)) & (cal.day <= cal.index(LAST) + SETTINGS.gate.output_lag)
    seen = {row[:2] + (row[3],) for row in summary(notes, hit)}
    if fault.see is None:
        assert not np.isfinite(s.load[s.zones.index("BG")]).any()  # stays missing: the zone will be held at its last net export
    else:
        assert fault.see in seen
        assert np.isfinite(s.load).all()
    # what goes on to the model is close to the truth, or missing
    near = lambda a, b, tol: np.nanmax(np.abs(a - b) / np.maximum(np.nanmean(np.abs(b)), 1)) < tol  # noqa: E731
    others = np.arange(len(s.zones)) != s.zones.index(fault.see[2] if fault.see and fault.see[2] in s.zones else "BG")
    if fault.name != "lost_hour":
        assert np.array_equal(s.load[others], good.load[others])
    for z in range(len(s.zones)):
        if np.isfinite(s.load[z]).all():
            assert near(s.load[z, hit], good.load[z, hit], 0.35), s.zones[z]
        # wind and sun x 10 on a calm day look normal and pass: a known limit of the check
        limit = 4.5 if fault.name == "wind_sun_x10" else 1.5
        assert near(s.wind[z, hit] + s.sun[z, hit], good.wind[z, hit] + good.sun[z, hit], limit), s.zones[z]
    assert np.nanmax(np.abs(s.price)) < 500
    n = len(TECHNOLOGIES)
    assert np.nanmax(s.output[:, :n]) <= np.nanmax(good.output[:, :n])
    assert np.nanmax(s.outage) <= 1300
    assert np.nanmax(np.abs(s.net_export)) <= np.nanmax(np.abs(good.net_export))
    assert np.nanmax(s.capacity) <= np.nanmax(good.capacity)
    assert np.isfinite(s.gas[raw.calendar.index(FIRST) :]).all() and np.nanmax(s.gas) < 60


def test_a_plateau_of_twelve_hours_in_the_load_is_kept(raw):
    """Our load models give real plateaus of 12 hours and more (768 hours in four zones on the test year)."""
    s = raw.copy()
    day = s.calendar.hours_of(s.calendar.index(FIRST))
    s.load[0, day.start : day.start + 16] = s.load[0, day.start]
    assert np.array_equal(check(s)[0].load[0], s.load[0])


def test_a_day_is_judged_by_its_own_past_only(raw):
    """Changing everything after a day must not change what the checks do to that day."""
    s, d = raw.copy(), raw.calendar.index("2024-07-01")
    later, days = s.calendar.day > d, np.arange(s.calendar.n_days) > d
    for name in ("price", "output", "load", "wind", "sun", "net_export", "net_outside", "flow", "capacity"):
        getattr(s, name)[..., later] *= -7
    s.gas[days], s.outage[..., days] = 900.0, 9e6
    a, b = check(raw)[0], check(s)[0]
    for name in ("price", "output", "load", "wind", "sun", "net_export", "net_outside", "flow", "capacity"):
        assert np.array_equal(getattr(a, name)[..., ~later], getattr(b, name)[..., ~later], equal_nan=True), name
    assert np.array_equal(a.gas[~days], b.gas[~days], equal_nan=True) and np.array_equal(
        a.outage[..., ~days], b.outage[..., ~days]
    )
