// Usage: node inject.js <url>. Prints JSON: what the chart's legend shows, whether
// markup in the data became elements or ran, and any CSP violation.
const { chromium } = require("playwright");

(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage({ viewport: { width: 1200, height: 900 } });
  const errors = [];
  page.on("pageerror", (e) => errors.push(e.message));
  page.on("console", (m) => m.type() === "error" && errors.push(m.text()));
  await page.addInitScript(() => {
    window.violations = [];
    document.addEventListener("securitypolicyviolation", (e) => window.violations.push(`${e.violatedDirective} ${e.blockedURI}`));
  });

  const response = await page.goto(process.argv[2]);
  const sel = "#test-op-duration";
  await page.waitForFunction((s) => document.querySelector(s)?.uplot, sel, { timeout: 10000 });
  await page.waitForTimeout(300);

  const result = await page.evaluate((s) => ({
    injected: window.injected || null,
    violations: window.violations,
    legend: [...document.querySelectorAll(`${s} .u-legend .u-label`)].map((el) => el.textContent),
    elements: document.querySelectorAll(`${s} img, ${s} script, form img, form script`).length,
  }), sel);

  console.log(JSON.stringify({ policy: response.headers()["content-security-policy"], errors, ...result }));
  await browser.close();
})().catch((e) => { console.log(JSON.stringify({ error: e.message })); process.exit(1); });
