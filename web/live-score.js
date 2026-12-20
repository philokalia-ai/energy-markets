/* The live score of the published forecast (Timestral + physics), shown next to its backtest.
 *
 * One definition for the whole site: index.html, models.html and about.html load this file, and it
 * fills every element carrying `data-live-score` from the live scoreboard. No number is written
 * into the pages, so the score updates with each data publish.
 *
 * Source: GET /api/v1/scoreboard, window "since_freeze", lead 1, weather track (the site's track),
 * the Timestral fields of bin/tsfm_backfill_scores.jl (tsfm_live_fields): the published Timestral
 * line per zone-day, on its hours with a settled price and every naive. The scoreboard pools a
 * zone's days as a ratio of sums on the same hours; this pools the zones the same way:
 *   rMAE = Σ tsfm_mae · tsfm_n / Σ tsfm_mae_naive_d1 · tsfm_n,
 * against the D-1 naive, the comparator of the two-year backtest.
 *
 * Why since the freeze: the current physics (cv47) started on 2026-12-21; the Timestral + physics
 * issue started on 2026-11-24 (before that day the site's Timestral line was the 06:30 prices-only
 * issue). So this window is the product as now built. If a zone-day in it was the prices-only
 * issue, the text says how many. The freeze date changes with FREEZE_CODE_VERSION / FREEZE_DATE
 * in bin/scoreboard_windows.jl and FREEZE_LABEL in app.js: change FREEZE_TEXT with them.
 */
(function () {
  "use strict";
  var API = new URLSearchParams(window.location.search).get("api") || "https://api.philokalia.ai/api";
  var WINDOW = "since_freeze";
  var FREEZE_TEXT = "since the freeze (cv47, 21 Dec 2026)";

  function isWeather(m) { return /^weather/.test(m || ""); }
  function finite(v) { return typeof v === "number" && isFinite(v); }

  /** The pooled live score from a scoreboard payload, or null when the window has no Timestral rows. */
  function liveScore(board) {
    var rows = ((board && board.scores) || []).filter(function (s) {
      return s.window === WINDOW && s.lead_days === 1 && isWeather(s.input_mode) &&
        finite(s.tsfm_mae) && finite(s.tsfm_mae_naive_d1) && finite(s.tsfm_n) && s.tsfm_n > 0;
    });
    if (!rows.length) return null;
    var num = 0, den = 0, hours = 0, days = 0, zoneDays = 0, postsim = 0;
    rows.forEach(function (s) {
      num += s.tsfm_mae * s.tsfm_n;
      den += s.tsfm_mae_naive_d1 * s.tsfm_n;
      hours += s.tsfm_n;
      days = Math.max(days, s.tsfm_n_days || 0);
      zoneDays += s.tsfm_n_days || 0;
      postsim += finite(s.tsfm_n_days_postsim) ? s.tsfm_n_days_postsim : (s.tsfm_n_days || 0);
    });
    if (!(den > 0)) return null;
    return { rmae: num / den, mae: num / hours, hours: hours, days: days, zones: rows.length,
             pricesOnly: zoneDays - postsim };
  }

  function text(score) {
    var s = "rMAE " + score.rmae.toFixed(3) + " against the D-1 naive " + FREEZE_TEXT + ": " +
      score.days + " market day" + (score.days === 1 ? "" : "s") + " × " + score.zones + " zones, " +
      score.hours.toLocaleString("en-GB") + " hours, MAE " + score.mae.toFixed(1) + " €/MWh";
    if (score.pricesOnly > 0) {
      s += " (" + score.pricesOnly + " zone-day" + (score.pricesOnly === 1 ? " was" : "s were") +
        " the 06:30 prices-only issue)";
    }
    return s;
  }

  function fill(msg) {
    var els = document.querySelectorAll("[data-live-score]");
    for (var i = 0; i < els.length; i++) els[i].textContent = msg;
  }

  function run() {
    if (!document.querySelector("[data-live-score]")) return;
    fill("loading from the scoreboard…");
    fetch(API + "/v1/scoreboard").then(function (r) {
      if (!r.ok) throw new Error("HTTP " + r.status);
      return r.json();
    }).then(function (board) {
      var score = liveScore(board);
      fill(score ? text(score) : "not available: the scoreboard has no live Timestral rows " + FREEZE_TEXT);
    }).catch(function () {
      fill("not available: the live scoreboard did not load");
    });
  }

  window.__euphemiaLiveScore = { liveScore: liveScore, text: text };
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", run);
  else run();
})();
