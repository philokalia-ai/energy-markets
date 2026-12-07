"""bin/forecast_health.py on small recorded states (no network): each operational rule fires on its fault and stays
quiet on a healthy slot.

Run:  python3 -m unittest discover -s test -p test_forecast_health.py      (repo-hygiene.yml)
"""
import datetime as dt
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "bin"))
import forecast_health as fh  # noqa: E402

DAY = dt.date(2026, 12, 6)
ZONES = ["AA", "BB"]
HOURS = [(dt.datetime(2026, 12, 5, 22) + dt.timedelta(hours=k)).strftime("%Y-%m-%dT%H:%M:%SZ") for k in range(24)]


def entry(mode="weather", made="2026-12-05T08:57:40Z", tsfm="postsim", issue=None, n=24):
    return {"date": DAY.isoformat(), "lead_days": 1, "input_mode": mode, "prediction_made_utc": made,
            "hours": HOURS, "sim": [100.0] * n + [None] * (24 - n), "tsfm_input_mode": tsfm,
            "tsfm_issue_utc": issue or made}


def log(mode="weather", links=(108, 108), bh=(5183, 5107), at="2026-12-05T09:01:00", extra=()):
    rows = [("08:58:00", "  clearing UTC day 2026-12-05 ..."),
            ("08:58:01", f"✅ Enriched transfer capacity: 3130 implicit rows, +1016 explicit-only rows, 0 aggregate "
                         f"endpoints remapped, -0 stale flow-based border-hours dropped, {bh[0]} in-footprint border-hours"),
            ("08:58:02", f"   ✅ Found {links[0]} directional transfer capacity links"),
            ("08:59:00", "  clearing UTC day 2026-12-06 ..."),
            ("08:59:01", f"✅ Enriched transfer capacity: 48 implicit rows, +92 explicit-only rows, 0 aggregate "
                         f"endpoints remapped, -0 stale flow-based border-hours dropped, {bh[1]} in-footprint border-hours"),
            ("08:59:02", f"   ✅ Found {links[1]} directional transfer capacity links"), *extra]
    out = [f"daily-forecast\tUNKNOWN STEP\t2026-12-05T{t}.1234567Z {m}" for t, m in rows]
    out.append(f"daily-forecast\tUNKNOWN STEP\t{at}.1Z   ✅ DAY {DAY} — wrote 3744 forecast rows across 39 zone(s) "
               f"(24h each; lead_days=1, cv=46, mode={mode})")
    return "\n".join(out) + "\n"


def presence(zones=2, missing_lead=None):
    sl = [{"market_date": (DAY + dt.timedelta(days=k - 1)).isoformat(), "lead_days": k, "input_mode": "weather",
           "rows": 96, "zones": zones if k != missing_lead else zones - 1, "source": "seeded"} for k in range(1, 8)]
    return {"input_mode": "weather", "run_profile": "lead1", "slices": sl}


