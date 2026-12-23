import numpy as np

from euphemia_v2.calendar import Calendar


def test_days_are_brussels_days_with_23_and_25_hours():
    cal = Calendar("2024-11-02")
    length = cal.end - cal.first
    assert length[cal.index("2024-03-31")] == 23 and length[cal.index("2024-10-27")] == 25
    assert length[cal.index("2024-06-01")] == 24
    assert str(cal.hours[cal.first[cal.index("2024-07-01")]]) == "2024-06-30 22:00:00"
    assert str(cal.hours[-1]) == "2024-11-02 22:00:00"


def test_lag_finds_the_same_local_hour_over_a_clock_change():
    cal = Calendar("2024-04-03")
    x = np.arange(cal.n_hours, dtype=float)
    monday = cal.hours_of(cal.index("2024-04-01"))
    before = cal.lag(x, 1)[monday]
    assert (cal.hour[before.astype(int)] == np.where(cal.hour[monday] == 2, 3, cal.hour[monday])).all()  # 02:00 was skipped
    assert (cal.day[before.astype(int)] == cal.index("2024-03-31")).all()
    assert np.isnan(cal.lag(x, 5)[: cal.first[4]]).all()


def test_day_mean_needs_more_than_half_a_day():
    cal = Calendar("2023-01-03")
    x = np.ones((1, cal.n_hours))
    x[0, cal.first[1] : cal.first[1] + 12] = np.nan
    assert np.isfinite(cal.day_mean(x)[0]).tolist() == [True, False, True]
