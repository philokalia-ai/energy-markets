/* The API and the site publish lead 1 only, and the site's live score comes from the scoreboard.
 *  - shapeZone / shapeScoreboard / shapeMap drop leads 2–7 (the parquet still carries them);
 *  - the books route serves no day after tomorrow (Europe/Athens): a later book is a lead 2–7 clear;
 *  - web/live-score.js pools the since-freeze, lead-1, weather-track Timestral rows as a ratio of
 *    sums against the D-1 naive, ignores every other row, and fills [data-live-score] (or says the
 *    score is not available; it never writes a number of its own).
 */
import { readFileSync } from "fs";
import { fileURLToPath } from "url";
import { dirname, join } from "path";
import vm from "vm";

import { shapeZone, shapeScoreboard, shapeMap, PUBLISHED_LEAD } from "../src/shape.js";
import worker, { latestPublishedBookDate } from "../src/index.js";

const here = dirname(fileURLToPath(import.meta.url));
let failures = 0;
function ok(cond, msg) { if (!cond) { failures++; console.error("FAIL: " + msg); } else { console.log("ok - " + msg); } }

ok(PUBLISHED_LEAD === 1, "PUBLISHED_LEAD is 1");

// ---- zone payload ----
const zr = (date, lead, mode, hour) => ({ market_date: date, lead_days: BigInt(lead), input_mode: mode,
  code_version: 46n, prediction_made_utc: new Date("2026-12-04T06:40:00Z"),
  date_time_utc: new Date(date + "T" + String(hour).padStart(2, "0") + ":00:00Z"),
  sim: 100 + lead, actual: null, gbm: null, stats: null, mae: null, bias: null, corr: null });
const zone = shapeZone([zr("2026-12-07", 3, "weather", 0), zr("2026-12-06", 2, "weather", 0),
  zr("2026-12-05", 1, "weather", 0), zr("2026-12-05", 1, "weather", 1), zr("2026-12-05", 1, "entsoe", 0),
  zr("2026-12-05", 2, "entsoe_persist", 0)], "GR");
ok(zone.days.length === 2 && zone.days.every((d) => d.lead_days === 1), "zone: lead-1 days only");
ok(zone.days[0].input_mode === "entsoe" && zone.days[1].hours.length === 2, "zone: lead-1 days keep their modes and hours");

// ---- scoreboard payload ----
const man = { updated_at: "2026-12-05T11:42:08Z", code_version: 46, zones: ["GR"] };
const br = (lead, window) => ({ zone: "GR", lead_days: BigInt(lead), window: window, input_mode: "weather",
  n_days: 10n, mae: 50, bias: -1, corr: 0.8, code_version: 46n });
const board = shapeScoreboard([br(1, "all"), br(2, "all"), br(7, "since_freeze"), br(1, "since_freeze")], man);
ok(board.scores.length === 2 && board.scores.every((s) => s.lead_days === 1), "scoreboard: lead-1 rows only");

// ---- map payload ----
const mr = (date, zoneName, lead, track) => ({ market_date: date, zone: zoneName, track: track, sim: 100, act: null,
  err_pct: null, mae: null, corr: null, lead: BigInt(lead), made: new Date("2026-12-05T06:42:08Z") });
const map = shapeMap([mr("2026-12-06", "GR", 1, "predicted"), mr("2026-12-06", "BG", 2, "predicted"),
  mr("2026-12-12", "GR", 7, "predicted"), mr("2026-12-12", "BG", 7, "announced")], man);
ok(map.days.length === 1 && map.days[0].date === "2026-12-06", "map: no day that only deeper leads reach");
ok(Object.keys(map.days[0].zones).join() === "GR", "map: a zone-day at lead 2 is left out");