class ForecastHealth(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def state(self, entries, logs, pres=None):
        d = Path(tempfile.mkdtemp(dir=self.tmp.name))
        (d / "_manifest.json").write_text(json.dumps({"zones": ZONES}))
        for z in ZONES:
            if z in entries:
                (d / f"{z}.json").write_text(json.dumps({"zone": z, "days": [entries[z]]}))
        for i, text in logs.items():
            (d / f"{i}.log").write_text(text)
        if pres is not None:
            (d / "200.presence.json").write_text(json.dumps(pres))
        return fh.Recorded(str(d), str(d))

    def codes(self, src, slot="product"):
        return sorted(p["code"] for p in fh.check(src, slot, DAY))

    def test_healthy_product_is_quiet(self):
        self.assertEqual(self.codes(self.state({z: entry() for z in ZONES}, {200: log()}, presence())), [])

    def test_missing_zone_and_incomplete_zone(self):
        src = self.state({"AA": entry(n=20)}, {200: log()}, presence())
        p = fh.check(src, "product", DAY)
        self.assertEqual([x["code"] for x in p], ["MISSING"])
        self.assertEqual(p[0]["zones"], ["AA", "BB"])

    def test_late_product(self):
        late = "2026-12-05T11:20:00Z"
        src = self.state({z: entry(made=late) for z in ZONES}, {200: log(at="2026-12-05T11:25:00")}, presence())
        self.assertEqual(self.codes(src), ["LATE"])

    def test_reference_made_after_the_gate_is_not_late(self):
        # the LATE bug of the first scoring: the entsoe track clears in the evening by design
        src = self.state({z: entry(mode="entsoe", made="2026-12-05T18:27:00Z", tsfm=None) for z in ZONES},
                         {300: log(mode="entsoe", at="2026-12-05T18:40:00")})
        self.assertEqual(self.codes(src, "reference"), [])

    def test_degraded_network(self):
        src = self.state({z: entry() for z in ZONES}, {200: log(links=(108, 44), bh=(5103, 2108))}, presence())
        p = fh.check(src, "product", DAY)
        self.assertEqual([x["code"] for x in p], ["NETWORK"])
        self.assertIn("44 links", p[0]["text"])

    def test_unreplaced_provisional_network(self):
        src = self.state({z: entry(mode="weather+network") for z in ZONES}, {200: log(mode="weather+network")},
                         presence())
        self.assertEqual(self.codes(src), ["NETWORK"])

    def test_model_filled_reference(self):
        fill = (("19:00:00", "  🌦  model fill (plan): NL load UTC 2026-12-06"),)
        src = self.state({z: entry(mode="entsoe+model", made="2026-12-05T19:35:00Z", tsfm=None) for z in ZONES},
                         {300: log(mode="entsoe+model", at="2026-12-05T19:40:00", extra=fill)})
        p = fh.check(src, "reference", DAY)
        self.assertEqual([x["code"] for x in p], ["INPUTS"])
        self.assertIn("NL load", p[0]["text"])

    def test_writer_not_found(self):
        self.assertEqual(self.codes(self.state({z: entry() for z in ZONES}, {}, presence())), ["LEADS", "WRITER"])

    def test_timestral_pregate_and_stale(self):
        src = self.state({"AA": entry(tsfm="pregate0630"), "BB": entry(issue="2026-12-05T08:00:00Z")},
                         {200: log()}, presence())
        p = [x for x in fh.check(src, "product", DAY)]
        self.assertEqual(sorted((x["code"], tuple(x["zones"])) for x in p),
                         [("TIMESTRAL", ("AA",)), ("TIMESTRAL", ("BB",))])

    def test_leads_from_presence(self):
        src = self.state({z: entry() for z in ZONES}, {200: log()}, presence(missing_lead=4))
        p = fh.check(src, "product", DAY)
        self.assertEqual([x["code"] for x in p], ["LEADS"])
        self.assertIn("leads 4", p[0]["text"])

    def test_shadow_drift(self):
        d = Path(self.tmp.name)
        (d / "_manifest.json").write_text(json.dumps({"zones": ZONES}))
        prev = {"date": (DAY - dt.timedelta(days=1)).isoformat(), "lead_days": 1, "input_mode": "weather",
                "hours": HOURS, "actual": [80.0] * 24}
        for z in ZONES:
            (d / f"{z}.json").write_text(json.dumps({"zone": z, "days": [entry(), prev]}))
        src = fh.Recorded(str(d), str(d))

        def shadow(prices):
            f = d / "shadow.csv"
            f.write_text("zone,date_time_utc,price_eur_mwh\n" + "".join(
                f"{z},{h},{prices[z]}\n" for z in ZONES for h in HOURS))
            return [p["code"] for p in fh.shadow_check(src, "product", DAY, str(f))]
        self.assertEqual(shadow({"AA": 110.0, "BB": 90.0}), [])          # small drift
        self.assertEqual(shadow({"AA": 250.0, "BB": 100.0}), ["SHADOW"])  # one zone > EUR 100 apart
        # a re-run that wrote nothing, or nothing for one zone, is never read as healthy
        (d / "shadow.csv").write_text("zone,date_time_utc,price_eur_mwh\n")
        p = fh.shadow_check(src, "product", DAY, str(d / "shadow.csv"))
        self.assertEqual([(x["code"], x["zones"]) for x in p], [("SHADOW", ["AA", "BB"])])
        (d / "shadow.csv").write_text("zone,date_time_utc,price_eur_mwh\n" + "".join(f"AA,{h},100\n" for h in HOURS))
        p = fh.shadow_check(src, "product", DAY, str(d / "shadow.csv"))
        self.assertEqual([(x["code"], x["zones"]) for x in p], [("SHADOW", ["BB"])])

    def test_shadow_job_holds_no_secret_and_reads_only_the_tape(self):
        import yaml
        root = Path(__file__).resolve().parent.parent / ".github/workflows"
        job = yaml.safe_load((root / "forecast-shadow.yml").read_text())["jobs"]["shadow"]
        self.assertNotIn("secrets.", json.dumps(job))
        self.assertNotIn("token", json.dumps(job).lower())
        # the re-run's weather is the writer's tape: open-meteo is unreachable to it
        for k in ("EUPHEMIA_OPENMETEO_URL", "EUPHEMIA_OPENMETEO_PREVRUNS_URL", "EUPHEMIA_OPENMETEO_ARCHIVE_URL"):
            self.assertTrue(job["env"][k].startswith("http://127.0.0.1:9/"), k)
        product = next(st for st in job["steps"] if st.get("name") == "Shadow of the product slot")
        self.assertIn("PRODUCT_TAPE", product["if"])
        self.assertIn("product-weather-tape.duckdb", product["env"]["EUPHEMIA_WEATHER_DUCKDB"])
        # ... and every live forecast keeps that tape, unconditionally: daily_forecast.jl main() writes it next to its
        # results DuckDB (no switch), and daily-forecast.yml uploads that file
        repo = root.parent.parent
        self.assertIn("weather_tape_start!(weather_tape_file(Euphemia.RESULTS_DB_PATH[]))",
                      (repo / "bin/daily_forecast.jl").read_text())
        for wf in root.glob("*.yml"):
            self.assertNotIn("WEATHER_TAPE", wf.read_text(), wf.name)
        daily = yaml.safe_load((root / "daily-forecast.yml").read_text())
        job = next(j for j in daily["jobs"].values()
                   if any(st.get("name") == "Generate daily forecasts" for st in j.get("steps", [])))
        gen = next(st for st in job["steps"] if st.get("name") == "Generate daily forecasts")
        self.assertEqual(gen["env"]["EUPHEMIA_RESULTS_DB"], "${{ env.RUN_DIR }}/results.duckdb")
        self.assertEqual(job["env"]["RUN_DIR"], "${{ github.workspace }}/run-local")
        up = next(st for st in job["steps"] if st.get("name") == "Upload weather tape")
        self.assertEqual(up["with"]["name"], "weather-tape")
        self.assertEqual(up["with"]["path"], "run-local/weather-tape.duckdb")
        self.assertIn("hashFiles('run-local/weather-tape.duckdb')", up["if"])

    def test_shadow_inputs_name_the_writer_and_its_tape(self):
        src = self.state({z: entry() for z in ZONES}, {150: log(at="2026-12-05T08:20:00"), 200: log()}, presence())
        (Path(src.runs_dir) / "200.weather-tape.duckdb").write_bytes(b"tape")
        out = Path(self.tmp.name) / "tapes"
        got = fh.shadow_inputs(src, "product", DAY, str(out))
        self.assertEqual(got["issue"], "2026-12-05T08:57:40")
        self.assertEqual(got["writer"], "run 200")        # the write at/after the published issue, not the earlier one
        self.assertEqual(Path(got["tape"]).read_bytes(), b"tape")
        self.assertEqual(Path(got["tape"]).name, "product-weather-tape.duckdb")
        # a writer without a tape: no tape (the shadow then says the slot was not cross-checked)
        (Path(src.runs_dir) / "200.weather-tape.duckdb").unlink()
        self.assertEqual(fh.shadow_inputs(src, "product", DAY, str(out))["tape"], "")
        # nothing published (the zones answer, none lists the day): nothing to re-run
        other = dict(entry(), date=(DAY - dt.timedelta(days=1)).isoformat())
        self.assertEqual(fh.shadow_inputs(self.state({z: other for z in ZONES}, {200: log()}), "product", DAY,
                                          str(out))["issue"], "")
        # no zone answered: not "nothing published" but an error
        with self.assertRaisesRegex(fh.ForecastAPIError, "answered for none of its 2 zones"):
            fh.shadow_inputs(self.state({}, {200: log()}), "product", DAY, str(out))

    def test_gate_time_is_brussels_noon(self):
        self.assertEqual(fh.gate_utc(DAY), dt.datetime(2026, 12, 5, 11, tzinfo=dt.timezone.utc))
        self.assertEqual(fh.gate_utc(dt.date(2026, 7, 1)), dt.datetime(2026, 6, 30, 10, tzinfo=dt.timezone.utc))


class LiveSource(unittest.TestCase):
    """The live source's failure modes (no network: `gh` and urllib are stubbed)."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.src = fh.Live("https://api.invalid/api", "o/r")

    def test_gh_is_bounded_and_named(self):
        import subprocess
        from unittest import mock
        with mock.patch.object(fh.subprocess, "run", side_effect=subprocess.TimeoutExpired(["gh"], 120)) as run:
            with self.assertRaisesRegex(fh.GitHubError, "timed out after 120 s"):
                self.src._gh("run", "view", "1", "--log")
        self.assertEqual(run.call_args.kwargs["timeout"], fh.GH_TIMEOUT_S)
        gone = subprocess.CalledProcessError(1, ["gh"], stderr="failed to get run log: HTTP 410: Server Error (x)\n")
        with mock.patch.object(fh.subprocess, "run", side_effect=gone):
            self.assertIsNone(self.src._log("1"))           # a deleted log: that run is passed over
        down = subprocess.CalledProcessError(1, ["gh"], stderr="HTTP 502: Bad Gateway\n")
        with mock.patch.object(fh.subprocess, "run", side_effect=down):
            with self.assertRaisesRegex(fh.GitHubError, "HTTP 502"):
                self.src._log("1")                          # any other failure is GitHub's, and says so

    def test_api_answers_are_cached(self):
        import io
        from unittest import mock
        src = fh.Live("https://api.invalid/api", "o/r", cache_dir=self.tmp.name)
        with mock.patch.object(fh.urllib.request, "urlopen", return_value=io.BytesIO(b'{"zones": ["AA"]}')) as u:
            self.assertEqual(src.zones(), ["AA"])
            self.assertEqual(src.zones(), ["AA"])
            self.assertEqual(fh.Live("https://api.invalid/api", "o/r", cache_dir=self.tmp.name).zones(), ["AA"])
        self.assertEqual(u.call_count, 1)
        with mock.patch.object(fh.urllib.request, "urlopen", side_effect=OSError("timed out")):
            with self.assertRaisesRegex(fh.ForecastAPIError, "manifest: timed out"):
                self.src.zones()

    def test_writer_search_passes_over_deleted_logs_and_stops_at_later_runs(self):
        made = fh.P("2026-12-05T08:57:40Z")

        def never():
            raise AssertionError("a run created after the write was read")
        runs = [{"id": "1", "url": "run 1", "created": fh.P("2026-12-05T08:00:00Z"), "log": lambda: None},
                {"id": "2", "url": "run 2", "created": fh.P("2026-12-05T08:50:00Z"), "log": lambda: log()},
                {"id": "3", "url": "run 3", "created": fh.P("2026-12-05T10:00:00Z"), "log": never}]
        w = fh.find_writer(runs, DAY, "weather", made)
        self.assertEqual(w[1]["url"], "run 2")

    def test_issue_only_reads_no_run(self):
        class Src:
            def zones(self):
                return ZONES

            def zone(self, z):
                return {"days": [entry()]}

            def runs(self, *a):
                raise AssertionError("--issue-only read the runs")
        got = fh.shadow_inputs(Src(), "product", DAY, self.tmp.name, issue_only=True)
        self.assertEqual(got, {"issue": "2026-12-05T08:57:40", "writer": "", "tape": ""})

    def test_tape_failure_says_what_could_not_be_read(self):
        import contextlib, io, os
        from unittest import mock
        for err, said in ((fh.GitHubError("`gh run view 9 --log`: HTTP 502"), "GitHub could not be read"),
                          (fh.ForecastAPIError("manifest: timed out"), "the forecast API could not be read")):
            out = io.StringIO()
            with mock.patch.object(fh, "shadow_inputs", side_effect=err), \
                 mock.patch.dict(os.environ, {"GITHUB_REPOSITORY": "o/r"}), \
                 mock.patch.object(sys, "argv", ["fh", "--slot", "product", "--day", "2026-12-06", "--tape", "t"]), \
                 contextlib.redirect_stderr(out), self.assertRaises(SystemExit) as ex:
                fh.main()
            self.assertEqual(ex.exception.code, 2)
            self.assertIn(said, out.getvalue())


if __name__ == "__main__":
    unittest.main()
