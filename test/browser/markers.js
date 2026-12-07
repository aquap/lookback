// Usage: node markers.js <url> <at>. Records the marker labels the chart draws and
// the hover text at <at>; prints JSON.
const { chromium } = require("playwright");

(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage({ viewport: { width: 1200, height: 900 } });
  const errors = (globalThis.errs = []);
  page.on("pageerror", (e) => errors.push(e.message));
  page.on("console", (m) => m.type() === "error" && errors.push(m.text()));
  await page.addInitScript(() => {
    const fill = CanvasRenderingContext2D.prototype.fillText;
    window.drawn = [];
    CanvasRenderingContext2D.prototype.fillText = function (text, x, y) {
      window.drawn.push({ text: String(text), y, h: this.canvas.height });
      return fill.apply(this, arguments);
    };
  });
  const sel = "#phoenix-router_dispatch-stop-duration";
  await page.goto(process.argv[2]);
  await page.waitForFunction((s) => document.querySelector(s)?.uplot, sel, { timeout: 10000 });
  await page.waitForTimeout(300);
  const plot = await page.$eval(sel, (el) => { const b = el.uplot.bbox; return { top: b.top, bottom: b.top + b.height }; });
  const labels = await page.evaluate(() => window.drawn.filter((d) => /migration|mark /.test(d.text)));
  const box = await page.$eval(`${sel} .u-over`, (el) => { const r = el.getBoundingClientRect(); return { x: r.x, y: r.y, h: r.height }; });
  const mx = await page.$eval(sel, (el, t) => el.uplot.valToPos(t, "x"), Number(process.argv[3]));
  await page.mouse.move(box.x + mx, box.y + box.h / 2);
  const tip = await page.$eval(`${sel} > div`, (d) => d.style.display === "block" ? d.textContent : null);
  const notes = await page.$eval(sel, (el) => [...el.querySelectorAll(".text-muted.mt-2")].map((d) => d.textContent));
  const bold = await page.$eval(sel, (el) => [...el.querySelectorAll("tbody td.font-weight-bold")].map((d) => d.textContent));
  const align = await page.$eval(sel, (el) => el.querySelector("input[type=checkbox]").getBoundingClientRect().left - el.querySelector(".u-over").getBoundingClientRect().left);
  console.log(JSON.stringify({ errors, plot, labels, tip, align, notes, bold }));
  await browser.close();
})().catch((e) => { console.log(JSON.stringify({ error: e.message, errors: globalThis.errs })); process.exit(1); });