// ---- books: nothing after tomorrow (Europe/Athens) ----
ok(latestPublishedBookDate(new Date("2026-12-05T21:59:00Z")) === "2026-12-06", "books: 23:59 Athens on 5 Dec -> 6 Dec");
ok(latestPublishedBookDate(new Date("2026-12-05T22:00:00Z")) === "2026-12-07", "books: 00:00 Athens on 6 Dec -> 7 Dec");
ok(latestPublishedBookDate(new Date("2026-07-01T20:59:00Z")) === "2026-07-02", "books: summer time (UTC+3)");
const later = new Date(Date.now() + 3 * 86400e3).toISOString().slice(0, 10);
let r2Touched = false;
const env = { DATA: { head() { r2Touched = true; return null; }, get() { r2Touched = true; return null; } } };
const res = await worker.fetch(new Request("https://api.philokalia.ai/api/v1/books/GR/" + later), env, {});
ok(res.status === 404 && !r2Touched, "books route: a day after tomorrow 404s without reading R2");

// ---- web/live-score.js ----
function loadLiveScore(payload) {
  const els = [{ textContent: "" }, { textContent: "" }];
  const ctx = {
    window: { location: { search: "" } },
    URLSearchParams: URLSearchParams,
    document: { readyState: "complete", querySelector: () => els[0], querySelectorAll: () => els,
                addEventListener() {} },
    fetch: () => payload === null ? Promise.reject(new Error("offline"))
      : Promise.resolve({ ok: true, json: () => Promise.resolve(payload) }),
    Math: Math, Number: Number, isFinite: isFinite, Promise: Promise,
  };
  vm.createContext(ctx);
  vm.runInContext(readFileSync(join(here, "../../..", "web/live-score.js"), "utf8"), ctx);
  return { api: ctx.window.__euphemiaLiveScore, els: els };
}
const T = (zoneName, extra) => Object.assign({ zone: zoneName, lead_days: 1, window: "since_freeze", input_mode: "weather",
  tsfm_n_days: 11, tsfm_n_days_postsim: 11 }, extra);
const scores = [
  T("GR", { tsfm_n: 240, tsfm_mae: 30, tsfm_mae_naive_d1: 40 }),
  T("DE_LU", { tsfm_n: 260, tsfm_mae: 20, tsfm_mae_naive_d1: 35, tsfm_n_days_postsim: 10 }),
  // ignored: another window, another lead, the announced track, a row without Timestral fields
  T("FR", { window: "all", tsfm_n: 300, tsfm_mae: 99, tsfm_mae_naive_d1: 1 }),
  T("FR", { lead_days: 2, tsfm_n: 300, tsfm_mae: 99, tsfm_mae_naive_d1: 1 }),
  T("FR", { input_mode: "entsoe", tsfm_n: 300, tsfm_mae: 99, tsfm_mae_naive_d1: 1 }),
  { zone: "FR", lead_days: 1, window: "since_freeze", input_mode: "weather", n_days: 11, mae: 80 },
];
const L = loadLiveScore({ scores: scores });
const s = L.api.liveScore({ scores: scores });
const want = (30 * 240 + 20 * 260) / (40 * 240 + 35 * 260);
ok(Math.abs(s.rmae - want) < 1e-12 && s.hours === 500 && s.zones === 2 && s.days === 11,
  "live score: ratio of sums over the since-freeze lead-1 weather Timestral rows (" + s.rmae + ")");
ok(s.pricesOnly === 1, "live score: counts zone-days that were the prices-only issue");
await new Promise((r) => setTimeout(r, 0));
ok(L.els.every((e) => e.textContent === L.api.text(s)) && /^rMAE 0\.663 against the D-1 naive since the freeze/.test(L.els[0].textContent) &&
   /2 zones, 500 hours/.test(L.els[0].textContent) && /1 zone-day was the 06:30 prices-only issue/.test(L.els[0].textContent),
  "live score: every [data-live-score] element gets the same text (" + L.els[0].textContent + ")");
ok(L.api.liveScore({ scores: scores.slice(2) }) === null, "live score: null without since-freeze Timestral rows");
const off = loadLiveScore(null);
await new Promise((r) => setTimeout(r, 0));
ok(/^not available/.test(off.els[0].textContent) && !/\d\.\d/.test(off.els[0].textContent),
  "live score: the API down -> 'not available', no number");

if (failures) { console.error(failures + " failure(s)"); process.exit(1); }
console.log("lead1_only: all assertions passed");
