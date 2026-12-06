#!/usr/bin/env python3
"""forecast_health.py — the health gate of a published forecast slot (.github/workflows/forecast-health.yml).

Observes only: the public API (lead 1), the day's daily-forecast.yml runs (their logs and `presence` artifacts). It
never re-runs anything, never reads Postgres or the extract store, and writes nothing but its own report. It alarms
on operational state only (did the slot publish, on time, on a complete network, with its own inputs and the postsim
overlay); whether the physics is plausible is the shadow's question (bin/asof_replay.jl). Rules: docs/forecast-health.md.

Slots (delivery day D = the day after the check's UTC date):
  product    the published lead-1 line: weather-track physics + Timestral overlay. Checked 11:50 UTC on D-1.
  reference  the entsoe-track lead-1 slice. Checked 22:15 UTC on D-1.

usage:
  forecast_health.py --slot product|reference [--day D] [--out problems.json]
      live: API from $FORECAST_API (default https://api.philokalia.ai/api), runs via `gh` ($GITHUB_REPOSITORY)
  forecast_health.py --slot S --day D --api-dir DIR --runs-dir DIR [--out problems.json]
      recorded state: DIR/<ZONE>.json + _manifest.json; DIR/<run id>.log[.gz]|.txt, DIR/<run id>.presence.json
  forecast_health.py --slot S --day D --tape DIR [--api-dir DIR --runs-dir DIR]
      the shadow's inputs: PRODUCT_ISSUE=, PRODUCT_WRITER=, PRODUCT_TAPE= (the writer run's weather tape, or empty)
  forecast_health.py --slot S --day D --shadow prices.csv [--api-dir DIR] [--out problems.json]
      the shadow's rule only: the published lead-1 physics against the as-of re-run (bin/asof_replay.jl --prices-csv)

Prints one line per problem; writes a JSON list of problems {code, slot, day, text, zones, link}. Exit 0 whether or
not a rule fires (the workflow alarms on the list); exit non-zero only when the gate itself cannot run.
"""
import argparse, collections, datetime as dt, glob, gzip, json, os, re, subprocess, sys, tempfile
import urllib.request
from zoneinfo import ZoneInfo

UTC = dt.timezone.utc
BRUSSELS = ZoneInfo("Europe/Brussels")
NET_RATIO = 0.9            # links / in-footprint border-hours of UTC day D against UTC day D-1 (docs/forecast-health.md)
# SHADOW: a zone drifts when mean |published - shadow| over D's hours exceeds max(DRIFT_MIN, DRIFT_REL x its mean
# settled price on D-1); alarm on DRIFT_ZONES drifting zones or one zone above DRIFT_ANY
DRIFT_MIN, DRIFT_REL, DRIFT_ZONES, DRIFT_ANY = 25.0, 0.25, 3, 100.0
BASE = {"product": "weather", "reference": "entsoe"}


def P(s):
    return dt.datetime.fromisoformat(s.replace("Z", "+00:00"))


def hourly(ts, vals):
    """UTC hour -> value; quarter-hours averaged only when all 4 are present (the live scoring rule)."""
    h, q = {}, collections.defaultdict(list)
    if not ts or not vals:
        return h
    step = (P(ts[1]) - P(ts[0])).total_seconds() if len(ts) > 1 else 3600
    for t, v in zip(ts, vals):
        if v is None:
            continue
        T = P(t)
        if step < 3600:
            q[T.replace(minute=0)].append(v)
        else:
            h[T] = v
    for H, vs in q.items():
        if len(vs) == 4:
            h[H] = sum(vs) / 4
    return h


def gate_utc(day):
    """D-1 12:00 Brussels: the auction gate and the provisional deadline of bin/daily_forecast.jl."""
    d1 = day - dt.timedelta(days=1)
    return dt.datetime(d1.year, d1.month, d1.day, 12, tzinfo=BRUSSELS).astimezone(UTC)


