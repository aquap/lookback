// Usage: node gaps.js <url> <chart id>. Prints each line's values as v (value), u (joined) or n (break).
const { chromium } = require("playwright");

(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage({ viewport: { width: 1200, height: 900 } });
  const errors = [];
  page.on("pageerror", (e) => errors.push(e.message));
  const sel = `#${process.argv[3]}`;
  await page.goto(process.argv[2]);
  await page.waitForFunction((s) => document.querySelector(s)?.uplot, sel, { timeout: 10000 });
  const lines = await page.$eval(sel, (el) =>
    Object.fromEntries(el.uplot.series.slice(1).map((s, i) => [s.label, el.uplot.data[i + 1].map((v) => (v === undefined ? "u" : v === null ? "n" : "v")).join("")])));
  if (process.env.SHOT) await page.screenshot({ path: process.env.SHOT, fullPage: true });
  console.log(JSON.stringify({ lines, errors }));
  await browser.close();
})().catch((e) => { console.log(JSON.stringify({ error: e.message })); process.exit(1); });
