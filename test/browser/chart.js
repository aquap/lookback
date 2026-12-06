// Usage: node chart.js <url>. Prints JSON describing the chart before and after a drag zoom.
const { chromium } = require("playwright");

(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage({ viewport: { width: 1200, height: 900 } });
  const errors = (globalThis.errs = []);
  page.on("pageerror", (e) => errors.push(e.message));
  page.on("console", (m) => m.type() === "error" && errors.push(m.text()));

  const sel = "#phoenix-router_dispatch-stop-duration";
  const state = () => page.$eval(sel, (el) => ({ points: el.uplot.data[0].length, step: el.uplot.data[0][1] - el.uplot.data[0][0], series: el.uplot.series.map((s) => s.label) }));

  await page.goto(process.argv[2]);
  await page.waitForFunction((s) => document.querySelector(s)?.uplot, sel, { timeout: 10000 });
  const before = await state();

  const box = await page.$eval(`${sel} .u-over`, (el) => { const r = el.getBoundingClientRect(); return { x: r.x, y: r.y, w: r.width, h: r.height }; });
  await page.mouse.move(box.x + box.w * 0.5, box.y + box.h / 2);
  await page.mouse.down();
  await page.mouse.move(box.x + box.w * 0.505, box.y + box.h / 2, { steps: 5 });
  await page.mouse.up();
  await page.waitForFunction(([s, step]) => document.querySelector(s).uplot.data[0][1] - document.querySelector(s).uplot.data[0][0] < step, [sel, before.step], { timeout: 5000 });
  const after = await state();
  if (process.env.SHOT) await page.screenshot({ path: process.env.SHOT, fullPage: true });

  console.log(JSON.stringify({ before, after, errors }));
  await browser.close();
})().catch((e) => { console.log(JSON.stringify({ error: e.message, errors: globalThis.errs })); process.exit(1); });