# ------------------------------------------------------------------------------------------------ sources
class Recorded:
    """A recorded state: an API dump and run logs/presence files in directories."""
    def __init__(self, api_dir, runs_dir):
        self.api_dir, self.runs_dir = api_dir, runs_dir

    def zones(self):
        return _json_or_none(os.path.join(self.api_dir, "_manifest.json"))["zones"]

    def zone(self, z):
        return _json_or_none(os.path.join(self.api_dir, z + ".json"))

    def runs(self, day, slot):
        out = []
        for f in sorted(glob.glob(os.path.join(self.runs_dir, "*"))):
            m = re.match(r"(\d+)\.(log|log\.gz|txt)$", os.path.basename(f))
            if m:
                out.append({"id": m.group(1), "url": f"run {m.group(1)}", "log": lambda f=f: _read(f),
                            "presence": lambda i=m.group(1): _json_or_none(os.path.join(self.runs_dir, i + ".presence.json"))})
        return out

    def tape(self, i, path):
        f = os.path.join(self.runs_dir, i + ".weather-tape.duckdb")
        return _copy(f, path) if os.path.exists(f) else None


def _read(f):
    with (gzip.open(f, "rt", errors="replace") if f.endswith(".gz") else open(f, errors="replace")) as io:
        return io.read()


def _json_or_none(f):
    if not os.path.exists(f):
        return None
    with open(f) as io:
        return json.load(io)


def _copy(a, b):
    os.makedirs(os.path.dirname(b) or ".", exist_ok=True)
    with open(a, "rb") as i, open(b, "wb") as o:
        o.write(i.read())
    return b


class Live:
    """The live state: the public API and the day's daily-forecast.yml runs through `gh`."""
    def __init__(self, api, repo):
        self.api, self.repo, self._cache = api.rstrip("/"), repo, {}

    def _get(self, path):
        # the API's edge answers 403 to urllib's default User-Agent
        req = urllib.request.Request(f"{self.api}/v1/{path}", headers={"User-Agent": "euphemia-forecast-health"})
        with urllib.request.urlopen(req, timeout=60) as r:
            return json.load(r)

    def zones(self):
        return self._get("manifest")["zones"]

    def zone(self, z):
        try:
            return self._get(f"zones/{z}")
        except Exception as e:     # a zone the API does not serve is a MISSING zone, not a gate error
            print(f"  (zone {z}: {e})", file=sys.stderr)
            return None

    def _gh(self, *a):
        return subprocess.run(["gh", *a, "-R", self.repo], check=True, capture_output=True, text=True).stdout

    def runs(self, day, slot):
        issue = (day - dt.timedelta(days=1)).isoformat()
        rs = json.loads(self._gh("run", "list", "--workflow", "daily-forecast.yml", "--created", issue, "-L", "100",
                                 "--json", "databaseId,createdAt,status,url"))
        out = []
        for r in sorted(rs, key=lambda r: r["createdAt"]):
            if r["status"] != "completed":
                continue
            i = str(r["databaseId"])
            out.append({"id": i, "url": r["url"], "log": lambda i=i: self._gh("run", "view", i, "--log"),
                        "presence": lambda i=i: self._presence(i)})
        return out

    def tape(self, i, path):
        """The run's `weather-tape` artifact saved at `path`, or None when the run kept none."""
        with tempfile.TemporaryDirectory() as d:
            try:
                self._gh("run", "download", i, "-n", "weather-tape", "-D", d)
            except subprocess.CalledProcessError:
                return None
            f = os.path.join(d, "weather-tape.duckdb")
            return _copy(f, path) if os.path.exists(f) else None

    def _presence(self, i):
        with tempfile.TemporaryDirectory() as d:
            try:
                self._gh("run", "download", i, "-n", "presence", "-D", d)
            except subprocess.CalledProcessError:
                return None
            return _json_or_none(os.path.join(d, "presence.json"))


# ------------------------------------------------------------------------------------------------ log parsing
LINE = re.compile(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.\d+)?Z (.*)$")


def log_lines(text):
    for raw in text.splitlines():
        m = LINE.search(raw)
        if m:
            yield dt.datetime.fromisoformat(m.group(1)).replace(tzinfo=UTC), m.group(2)


def find_writer(runs, day, mode, made):
    """The run whose log wrote the published lead-1 slice: the first `DAY D — wrote … lead_days=1 … mode=<mode>`
    line at or after the slice's issue time (no-clobber: a later identical write would be a replacement)."""
    pat = re.compile(rf"DAY {day.isoformat()} — wrote (\d+) forecast rows across (\d+) zone.*lead_days=1, cv=(\d+), "
                     rf"mode=([\w+]+)\)")
    best = None
    for r in runs:
        lines = list(log_lines(r["log"]()))
        for k, (ts, msg) in enumerate(lines):
            m = pat.search(msg)
            if m and m.group(4) == mode and (made is None or ts >= made - dt.timedelta(seconds=5)):
                if best is None or ts < best[0]:
                    best = (ts, r, lines[:k + 1])
    return best


