// Usage: node shading.js <url without range> <chart id>. Prints the grey
// shading along the top of the plot ("g" shaded, "." clear, "?" other) at 1h,
// after clicking 6h, and on a fresh 6h load.
const { chromium } = require("playwright");

const profile = (s) => {
  const u = document.querySelector(s).uplot, {left, top, width} = u.bbox;
  const d = u.ctx.getImageData(left, top + 2, width, 1).data, out = [];
  for (let x = 0; x < width; x += 4) out.push(d[x * 4 + 3] === 0 ? "." : d[x * 4 + 3] < 60 ? "g" : "?");
  return out.join("");
};

// Shaded pixels left and right of the plot, in the band the plot's top row sits in.
const outside = (s) => {
  const u = document.querySelector(s).uplot, {left, top, width} = u.bbox, c = u.ctx.canvas;
  const d = u.ctx.getImageData(0, top + 2, c.width, 1).data;
  let n = 0;
  for (let x = 0; x < c.width; x++) if ((x < left || x >= left + width) && d[x * 4 + 3] > 0 && d[x * 4 + 3] < 60) n++;
  return n;
};

(async () => {
  const [base, id] = process.argv.slice(2), sel = `#${id}`;
  const browser = await chromium.launch();
  const open = async (range) => {
    const page = await browser.newPage({ viewport: { width: 1200, height: 900 } });
    await page.goto(`${base}&range=${range}`);
    await page.waitForFunction((s) => document.querySelector(s)?.uplot, sel, { timeout: 10000 });
    await page.waitForTimeout(300);
    return page;
  };
  const page = await open("1h");
  const hour = await page.evaluate(profile, sel);
  const n = await page.evaluate((s) => document.querySelector(s).uplot.data[0].length, sel);
  await page.getByText("6h", { exact: true }).first().click();
  await page.waitForFunction(([s, n]) => document.querySelector(s).uplot.data[0].length !== n, [sel, n]);
  await page.waitForTimeout(300);
  const clicked = await page.evaluate(profile, sel);
  const fresh = await (await open("6h")).evaluate(profile, sel);
  const spill = await page.evaluate(outside, sel);
  console.log(JSON.stringify({ hour, clicked, fresh, spill }));
  await browser.close();
})().catch((e) => { console.log(JSON.stringify({ error: e.message })); process.exit(1); });
