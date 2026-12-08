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

  console.log(JSON.stringify({ errors, rows, starts, dragged, otherTab, back, edge, drags, moved, loading }));
  await browser.close();
})().catch((e) => { console.log(JSON.stringify({ error: e.message })); process.exit(1); });