def network(lines, day):
    """Links and in-footprint border-hours of the last clears of UTC days D and D-1 before the write line, and any
    JAO-not-ready line for D."""
    st, cur, jao = {}, None, None
    for _, msg in lines:
        m = re.search(r"clearing UTC day (\d{4}-\d\d-\d\d)", msg)
        if m:
            cur = m.group(1)
            st[cur] = {}
            continue
        m = re.search(r"Enriched transfer capacity: (\d+) implicit rows.*?(\d+) in-footprint border-hours", msg)
        if m and cur:
            st[cur].setdefault("bh", int(m.group(2)))
        if "no in-footprint borders" in msg and cur:
            st[cur].update(bh=0, links=0)
        m = re.search(r"Found (\d+) directional transfer capacity links", msg)
        if m and cur:
            st[cur].setdefault("links", int(m.group(1)))
        if f"network for UTC {day.isoformat()}" in msg and "JAO NOT ready" in msg:
            jao = msg.strip()
    return st.get(day.isoformat(), {}), st.get((day - dt.timedelta(days=1)).isoformat(), {}), jao


def fill_lines(lines):
    return sorted({m.group(1).strip() for _, msg in lines
                   for m in [re.search(r"model fill \(plan\): (.*)$", msg) or re.search(r"short D-1 feed\(s\): (.*?) —", msg)]
                   if m})


# ------------------------------------------------------------------------------------------------ rules
def published(src, slot, day):
    """The zones the API lists and, per zone, the published lead-1 entry of the slot's track for `day`."""
    zones = src.zones()
    entry = {}
    for z in zones:
        d = src.zone(z)
        if d is None:
            continue
        es = [e for e in d.get("days", []) if e.get("date") == day.isoformat() and e.get("lead_days") == 1
              and (e.get("input_mode") or "").split("+")[0] == BASE[slot]]
        if es:
            entry[z] = max(es, key=lambda e: e.get("prediction_made_utc") or "")
    return zones, entry


def shadow_inputs(src, slot, day, tape_dir):
    """What the shadow re-runs: the published slice's issue time, the run that wrote it, and that run's weather tape
    (the open-meteo answers it used: every daily_forecast.jl run keeps them, daily-forecast.yml uploads them) saved
    under `tape_dir`."""
    zones, entry = published(src, slot, day)
    made = [P(e["prediction_made_utc"]) for e in entry.values() if e.get("prediction_made_utc")]
    if not made:
        # nothing published, or nothing answered: an API that answered for no zone is an error, never "not
        # published" (asof-history.yml re-runs a day with no published product at the slot's nominal issue)
        if not any(src.zone(z) is not None for z in zones):
            raise RuntimeError(f"the forecast API answered for none of its {len(zones)} zones: "
                               f"cannot tell whether {slot} {day} was published")
        return {"issue": "", "writer": "", "tape": ""}
    mode = collections.Counter(e["input_mode"] for e in entry.values()).most_common(1)[0][0]
    w = find_writer(src.runs(day, slot), day, mode, max(made))
    run = w[1] if w else None
    tape = src.tape(run["id"], os.path.join(tape_dir, f"{slot}-weather-tape.duckdb")) if run else ""
    return {"issue": max(made).strftime("%Y-%m-%dT%H:%M:%S"), "writer": run["url"] if run else "", "tape": tape or ""}


