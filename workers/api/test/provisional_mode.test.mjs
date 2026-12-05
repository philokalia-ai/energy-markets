/* A provisional entsoe day (input_mode 'entsoe+model', bin/daily_forecast.jl MODEL FILL; the older 'entsoe+carry')
 * is the ENTSO-E track:
 * bucketed "announced" with its mode kept (the marker), and ordered like 'entsoe' within a lead. */
import { shapeZone, trackOfInputMode } from "../src/shape.js";

let failures = 0;
const ok = (c, m) => { if (c) console.log("ok - " + m); else { failures++; console.error("FAIL - " + m); } };

ok(trackOfInputMode("entsoe+model") === "announced" && trackOfInputMode("entsoe+carry") === "announced" &&
   trackOfInputMode("entsoe") === "announced", "entsoe+model (and the older entsoe+carry) is the announced (ENTSO-E) track");
const row = (mode, sim) => ({ market_date: "2026-12-01", lead_days: 1n, input_mode: mode, code_version: 46n,
  prediction_made_utc: Date.UTC(2026, 10, 30, 19, 40), date_time_utc: Date.UTC(2026, 10, 30, 22), sim: sim,
  actual: null, mae: null, bias: null, corr: null, is_retro: false, reset_tag: null, gbm: null, stats: null });
const z = shapeZone([row("weather", 80), row("entsoe+model", 90)], "RS");
ok(z.days.length === 2 && z.days[0].input_mode === "entsoe+model" && z.days[1].input_mode === "weather",
   "the model-filled day keeps its mode and sorts first within the lead, like 'entsoe'");
if (failures) { console.error(failures + " failure(s)"); process.exit(1); }
