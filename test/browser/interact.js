// Usage: node interact.js <url>. Drives the series table and a marker; prints JSON of what changed.
const { chromium } = require("playwright");

(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage({ viewport: { width: 1200, height: 900 } });
  const errors = (globalThis.errs = []);
  page.on("pageerror", (e) => errors.push(e.message));
  page.on("console", (m) => m.type() === "error" && errors.push(m.text()));
  const sel = "#phoenix-router_dispatch-stop-duration";
  const out = { errors };

  await page.goto(process.argv[2]);
  await page.waitForFunction((s) => document.querySelector(s)?.uplot, sel, { timeout: 10000 });
  const strokes = () => page.$eval(sel, (el) => el.uplot.series.slice(1).map((s, i) => ({ label: s.label, show: s.show, stroke: s._stroke ?? s.stroke(el.uplot, i + 1) })));
  const range = () => page.$eval(sel, (el) => [el.uplot.data[0][0], el.uplot.data[0].at(-1)]);

  // Hovering a row fades every other line.
  const row = page.locator(`${sel} tbody tr`, { hasText: "/b" }).first();
  await row.hover();
  out.hovered = await strokes();
  await page.mouse.move(0, 0);

  // A click on a name isolates its line; a second click restores the others.
  await row.locator("td").nth(1).click();
  out.isolated = await strokes();
  await row.locator("td").nth(1).click();
  out.restored = await strokes();

  // Each series picks its own measure with a radio; the heading names each group.
  await row.locator("input[type=radio]").nth(1).check();
  await page.waitForFunction((s) => [...document.querySelectorAll(`${s} tbody tr`)].some((tr) => tr.textContent.includes("/b") && tr.querySelectorAll("input[type=radio]")[1]?.checked), sel, { timeout: 5000 });
  await page.waitForTimeout(200);
  out.measure = await page.$eval(sel, (el) => ({
    groups: [...el.querySelectorAll("thead tr:first-child th[colspan]")].map((th) => th.textContent),
    mixed: el.querySelector("thead").textContent.includes("mixed measures"),
    lines: el.uplot.series.map((s) => s.label),
  }));

  // Hovering a marker shows its details; a click centres the window on it.
  const box = await page.$eval(`${sel} .u-over`, (el) => { const r = el.getBoundingClientRect(); return { x: r.x, y: r.y, w: r.width, h: r.height }; });
  const at = Number(process.argv[3]);
  const mx = await page.$eval(sel, (el, t) => el.uplot.valToPos(t, "x"), at);
  await page.mouse.move(box.x + mx, box.y + box.h / 2);
  out.tip = await page.$eval(`${sel} > div`, (d) => d.style.display === "block" ? d.textContent : null);
  out.before = await range();
  await page.mouse.click(box.x + mx, box.y + box.h / 2);
  await page.waitForFunction(([s, first]) => document.querySelector(s).uplot.data[0][0] !== first, [sel, out.before[0]], { timeout: 5000 });
  out.centred = await range();

  // Double-click steps back to the previous window.
  await page.mouse.dblclick(box.x + box.w / 3, box.y + box.h / 2);
  await page.waitForFunction(([s, first]) => document.querySelector(s).uplot.data[0][0] !== first, [sel, out.centred[0]], { timeout: 5000 });
  out.back = await range();

  console.log(JSON.stringify(out));
  await browser.close();
})().catch((e) => { console.log(JSON.stringify({ error: e.message, errors: globalThis.errs })); process.exit(1); });