def check(src, slot, day):
    base = BASE[slot]
    probs = []

    def alarm(code, text, zones=(), link=""):
        probs.append({"code": code, "slot": slot, "day": day.isoformat(), "text": text, "zones": sorted(zones),
                      "link": link})

    zones, entry = published(src, slot, day)

    # MISSING
    short = [z for z in zones if z not in entry or len(hourly(entry[z]["hours"], entry[z].get("sim"))) < 24]
    if short:
        what = "not published" if len(short) == len(zones) else f"missing or incomplete in {len(short)} zone(s)"
        alarm("MISSING", f"{slot} lead-1 {base} slice for {day}: {what}", short)
    if not entry:
        return probs
    modes = collections.Counter(e["input_mode"] for e in entry.values())
    mode = modes.most_common(1)[0][0]
    made = max(P(e["prediction_made_utc"]) for e in entry.values() if e.get("prediction_made_utc"))

    # LATE (product: the published line must exist by the gate; the reference track clears after it by design)
    late = [z for z, e in entry.items() if slot == "product" and e.get("prediction_made_utc")
            and P(e["prediction_made_utc"]) > gate_utc(day)]
    if late:
        alarm("LATE", f"{slot} physics for {day} made {made:%H:%M}Z, after the gate {gate_utc(day):%H:%M}Z", late)

    # WRITER, NETWORK, INPUTS (the run that wrote the slice)
    runs = src.runs(day, slot)
    w = find_writer(runs, day, mode, made)
    link = w[1]["url"] if w else ""
    if w is None:
        alarm("WRITER", f"no daily-forecast run of {day - dt.timedelta(days=1)} logged the write of the {slot} "
                        f"lead-1 '{mode}' slice for {day} (made {made:%H:%M}Z): its network and inputs are unverified")
    reasons = [r for r in mode.split("+")[1:]]
    if slot == "product":
        nd, np_, jao = network(w[2], day) if w else ({}, {}, None)
        bad = []
        if "network" in reasons:
            bad.append("the provisional 'weather+network' slice was never replaced")
        if nd and np_:
            if nd.get("links", 0) < NET_RATIO * np_.get("links", 0):
                bad.append(f"{nd.get('links')} links for UTC {day} vs {np_.get('links')} for the day before")
            if nd.get("bh", 0) < NET_RATIO * np_.get("bh", 0):
                bad.append(f"{nd.get('bh')} in-footprint border-hours vs {np_.get('bh')}")
        if jao:
            bad.append(jao)
        if bad:
            alarm("NETWORK", f"{slot} {day}: cleared on an incomplete network — " + "; ".join(bad), (), link)
    other = [r for r in reasons if r != "network"]
    if other:
        fl = fill_lines(w[2]) if w else []
        alarm("INPUTS", f"{slot} {day}: published as '{mode}' (inputs {', '.join(other)})" +
              (f": {'; '.join(fl)}" if fl else ""), (), link)

    # TIMESTRAL (product)
    if slot == "product":
        nots = sorted(z for z, e in entry.items() if e.get("tsfm_input_mode") != "postsim")
        if nots:
            got = collections.Counter(str(entry[z].get("tsfm_input_mode")) for z in nots)
            alarm("TIMESTRAL", f"product {day}: overlay is not postsim ({', '.join(f'{k} ×{v}' for k, v in got.items())})",
                  nots)
        stale = sorted(z for z, e in entry.items() if e.get("tsfm_input_mode") == "postsim" and e.get("tsfm_issue_utc")
                       and e.get("prediction_made_utc") and P(e["tsfm_issue_utc"]) < P(e["prediction_made_utc"]) - dt.timedelta(minutes=1))
        if stale:
            alarm("TIMESTRAL", f"product {day}: overlay issued before the physics slice it should carry (replaced later)",
                  stale)

    # LEADS (product): the presence artifact of the day's last weather-track run
    if slot == "product":
        pres = None
        for r in reversed(runs):
            p = r["presence"]()
            if p and p.get("input_mode") == "weather":
                pres = (r, p)
                break
        if pres is None:
            alarm("LEADS", f"product {day}: no presence artifact of a weather-track run — leads 2-7 unverified")
        else:
            have = collections.defaultdict(int)
            for s in pres[1].get("slices", []):
                if s["input_mode"] == "weather" and s["source"] != "not_transferred":
                    have[(s["market_date"], s["lead_days"])] = max(have[(s["market_date"], s["lead_days"])], s["zones"])
            lack = [k for k in range(2, 8) if have[((day + dt.timedelta(days=k - 1)).isoformat(), k)] < len(zones)]
            if lack:
                alarm("LEADS", f"product {day}: leads {', '.join(map(str, lack))} lack zones in the store "
                               f"(presence of {pres[0]['url']})", (), pres[0]["url"])
    return probs


