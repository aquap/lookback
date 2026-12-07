// Usage: node first_point.js <url> <chart id>. Waits for the chart's empty state,
// prints "ready", then waits for a line on stdin and for the chart to draw.
const { chromium } = require("playwright");
const readline = require("readline");

(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage({ viewport: { width: 1200, height: 900 } });
  const errors = [];
  page.on("pageerror", (e) => errors.push(e.message));
  page.on("console", (m) => m.type() === "error" && errors.push(m.text()));
  const sel = `#${process.argv[3]}`;
  await page.goto(process.argv[2]);
  await page.waitForFunction((s) => /No data recorded yet/.test(document.querySelector(s)?.textContent || ""), sel, { timeout: 10000 });
  console.log("ready");
  await new Promise((resolve) => readline.createInterface({ input: process.stdin }).once("line", resolve));
  const drawn = await page.waitForFunction((s) => document.querySelector(s)?.uplot, sel, { timeout: Number(process.env.WAIT || 5000) }).then(() => true, () => false);
  const text = await page.$eval(sel, (el) => el.textContent);
  console.log(JSON.stringify({ drawn, text, errors }));
  await browser.close();
})().catch((e) => { console.log(JSON.stringify({ error: e.message })); process.exit(1); });
