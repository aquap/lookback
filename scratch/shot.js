// node shot.js <url> <out.png> [clip selector] [action json]
const { chromium } = require("playwright");
(async () => {
  const [url, out, clip, action] = process.argv.slice(2);
  const browser = await chromium.launch();
  const page = await browser.newPage({ viewport: { width: 1300, height: 1000 }, deviceScaleFactor: 1 });
  const errors = [];
  page.on("pageerror", (e) => errors.push(e.message));
  await page.goto(url);
  await page.waitForFunction(() => [...document.querySelectorAll("[phx-hook]")].some((e) => e.uplot), null, { timeout: 15000 }).catch(() => {});
  await page.waitForTimeout(800);
  if (action) {
    for (const a of JSON.parse(action)) {
      if (a.click) await page.locator(a.click, a.hasText ? { hasText: a.hasText } : {}).first().click();
      if (a.wait) await page.waitForTimeout(a.wait);
    }
    await page.waitForTimeout(800);
  }
  const text = await page.evaluate(() => document.body.innerText);
  if (clip) await page.locator(clip).first().locator("xpath=ancestor::div[contains(@class,\"card\")][1]").screenshot({ path: out });
  else await page.screenshot({ path: out, fullPage: true });
  console.log(JSON.stringify({ errors, text: text.slice(0, 6000) }));
  await browser.close();
})();