def shadow_check(src, slot, day, csv_path):
    """SHADOW: the published lead-1 physics against the as-of re-run of the same slot (bin/asof_replay.jl). Never
    against the settled prices of D: a model weakness that the re-run shares is not a run fault."""
    import csv
    base = BASE[slot]
    probs = []
    q = collections.defaultdict(lambda: collections.defaultdict(list))
    with open(csv_path) as io:
        for r in csv.DictReader(io):
            q[r["zone"]][P(r["date_time_utc"]).replace(minute=0)].append(float(r["price_eur_mwh"]))
    shadow = {z: {H: sum(v) / len(v) for H, v in hs.items() if len(v) in (1, 4)} for z, hs in q.items()}
    drift, scale, unmatched = {}, {}, []
    for z in src.zones():
        d = src.zone(z)
        if d is None:
            continue
        es = [e for e in d.get("days", []) if e.get("date") == day.isoformat() and e.get("lead_days") == 1
              and (e.get("input_mode") or "").split("+")[0] == base]
        if not es:
            continue
        pub = hourly(max(es, key=lambda e: e.get("prediction_made_utc") or "")["hours"],
                     max(es, key=lambda e: e.get("prediction_made_utc") or "").get("sim"))
        ds = [abs(v - shadow[z][H]) for H, v in pub.items() if H in shadow.get(z, {})]
        if len(ds) < 20:
            unmatched.append(z)   # published, but the re-run wrote no (complete) prices for it
            continue
        prev = [e for e in d.get("days", []) if e.get("date") == (day - dt.timedelta(days=1)).isoformat()
                and e.get("actual")]
        act = hourly(prev[0]["hours"], prev[0]["actual"]).values() if prev else []
        drift[z] = sum(ds) / len(ds)
        scale[z] = max(DRIFT_MIN, DRIFT_REL * abs(sum(act) / len(act))) if act else DRIFT_MIN
    if unmatched:
        probs.append({"code": "SHADOW", "slot": slot, "day": day.isoformat(), "zones": sorted(unmatched), "link": "",
                      "text": f"{slot} {day}: not cross-checked in {len(unmatched)} published zone(s): the as-of re-run "
                              "wrote no prices for them (the re-run failed or lacked an input; see the run)"})
    if not drift:
        return probs
    bad = {z: drift[z] for z in drift if drift[z] > scale[z]}
    if len(bad) >= DRIFT_ZONES or any(v > DRIFT_ANY for v in drift.values()):
        top = sorted(drift.items(), key=lambda x: -x[1])[:8]
        probs.append({"code": "SHADOW", "slot": slot, "day": day.isoformat(), "zones": sorted(bad), "link": "",
                      "text": f"{slot} {day}: the published physics differs from the as-of re-run of the same slot in "
                              f"{len(bad)} zone(s) — the live run read a state other than the one published by its "
                              "issue time. Mean |published − shadow| €/MWh: " +
                              ", ".join(f"{z} {v:.0f}" for z, v in top)})
    return probs


def main():
    a = argparse.ArgumentParser()
    a.add_argument("--slot", required=True, choices=sorted(BASE))
    a.add_argument("--day", help="delivery day (default: the UTC date of the check + 1 day)")
    a.add_argument("--api-dir")
    a.add_argument("--runs-dir")
    a.add_argument("--shadow", help="CSV of the as-of re-run's prices (zone, date_time_utc, price_eur_mwh)")
    a.add_argument("--tape", metavar="DIR", help="print the shadow's inputs as KEY=value lines (the published issue, "
                   "the writer run, its weather tape saved under DIR)")
    a.add_argument("--out")
    o = a.parse_args()
    day = dt.date.fromisoformat(o.day) if o.day else (dt.datetime.now(UTC).date() + dt.timedelta(days=1))
    if o.api_dir:
        src = Recorded(o.api_dir, o.runs_dir or o.api_dir)
    else:
        src = Live(os.environ.get("FORECAST_API", "https://api.philokalia.ai/api"), os.environ["GITHUB_REPOSITORY"])
    if o.tape:
        k = o.slot.upper()
        for key, v in shadow_inputs(src, o.slot, day, o.tape).items():
            print(f"{k}_{key.upper()}={v}")
        return
    probs = shadow_check(src, o.slot, day, o.shadow) if o.shadow else check(src, o.slot, day)
    for p in probs:
        print(f"{p['code']}: {p['text']}" + (f" [{', '.join(p['zones'])}]" if p["zones"] else ""))
    if not probs:
        print(f"{o.slot} {day}: healthy")
    if o.out:
        with open(o.out, "w") as io:
            json.dump(probs, io, indent=1)


if __name__ == "__main__":
    main()
