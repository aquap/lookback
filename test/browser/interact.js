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

  // With `slow` on, replies reach the page one every 400 ms, as from a server
  // working through one slow pick after another.
  let slow = false, next = 0;
  await page.routeWebSocket(/live\/websocket/, (ws) => {
    const server = ws.connectToServer();
    server.onMessage((m) => {
      if (!slow) return ws.send(m);
      next = Math.max(next, Date.now()) + 400;
      setTimeout(() => ws.send(m), next - Date.now());
    });
  });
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

  // A radio over a measure's column picks it for every series.
  const radios = (s) => [...document.querySelectorAll(`${s} tbody tr`)].map((tr) => [...tr.querySelectorAll("input[type=radio]")].findIndex((r) => r.checked));
  const drawn = (s) => document.querySelector(s).uplot.series.slice(1).filter((x) => !x.label.includes("(")).map((x) => x.label);
  await page.locator(`${sel} thead input[type=radio]`).nth(2).check();
  await page.waitForFunction((s) => !document.querySelector(`${s} thead`).textContent.includes("mixed measures"), sel, { timeout: 5000 });
  out.column = { radios: await page.evaluate(radios, sel), header: await page.$eval(`${sel} thead`, (h) => [...h.querySelectorAll("input[type=radio]")].findIndex((r) => r.checked)) };

  // Two quick picks both stay picked while slow replies come in, and after.
  const named = (n) => page.locator(`${sel} tbody tr`, { hasText: n }).first();
  slow = true;
  await page.evaluate((s) => {
    for (const n of ["/a", "/b"]) [...document.querySelectorAll(`${s} tbody tr`)].find((tr) => tr.textContent.includes(n)).querySelectorAll("input[type=radio]")[1].click();
  }, sel);
  out.quick = [];
  const ab = (s) => [...document.querySelectorAll(`${s} tbody tr`)].filter((tr) => /\/[ab]/.test(tr.textContent)).map((tr) => [...tr.querySelectorAll("input[type=radio]")].findIndex((r) => r.checked));
  for (let i = 0; i < 40; i++) { out.quick.push(await page.evaluate(ab, sel)); await page.waitForTimeout(25); }
  await page.waitForTimeout(1000);
  slow = false;
  out.quickFinal = await page.evaluate(ab, sel);

  // The checkbox over the series ticks every series once any is unticked.
  const head = page.locator(`${sel} thead input[type=checkbox]`);
  await named("/a").locator("input[type=checkbox]").uncheck();
  await page.waitForFunction((s) => document.querySelector(`${s} tbody tr:last-child`).querySelectorAll("input[type=radio]").length === 0, sel, { timeout: 5000 });
  out.partial = await head.evaluate((b) => ({ checked: b.checked, indeterminate: b.indeterminate }));
  await head.click();
  await page.waitForFunction((s) => [...document.querySelectorAll(`${s} tbody input[type=checkbox]`)].every((b) => b.checked) && document.querySelector(s).uplot.series.length > 2, sel, { timeout: 5000 });
  out.all = await page.evaluate(drawn, sel);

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
