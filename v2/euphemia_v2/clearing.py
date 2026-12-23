"""One coupled clearing: zones with rising, piecewise linear net supply curves, joined by links with a capacity.

    minimise   sum over zones of the area under the inverse net supply curve up to the net export x_z,  + wear x flows
    subject to x_z = flows out - flows in,   0 <= flow <= capacity

The price of a zone is the dual of its balance. Hours are independent and solved in one linear programme (HiGHS). The curve
is cut into price steps, coarse first, then finer around the solution. `duality_gap` then proves the result on the curves
themselves, without using the solver: it is zero only at the optimum.
"""

import highspy
import numpy as np

from .settings import SETTINGS

S = SETTINGS.clearing
LOW, HIGH = float(S.price_low), float(S.price_high)


def supply_at(prices, curve_price, curve_mw):
    """Net supply at `prices` [n, k] on n curves given by their points [n, m]; constant outside them."""
    n, k = prices.shape
    offset = np.arange(n)[:, None] * 2 * (HIGH - LOW)  # one long axis, one stretch per curve
    ones = np.ones((n, 1))
    p = np.concatenate([ones * (LOW - 1), np.clip(curve_price, LOW, HIGH), ones * (HIGH + 1)], 1)
    q = np.concatenate([curve_mw[:, :1], curve_mw, curve_mw[:, -1:]], 1)
    return np.interp((np.clip(prices, LOW, HIGH) + offset).ravel(), (p + offset).ravel(), q.ravel()).reshape(n, k)


def solve_steps(price, width, lowest, start, stop, capacity, n_zones):
    """The linear programme for given price steps. Row n = hour x zones + zone. price, width [n, step]: EUR/MWh, MW;
    lowest [n]: net supply at the lowest price. Returns the duals [n] and flows [hour, link]."""
    n = len(price)
    hours, n_links = n // n_zones, len(start)
    used = width > 1e-9
    step_row, n_steps, n_flows = np.nonzero(used)[0], int(used.sum()), hours * n_links
    hour = np.repeat(np.arange(hours), n_links)
    leaves, enters = hour * n_zones + np.tile(start, hours), hour * n_zones + np.tile(stop, hours)
    # columns: steps, flows, then shortage at the highest and surplus at the lowest price
    cost = np.r_[price[used], np.full(n_flows, S.wear), np.full(n, HIGH), np.full(n, -LOW)]
    upper = np.r_[width[used], capacity.ravel(), np.full(2 * n, np.inf)]
    flows, short = n_steps + np.arange(n_flows), n_steps + n_flows + np.arange(n)
    row = np.concatenate([step_row, leaves, enters, np.arange(n), np.arange(n)])
    col = np.concatenate([np.arange(n_steps), flows, flows, short, short + n])
    value = np.concatenate([np.ones(n_steps), -np.ones(n_flows), np.ones(n_flows), np.ones(n), -np.ones(n)])
    order = np.lexsort((row, col))

    lp = highspy.HighsLp()
    lp.num_col_, lp.num_row_ = len(cost), n
    lp.col_cost_, lp.col_lower_, lp.col_upper_ = cost, np.zeros(len(cost)), upper
    lp.row_lower_ = lp.row_upper_ = -lowest
    lp.a_matrix_.format_ = highspy.MatrixFormat.kColwise
    lp.a_matrix_.start_ = np.r_[0, np.cumsum(np.bincount(col, minlength=len(cost)))].astype(np.int32)
    lp.a_matrix_.index_, lp.a_matrix_.value_ = row[order].astype(np.int32), value[order]
    solver = highspy.Highs()
    solver.setOptionValue("output_flag", False)
    solver.setOptionValue("threads", 1)
    solver.passModel(lp)
    solver.run()
    if solver.getModelStatus() != highspy.HighsModelStatus.kOptimal:
        raise RuntimeError(f"clearing not solved: {solver.getModelStatus()}")
    solution = solver.getSolution()
    return np.array(solution.row_dual), np.array(solution.col_value)[flows].reshape(hours, n_links)


