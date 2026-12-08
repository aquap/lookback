// Usage: node window.js <url> <chart id> <other tab>. Prints, as JSON: whether
// wrapped marker buttons start under the first of them; the custom window's
// button after a drag, on another tab, after a double-click and after a drag
// to the right edge; and how far the cards moved while a revisited tab loaded.
const { chromium } = require("playwright");

(async () => {
  const [url, id, tab] = process.argv.slice(2), sel = `#${id}`;
  const browser = await chromium.launch();
  // Narrow enough that the marker buttons take more than one line.
  const page = await browser.newPage({ viewport: { width: 760, height: 900 } });
  const errors = [];
  page.on("pageerror", (e) => errors.push(e.message));
  const drawn = () => page.waitForFunction((s) => document.querySelector(s)?.uplot, sel, { timeout: 10000 });
  const label = () => page.evaluate(() => document.querySelector("#lookback-window")?.textContent ?? null);
  const settle = async () => { await page.waitForTimeout(800); await drawn(); };
  // While `slow`, chart data reaches the page 400 ms after the tab's cards,
  // as on a server reading months of rows.
  let slow = false, next = 0;
  await page.routeWebSocket(/live\/websocket/, (ws) => {
    const server = ws.connectToServer();
    server.onMessage((m) => {
      if (!slow || (!String(m).includes("lookback:data") && next < Date.now())) return ws.send(m);
      next = Math.max(next, Date.now() + (String(m).includes("lookback:data") ? 400 : 0));
      setTimeout(() => ws.send(m), next - Date.now());
    });
  });
  await page.goto(url);
  await drawn();

  const lefts = await page.$$eval("button[phx-click='lookback:markers']", (bs) => bs.map((b) => [Math.round(b.getBoundingClientRect().left), Math.round(b.getBoundingClientRect().top)]));
  const rows = new Set(lefts.map(([, top]) => top)).size;
  const starts = [...new Set(lefts.filter(([, top], i) => i === 0 || top !== lefts[i - 1][1]).map(([left]) => left))];

  const drag = async (a, b) => {
    const box = await page.locator(`${sel} .u-over`).first().boundingBox();
    await page.mouse.move(box.x + box.width * a, box.y + 40);
    await page.mouse.down();
    await page.mouse.move(box.x + box.width * b, box.y + 40, { steps: 5 });
    await page.mouse.up();
    await settle();
  };

  await drag(0.3, 0.6);
  const dragged = await label();
  await page.click(`a[href*="nav=${tab}"]`);
  await page.waitForTimeout(800);
  const otherTab = { label: await label(), url: page.url() };
  await page.click(`a[href*="nav=${new URL(url).searchParams.get("nav")}"]`);
  await settle();
  await page.dblclick(`${sel} .u-over`);
  await settle();
  const back = { label: await label(), url: page.url() };
  // Drags as a hand makes them, each from the range view: a flick that leaves
  // the plot on its first move and is released outside the card, one that
  // starts near the edge and ends at the window's edge, one stopping a few
  // pixels short, and one past the left edge. `top` is the chart's place on
  // the page before and after, which must not change.
  const hand = async (start, path) => {
    await page.goto(url);
    await drawn();
    const box = await page.locator(`${sel} .u-over`).first().boundingBox();
    const top = await page.$eval(sel, (el) => el.getBoundingClientRect().top);
    await page.mouse.move(box.x + box.width * start, box.y + 40);
    await page.mouse.down();
    for (const [fx, dy] of path) await page.mouse.move(fx === "window" ? 759 : box.x + box.width * fx, box.y + 40 + dy);
    await page.mouse.up();
    await settle();
    const after = await page.$eval(sel, (el) => el.getBoundingClientRect().top);
    return { label: await label(), url: page.url(), moved: Math.abs(after - top) };
  };
  const drags = {
    flick: await hand(0.5, [[1.3, 300]]),
    nearEdge: await hand(0.9, [[1.05, 0], ["window", 20]]),
    short: await hand(0.5, [[0.8, 0], [0.99, 0]]),
    left: await hand(0.3, [[0.1, 0], [-0.2, 0]]),
  };
  const edge = drags.short;

  // Positions of the charts in every frame while the tab, seen before, loads again.
  await page.click(`a[href*="nav=${tab}"]`);
  await page.waitForTimeout(800);
  await page.evaluate(() => {
    window.frames_ = [];
    const tick = () => {
      window.frames_.push([...document.querySelectorAll("[phx-hook$='LookbackChart']")].map((e) => [e.id, Math.round(e.getBoundingClientRect().bottom)]));
      if (window.frames_.length < 90) requestAnimationFrame(tick);
    };
    requestAnimationFrame(tick);
  });
  slow = true;
  await page.click(`a[href*="nav=${new URL(url).searchParams.get("nav")}"]`);
  await page.waitForTimeout(2000);
  const frames = (await page.evaluate(() => window.frames_)).filter((f) => f.some(([i]) => i === id));
  const last = frames[frames.length - 1];
  const moved = Math.max(...frames.flatMap((f) => f.map(([, y], k) => Math.abs(y - last[k][1]))));
  const loading = frames.length;

  // While its data is held back, a chart clicked to another range is faded.
  await page.click(`.lookback-toolbar a:text-is("1h")`);
  await page.waitForTimeout(150);
  const fade = { loading: await page.$eval(sel, (el) => el.style.opacity) };
  await page.waitForTimeout(1500);
  fade.drawn = await page.$eval(sel, (el) => el.style.opacity);
  slow = false;

  // Two zooms, a reload, then double-clicks (in a corner, away from markers)
  // step back through both, to the range.
  await page.goto(url);
  await drawn();
  await drag(0.2, 0.8);
  const firstZoom = page.url();
  await drag(0.3, 0.6);
  await page.reload();
  await settle();
  const corner = { position: { x: 5, y: 5 } };
  await page.dblclick(`${sel} .u-over`, corner);
  await settle();
  const history = [page.url()];
  await page.dblclick(`${sel} .u-over`, corner);
  await settle();
  history.push(page.url());

  // A measure picked by a click in its radio's cell, beside the radio, stays
  // picked after a reload.
  // The table is rebuilt as the pointer moves, so the radio is found again by
  // its name and place after scrolling it into view.
  const pick = await page.evaluate((s) => {
    const b = [...document.querySelectorAll(`${s} tbody input[type=radio]`)].find((b) => !b.checked && !b.disabled);
    if (!b) throw new Error(`no radio to pick: ${document.querySelector(s).innerText.slice(0, 300)}`);
    return { name: b.name, index: [...document.querySelectorAll(`tbody input[name="${b.name}"]`)].indexOf(b) };
  }, sel);
  const radio = page.locator(`tbody input[name="${pick.name}"]`).nth(pick.index);
  await radio.scrollIntoViewIfNeeded();
  await page.mouse.move(0, 0);
  await page.waitForTimeout(300);
  const target = await radio.evaluate((b, pick) => {
    const r = b.parentElement.getBoundingClientRect(), box = b.getBoundingClientRect();
    return { ...pick, x: r.right - 2, y: r.bottom - 2, outside: r.right - 2 > box.right || r.bottom - 2 > box.bottom };
  }, pick);
  await page.mouse.click(target.x, target.y);
  await settle();
  const ticked = { outside: target.outside };
  const isPicked = () => page.$eval(sel, (el, t) => el.querySelectorAll(`tbody input[name="${t.name}"]`)[t.index].checked, target);
  ticked.clicked = await isPicked();
  await page.reload();
  await settle();
  await page.waitForTimeout(500);
  ticked.reloaded = await isPicked();

  // A first visit, with nothing kept: no visible card moves while the tab loads.
  const fresh = await (await browser.newContext({ viewport: { width: 760, height: 900 } })).newPage();
  await fresh.addInitScript(() => {
    window.frames_ = [];
    const tick = () => {
      window.frames_.push([...document.querySelectorAll("[phx-hook$='LookbackChart']")].map((e) => [e.id, Math.round(e.getBoundingClientRect().bottom), getComputedStyle(e.closest(".card") || e).visibility]));
      if (window.frames_.length < 150) requestAnimationFrame(tick);
    };
    requestAnimationFrame(tick);
  });
  await fresh.goto(url.replace(/nav=\w+/, `nav=${tab}`));
  await fresh.waitForTimeout(2500);
  const firstFrames = await fresh.evaluate(() => window.frames_.filter((f) => f.length));
  const final = Object.fromEntries(firstFrames[firstFrames.length - 1].map(([i, y]) => [i, y]));
  const firstVisitMoved = Math.max(0, ...firstFrames.flatMap((f) => f.filter(([, , v]) => v === "visible").map(([i, y]) => Math.abs(y - final[i]))));

  console.log(JSON.stringify({ errors, rows, starts, dragged, otherTab, back, edge, drags, moved, loading, fade, firstZoom, history, ticked, firstVisitMoved }));
  await browser.close();
})().catch((e) => { console.log(JSON.stringify({ error: e.message })); process.exit(1); });