def clear(curve_price, curve_mw, start, stop, capacity, step):
    """curve_price, curve_mw [hour, zone, point]: rising curves of net supply (supply - demand - fixed export, MW).
    start, stop [link]: zones; capacity [hour, link]. Prices are exact to `step` EUR/MWh.
    Returns price [hour, zone], flow [hour, link], net export [hour, zone]."""
    hours, zones, points = curve_price.shape
    p, q = curve_price.reshape(-1, points), curve_mw.reshape(-1, points)
    row, capacity = np.arange(len(p)), np.maximum(np.nan_to_num(capacity), 0.0)
    grid = np.tile(np.array(S.first_steps, float), (len(p), 1))
    for _ in range(S.rounds):
        mw = supply_at(grid, p, q)
        middle = (grid[:, 1:] + grid[:, :-1]) / 2
        price, flow = solve_steps(middle, np.maximum(np.diff(mw, axis=1), 0), mw[:, 0], start, stop, capacity, zones)
        price = np.clip(price, LOW, HIGH)
        # the widest step touching the price, zone by zone; the next round puts `cells` steps across that range
        below = np.clip((grid < price[:, None] - 1e-9).sum(1) - 1, 0, grid.shape[1] - 2)
        above = np.clip((grid <= price[:, None] + 1e-9).sum(1), 1, grid.shape[1] - 1)
        width = np.maximum(grid[row, below + 1] - grid[row, below], grid[row, above] - grid[row, above - 1])
        if width.max() <= step * 1.01:
            break
        half = np.maximum(width, S.cells / 2 * step)[:, None]
        around = price[:, None] + half * np.linspace(-1, 1, S.cells + 1)
        ends = np.tile([LOW, HIGH], (len(p), 1))
        grid = np.sort(np.clip(np.concatenate([ends, around], 1), LOW, HIGH), axis=1)
    else:
        raise RuntimeError("clearing: price steps did not converge")
    net = np.zeros((hours, zones))
    np.add.at(net, (slice(None), start), flow)
    np.add.at(net, (slice(None), stop), -flow)
    return price.reshape(hours, zones), flow, net


def area_above_zero(left, right, width):
    """Area between zero and the positive part of straight lines from `left` up to `right`."""
    crossing = right**2 / np.where(right > left, 2 * (right - left), 1)
    return np.where(left >= 0, (left + right) / 2, np.where(right <= 0, 0, crossing)) * width


def duality_gap(price, flow, net, curve_price, curve_mw, start, stop, capacity):
    """[hour] EUR: cost of the solution minus the bound its own prices put on every solution. Never negative, zero only at
    the optimum, and computed from the full curves. It is the sum of two kinds of loss:
    zones: supply left out although bid below the price, or taken although bid above it (area to the curve);
    links: price difference left unused by a link that is not full, or power sent towards a lower price.
    """
    hours, zones, points = curve_price.shape
    capacity = np.maximum(np.nan_to_num(capacity), 0.0)
    over = max((flow - capacity).max(), -flow.min(), 0.0)
    if over > S.flow_tolerance:
        raise RuntimeError(f"clearing: a flow is {over:.3f} MW outside its limits")
    curve_price, curve_mw = curve_price.reshape(-1, points), curve_mw.reshape(-1, points)
    n, found = len(curve_price), price.reshape(-1, 1)
    p = np.concatenate([np.full((n, 1), LOW), np.clip(curve_price, LOW, HIGH), np.full((n, 1), HIGH), found], 1)
    p = np.sort(p, axis=1)
    excess = supply_at(p, curve_price, curve_mw) - net.reshape(-1, 1)  # rises with the price, zero where the curve gives x
    left, right, width = excess[:, :-1], excess[:, 1:], np.diff(p, axis=1)
    below = p[:, 1:] <= found
    loss = np.where(below, area_above_zero(left, right, width), area_above_zero(-right, -left, width))
    gain = price[:, stop] - price[:, start] - S.wear
    return loss.reshape(hours, -1).sum(1) + (np.maximum(gain, 0) * capacity - gain * flow).sum(1)
