// Chart hook for Lookback.Page: the body of a function that returns the hook.

// Series colours: six hues without green or red, which mean status. Checked
// with a colour-vision validator (adjacent pairs, light surface).
const hues = ["#2563eb", "#d97706", "#0891b2", "#c2410c", "#4f46e5", "#a16207"];
const grey = "#b8bec8", allColour = "#374151", ink = "#374151";
// With several series, "all" and the top few are drawn in colour, the rest in grey.
const coloured = 4;

// A name's hue comes from the name itself, so it is the same whichever range
// the page opened on; a hue already taken on the chart passes to the next.
const hash = (s) => [...s].reduce((h, c) => (h * 31 + c.codePointAt(0)) >>> 0, 7);
function hueFor(label, taken) {
  const start = hash(label) % hues.length;
  for (let k = 0; k < hues.length; k++) {
    const h = hues[(start + k) % hues.length];
    if (!taken.has(h)) return taken.add(h), h;
  }
  return hues[start];
}

// HTTP status series: success green, redirects blue, client errors purples, server errors reds.
const statusColours = {"1": ["#64748b"], "2": ["#16a34a", "#15803d", "#22c55e"], "3": ["#2563eb", "#0891b2"],
  "4": ["#9333ea", "#c026d3", "#7c3aed", "#a855f7"], "5": ["#dc2626", "#b91c1c", "#ef4444", "#991b1b"]};
const statusClass = (label) => (/^([1-5])(xx|\d\d)$/.exec(label) || [])[1];

function statusColour(label, seen) {
  const c = statusClass(label), shades = statusColours[c];
  const n = seen[c] = (seen[c] ?? -1) + 1;
  return shades[n % shades.length];
}

const digits3 = new Intl.NumberFormat(undefined, {maximumSignificantDigits: 3});
// Three significant digits, with k, M and G from a thousand up.
// Values under a thousandth of the chart's unit read as "<0.001".
const fmt = (v) => {
  if (v == null) return "–";
  const a = Math.abs(v);
  if (a > 0 && a < 1e-3) return v < 0 ? ">−0.001" : "<0.001";
  const [d, suffix] = a >= 1e9 ? [1e9, "G"] : a >= 1e6 ? [1e6, "M"] : a >= 1e3 ? [1e3, "k"] : [1, ""];
  return digits3.format(v / d) + suffix;
};
const lastOf = (vs) => { for (let i = vs.length - 1; i >= 0; i--) if (vs[i] != null) return vs[i]; return null; };
const peakOf = (vs) => vs.reduce((m, v) => v != null && (m == null || v > m) ? v : m, null);
const meanOf = (vs) => { const xs = vs.filter((v) => v != null); return xs.length ? xs.reduce((a, b) => a + b, 0) / xs.length : null; };
// A share as a percentage: two significant digits below 10%.
const pct = (x) => x == null ? "–" : `${new Intl.NumberFormat(undefined, {maximumSignificantDigits: x < 0.1 ? 2 : 3}).format(100 * x)}%`;
// Times in a configured zone, the zone day buckets start in; otherwise, or
// where the browser does not know that name, in the browser's own zone.
let zone;
const zoned = (z) => { if (!z) return undefined; try { new Intl.DateTimeFormat(undefined, {timeZone: z}); return z; } catch (_) { return undefined; } };
const time = (t) => new Date(t * 1000).toLocaleString(undefined, {timeZone: zone, day: "numeric", month: "short", year: "numeric", hour: "2-digit", minute: "2-digit"});
// A total of a time unit in seconds, minutes, hours or days, whichever reads best.
const seconds = {"µs": 1e-6, ms: 1e-3, s: 1};
const duration = (v, unit) => {
  if (v == null) return "–";
  const s = v * seconds[unit];
  const [d, name] = s >= 86400 ? [86400, "d"] : s >= 3600 ? [3600, "h"] : s >= 60 ? [60, "min"] : s >= 1 ? [1, "s"] : [1e-3, "ms"];
  return `${fmt(s / d)} ${name}`;
};
// A display bucket's width, as in "10-minute buckets".
const bucketWidth = (p) => (p.paired ? 2 * p.step : p.step);
const span = (s) => s % 86400 === 0 ? `${s / 86400}-day` : s % 3600 === 0 ? `${s / 3600}-hour` : s % 60 === 0 ? `${s / 60}-minute` : `${s}-second`;
const measureName = (m) => m === "p999" ? "p99.9" : m;
// Several series to choose from, though fewer may be ticked.
const several = (p) => p.series.length > 1 || (p.ranked || []).length > 1;

// Vertical lines: releases solid, deps and OTP updates dash-dot, restarts dotted,
// migrations dashed, marks in another colour.
const markerStyle = {deploy: [[], "#6b7280"], deps: [[8, 3, 2, 3], "#6b7280"], otp: [[8, 3, 2, 3], "#6b7280"], restart: [[2, 3], "#6b7280"], migration: [[6, 4], "#6b7280"], mark: [[], "#d97706"]};

const plural = {deploy: "releases", deps: "deps updates", otp: "OTP updates", restart: "restarts", migration: "migrations", mark: "marks"};

// Markers of one kind within 4 px of the first in a group are drawn as one line
// with one label: one migrate run inserts all its versions within seconds.
function groupMarkers(u, markers) {
  const groups = [], open = {};
  for (const m of markers) {
    const g = open[m.kind];
    if (g && Math.abs(u.valToPos(m.at, "x") - u.valToPos(g.at, "x")) <= 4) g.members.push(m);
    else groups.push((open[m.kind] = {...m, members: [m]}));
  }
  for (const g of groups) {
    const n = g.members.length, first = g.members[0], last = g.members[n - 1];
    if (n < 2) continue;
    g.label = `${n} ${plural[g.kind] || "marks"}`;
    g.detail = `${first.label} to ${last.label}`;
    g.last = last.at;
  }
  return groups;
}

function drawMarkers(u, markers) {
  const ctx = u.ctx, {top, height, left, width} = u.bbox, dpr = devicePixelRatio;
  const right = left + width, gap = 6 * dpr, pad = 3 * dpr, rowH = 14 * dpr;
  const rows = Math.floor((height - 2 * dpr) / rowH);
  ctx.save();
  ctx.lineWidth = 1;
  ctx.textAlign = "left";
  ctx.textBaseline = "middle";
  ctx.font = `${10 * dpr}px system-ui, sans-serif`;
  const shown = [];
  for (const m of groupMarkers(u, markers)) {
    const x = Math.round(u.valToPos(m.at, "x", true));
    if (x < left || x > right) continue;
    const [dash, colour] = markerStyle[m.kind] || markerStyle.mark;
    ctx.setLineDash(dash);
    ctx.strokeStyle = colour;
    ctx.beginPath();
    ctx.moveTo(x, top);
    ctx.lineTo(x, top + height);
    ctx.stroke();
    if (m.kind !== "restart" && m.label) shown.push({m, x, colour});
  }
  ctx.setLineDash([]);
  // Labels go in rows from the top: each in the first row where it fits, right
  // of its line, or left of it near the plot's right edge.
  const layout = (list) => {
    const rowEnds = [];
    return list.map(({m, x, colour}) => {
      const w = ctx.measureText(m.label).width + 2 * pad;
      const rightSide = x + gap + w <= right;
      const lx = rightSide ? x + gap : x - gap - w;
      let row = rowEnds.findIndex((end) => lx > end);
      if (row < 0) row = rowEnds.length;
      rowEnds[row] = lx + w + gap;
      return {m, x, lx, w, row, rightSide, colour, text: m.label};
    });
  };
  // When the labels do not fit in one row, only the first and last release in
  // view keep theirs; the others, and deps and OTP updates, show it on hover.
  let labels = layout(shown);
  if (labels.some((l) => l.row > 0)) {
    const releases = shown.filter((s) => s.m.kind === "deploy");
    const ends = new Set([releases[0], releases[releases.length - 1]]);
    labels = layout(shown.filter((s) => !["deploy", "deps", "otp"].includes(s.m.kind) || ends.has(s)));
  }
  // Labels that would fall below the plot are left out; their lines and hover remain.
  // Each drawn label is a hover and click target too, kept in the plot's CSS pixels.
  u.markerLabels = [];
  for (const l of labels.filter((l) => l.row < rows)) {
    const y = top + 2 * dpr + l.row * rowH + rowH / 2;
    u.markerLabels.push({m: l.m, x0: (l.lx - left) / dpr, x1: (l.lx + l.w - left) / dpr, y0: (y - rowH / 2 - top) / dpr, y1: (y + rowH / 2 - top) / dpr});
    ctx.fillStyle = "rgba(255, 255, 255, 0.9)";
    ctx.strokeStyle = l.colour;
    ctx.beginPath();
    ctx.rect(l.lx, y - rowH / 2 + dpr, l.w, rowH - 2 * dpr);
    ctx.fill();
    ctx.stroke();
    // A pointer from the label's near end to its line.
    const edge = l.rightSide ? l.lx : l.lx + l.w;
    ctx.fillStyle = l.colour;
    ctx.beginPath();
    ctx.moveTo(l.x, y);
    ctx.lineTo(edge, y - 3.5 * dpr);
    ctx.lineTo(edge, y + 3.5 * dpr);
    ctx.closePath();
    ctx.fill();
    ctx.fillText(l.text, l.lx + pad, y);
  }
  ctx.restore();
}

// Names at the right-hand end of the coloured lines, nudged apart vertically.
function drawEndLabels(u, rows) {
  const ctx = u.ctx, dpr = devicePixelRatio, right = u.bbox.left + u.bbox.width;
  const labels = [];
  for (const r of rows) {
    if (!r.end || !u.series[r.si].show) continue;
    const name = r.measure && r.available ? `${r.name} ${measureName(r.measure)}` : r.name;
    const vs = u.data[r.si];
    let i = vs.length - 1;
    while (i >= 0 && vs[i] == null) i--;
    if (i >= 0) labels.push({text: name.length > 20 ? name.slice(0, 19) + "…" : name, y: u.valToPos(vs[i], "y", true)});
  }
  labels.sort((a, b) => a.y - b.y);
  // Nudged down apart, then back up wherever that pushed a label below the plot.
  const gap = 11 * dpr, bottom = u.bbox.top + u.bbox.height - 5 * dpr;
  labels.forEach((l, k) => { if (k > 0) l.y = Math.max(l.y, labels[k - 1].y + gap); });
  for (let k = labels.length - 1; k >= 0; k--)
    labels[k].y = Math.min(labels[k].y, k === labels.length - 1 ? bottom : labels[k + 1].y - gap);
  ctx.save();
  ctx.font = `${10 * dpr}px system-ui, sans-serif`;
  ctx.textAlign = "left";
  ctx.textBaseline = "middle";
  ctx.fillStyle = ink;
  for (const l of labels) ctx.fillText(l.text, right + 4 * dpr, l.y);
  ctx.restore();
}

// Grey bars over display buckets Lookback did not record in full: coverage
// below 1, or null where it was not recording at all. Buckets not yet closed
// have no coverage value and stay clear.
function drawCoverage(u, c) {
  if (!c) return;
  const ctx = u.ctx, {left, top, width, height} = u.bbox;
  ctx.save();
  // A bucket can start before the window or end after it: clip to the plot.
  ctx.beginPath();
  ctx.rect(left, top, width, height);
  ctx.clip();
  ctx.fillStyle = "rgba(107, 114, 128, 0.15)";
  c.values.forEach((v, i) => {
    if (v >= 1) return;
    const x0 = u.valToPos(c.at(i), "x", true);
    const x1 = u.valToPos(c.at(i + 1), "x", true);
    ctx.fillRect(x0, top, x1 - x0, height);
  });
  ctx.restore();
}

// A run of recorded buckets with no value had no samples: it becomes
// undefined, which uPlot joins across, when values sit on both sides. Buckets
// where Lookback was not recording stay null, a break.
function joinEmpty(d, cov) {
  for (let i = 1; i < d.length; i++) {
    if (d[i] !== null || d[i - 1] === null) continue;
    let j = i;
    while (j < d.length && d[j] === null && cov[j] > 0) j++;
    if (j < d.length && d[j] !== null) d.fill(undefined, i, j);
    i = j;
  }
  return d;
}

// What the hovered bucket holds, beside its time: nothing to add when recorded
// in full or not closed yet.
function slotState(cov, i) {
  if (i >= cov.length) return null;
  if (cov[i] == null) return "not recording";
  return cov[i] < 1 ? `recorded ${pct(cov[i])}` : null;
}

// Indices of values with breaks on both sides, which uPlot would not draw.
function lonePoints(u, si, show) {
  if (show) return null;
  const d = u.data[si], idxs = [];
  for (let i = 0; i < d.length; i++)
    if (d[i] != null && d[i - 1] == null && d[i + 1] == null) idxs.push(i);
  return idxs;
}

// A value kept in the browser, read or written as JSON; storage may be
// unavailable. Local storage outlives the tab; session storage is per tab.
function kept(store, key, value) {
  try {
    const s = window[store];
    if (value === undefined) return JSON.parse(s.getItem(`lookback:${key}`));
    s.setItem(`lookback:${key}`, JSON.stringify(value));
  } catch (_) { return null; }
}

// The windows a double-click steps back to, newest last, kept per browser tab
// so a reload keeps them. A preset range starts afresh.
const zooms = {
  push() { kept("sessionStorage", "zooms", [...(kept("sessionStorage", "zooms") || []), window.location.href].slice(-50)); },
  pop() { const list = kept("sessionStorage", "zooms") || []; const href = list.pop(); kept("sessionStorage", "zooms", list); return href; },
  clearOnPreset() {
    const q = new URL(window.location.href).searchParams;
    if (!q.has("from") && !q.has("last")) kept("sessionStorage", "zooms", []);
  },
};

// A checkbox or radio takes clicks anywhere in its cell, not only on its 13 px box.
function wide(cell, input) {
  cell.append(input);
  cell.style.cursor = "pointer";
  cell.onclick = (e) => { if (e.target !== input && !input.disabled) input.click(); };
}

return {
  mounted() {
    // Until its first draw the chart has no element marked drawn, which hides
    // its card (page CSS), and it takes the height it last had in this browser. The charts of
    // a tab arrive together, so the cards appear at once, in place; the kept
    // height keeps the page's length, and so its scroll position, steady.
    const height = kept("localStorage", `height:${this.el.id}`);
    if (height) this.el.style.minHeight = `${height}px`;
    this.handleEvent("lookback:data", (p) => p.id === this.el.id && this.draw(p));
    // A range, tab, compare or marker click fades the chart until its new data is drawn.
    this.fade = (e) => { if (e.detail && e.detail.kind === "patch") this.el.style.opacity = "0.5"; };
    window.addEventListener("phx:page-loading-start", this.fade);
    this.focus = null;
    // Lines ticked on or off on a one-series chart, kept across ranges and reloads.
    this.shown = new Map(Object.entries(kept("localStorage", `shown:${this.el.id}`) || {}));
    // Series ticked and measures picked, kept across reloads and sent back on mount.
    this.picks = kept("localStorage", `picks:${this.el.id}`) || {labels: null, measures: {}};
    if (this.picks.labels || Object.keys(this.picks.measures).length)
      this.pushEvent("lookback:restore", {chart: this.el.id, ...this.picks});
    // Picks sent but not yet answered. A reply drawn meanwhile predates the
    // later picks, so the table shows these over it until every reply is in.
    this.pending = 0;
    this.wanted = {labels: null, measures: new Map()};
    // The charts follow the card's width when the window changes size.
    this.resizer = new ResizeObserver(() => {
      const width = this.el.clientWidth;
      for (const c of this.charts || []) if (width && c.u.width !== width) c.u.setSize({width, height: c.u.height});
    });
    this.resizer.observe(this.el);
  },

  destroyed() {
    window.removeEventListener("phx:page-loading-start", this.fade);
    this.resizer.disconnect();
    this.destroy();
  },

  draw(p) {
    if (p.empty) return this.empty(p.empty);
    this.payload = p;
    zone = zoned(p.zone);
    // A status chart is split: traffic above, errors below, each on its own scale.
    // "all" is the total of every class, drawn with the traffic.
    const status = p.series.length > 1 && p.series.every((s) => s.label === "all" || statusClass(s.label));
    const error = (s) => statusClass(s.label) >= "4";
    const errors = p.series.filter(error).reduce((n, s) => n + (s.count || 0), 0);
    const parts = status
      ? [["requests (all, 1xx–3xx)", (s) => !error(s)],
         [p.total ? `4xx and 5xx: ${pct(errors / p.total)} of ${fmt(p.total)} requests` : "errors (4xx, 5xx)", error]]
      : [[null, () => true]];
    const built = parts
      .map(([title, keep]) => ({title, ...this.build(p, p.series.filter(keep), status)}))
      .filter((b) => b.rows.length);
    const signature = built.map((b) => b.signature).join("/");

    // A refresh with the same lines keeps the charts, so isolation and zoom state survive.
    if (this.charts && this.signature === signature) {
      built.forEach((b, k) => Object.assign(this.charts[k], {rows: b.rows, coverage: b.coverage}).u.setData(b.data));
      this.table();
      return this.settle();
    }

    this.destroy();
    this.signature = signature;
    this.el.textContent = "";
    this.tip = document.createElement("div");
    this.tip.className = "small";
    this.tip.style.cssText = "position:absolute;display:none;pointer-events:none;background:#fff;border:1px solid #d1d5db;border-radius:4px;padding:4px 6px;z-index:10;white-space:pre;font-size:12px";
    this.el.style.position = "relative";
    this.el.appendChild(this.tip);
    this.charts = built.map((b) => {
      if (b.title) {
        const caption = document.createElement("div");
        caption.className = "text-muted mt-1";
        caption.style.fontSize = "12px";
        caption.textContent = b.title;
        this.el.appendChild(caption);
      }
      const box = document.createElement("div");
      this.el.appendChild(box);
      const chart = {rows: b.rows, coverage: b.coverage};
      chart.u = new window.uPlot(this.options(b, chart, built.length > 1 ? 160 : 240), b.data, box);
      this.listen(chart.u);
      return chart;
    });
    this.el.uplot = this.charts[0].u;
    this.el.uplots = this.charts.map((c) => c.u);
    this.legend = document.createElement("div");
    this.el.appendChild(this.legend);
    this.table();
    this.settle();
  },

  // uPlot sizes its canvas after a microtask, so the height is read a frame later.
  settle() {
    if (this.el.firstElementChild) this.el.firstElementChild.classList.add("lookback-drawn");
    this.el.style.minHeight = "";
    this.el.style.opacity = "";
    zooms.clearOnPreset();
    requestAnimationFrame(() => this.el.offsetHeight && kept("localStorage", `height:${this.el.id}`, this.el.offsetHeight));
  },

  // Lines for one chart: per series and column a row, with its band and compared line.
  build(p, list, status) {
    const paired = p.paired;
    const width = paired ? 2 * p.step : p.step;
    const first = list[0] ? Object.values(list[0].cols)[0] : [];
    const n = paired ? first.length / 2 : first.length;
    // Whole-day buckets start at local midnight in the configured zone, so their starts are sent.
    const at = (i) => (p.starts ? p.starts[i] ?? p.starts[p.starts.length - 1] + (i - p.starts.length + 1) * width : p.start + i * width);
    const x = Array.from({length: n}, (_, i) => at(i));
    const pick = (values, k) => Array.from({length: n}, (_, i) => (paired ? values[2 * i + k] : values[i]) ?? null);
    const many = several(p);
    // With several series one column each (p99, rate, mean or last); with one, all of
    // them, and a single rate is named by its unit ("per minute").
    // With several series the server sends each series' chosen measure only.
    // A distribution with no p50 or p99 in the window, such as history kept from a
    // summary before the metric became a distribution, opens on its mean.
    const empty = (s, c) => !(s.cols[c] || []).some((v) => v != null);
    const quantiles = list.some((s) => !empty(s, "p50") || !empty(s, "p99"));
    const hidden = many ? [] : p.kind === "distribution" ? ["min", "p90", "p999", ...(quantiles ? ["mean"] : []), "max"] : ["p90", "p999"];
    const series = [{}], data = [x], bands = [], rows = [];
    const taken = new Set(), seen = {};
    let others = 0;

    const add = (s, values) => (series.push({points: {filter: lonePoints}, ...s}), data.push(values), series.length - 1);

    list.forEach((s) => {
      // Colour for "all", the top few and every status series; grey for the rest.
      // A series too sparse to draw takes no coloured slot.
      const focus = !many || status || s.label === "all" || (!s.sparse && others++ < coloured);
      const base = !many ? null : s.label === "all" ? allColour : status ? statusColour(s.label, seen) : focus ? hueFor(s.label, taken) : grey;
      const old = p.compare && p.compare.series.find((c) => c.label === s.label);
      (s.measure ? [s.measure] : p.columns).forEach((col) => {
        // One series: min and max as a dashed grey envelope, the rest in hues.
        const edge = !many && (col === "min" || col === "max");
        const colour = base || (edge ? "#64748b" : hueFor(col, taken));
        const row = {name: many ? s.label : col === "rate" ? p.unit : measureName(col), measure: col, count: s.count, sum: s.sum, share: s.share, oldCount: old && old.count, available: s.available, stats: s.stats, dash: edge ? [4, 3] : undefined, colour, focus, end: focus && many, show: many ? true : this.shown.get(col) ?? !hidden.includes(col), sparse: s.sparse};
        row.key = `${list[0].label}|${series.length}`;
        row.values = pick(s.cols[col], paired ? 1 : 0);
        // Across minutes with no events, a thin grey line under the coloured one.
        const joined = joinEmpty(row.values.slice(), p.coverage || []);
        if (joined.includes(undefined))
          row.join = add({label: `${row.name} (no events)`, stroke: grey, width: 1, show: row.show, points: {show: false}}, joined);
        row.si = add({label: row.name, stroke: this.stroke(row, colour), width: focus ? 1.5 : 1, show: row.show, dash: row.dash}, row.values);
        if (paired && focus) {
          row.lo = add({label: `${row.name} (low)`, stroke: this.stroke(row, colour, "99"), width: 0.5, show: row.show}, pick(s.cols[col], 0));
          bands.push({series: [row.si, row.lo], fill: colour + "22"});
        }
        // The compared window: same colour, fainter and thinner, on the current
        // window's grid, drawn for coloured lines; every row gets its "vs" figure.
        if (old) row.old = pick(old.cols[col] || [], paired ? 1 : 0);
        if (old && focus) {
          row.cmp = add({label: `${row.name} (${p.compare.label})`, stroke: this.stroke(row, colour, "66"), width: 1, show: row.show}, row.old);
        }
        rows.push(row);
      });
    });

    const coverage = {at, values: p.coverage || []};
    // A chart of zeros gets a 0 to 1 axis rather than uPlot's 0 to 100.
    const zero = data.slice(1).every((vs) => vs.every((v) => !v));
    return {series, data, bands, rows, coverage, zero, signature: series.map((s) => s.label).join("|") + paired + zero};
  },

  // A line's colour, faded while another row is hovered.
  stroke(row, colour, alpha = "") {
    return () => this.focus && this.focus !== row.key ? colour + "33" : row.focus || this.focus === row.key ? colour + alpha : grey;
  },

  options(b, chart, height) {
    const p = this.payload;
    return {
      width: this.el.clientWidth || 800,
      height,
      series: b.series,
      bands: b.bands,
      legend: {show: false},
      // The same right margin on every chart, so one moment sits at one x down the page.
      padding: [8, 110, 0, 0],
      tzDate: (ts) => zone ? window.uPlot.tzDate(new Date(ts * 1000), zone) : new Date(ts * 1000),
      scales: b.zero ? {y: {range: [0, 1]}} : {},
      axes: [{}, {label: p.unit, size: 70, labelGap: 8, values: (u, splits) => splits.map(fmt)}],
      // Drags are handled in listen(), so they work when the pointer leaves the plot.
      cursor: {drag: {x: false, y: false}, sync: {key: this.el.id}},
      hooks: {
        setCursor: [(u) => this.hover(u)],
        // Read from the chart, which a refresh with the same lines updates.
        drawClear: [(u) => drawCoverage(u, chart.coverage)],
        draw: [(u) => { drawMarkers(u, this.payload.markers || []); drawEndLabels(u, chart.rows); }],
      },
    };
  },

  // Marker hover shows the details of every marker line under the pointer, one
  // per row (a release and its migrations share a moment); a click centres the
  // window on the first.
  listen(u) {
    // A marker is hit within 8 px of its line, or anywhere on its label.
    const near = (e) => {
      const r = u.over.getBoundingClientRect(), x = e.clientX - r.left, y = e.clientY - r.top;
      const onLabel = (u.markerLabels || []).filter((l) => x >= l.x0 && x <= l.x1 && y >= l.y0 && y <= l.y1).map((l) => l.m);
      const onLine = groupMarkers(u, this.payload.markers || []).filter((m) => Math.abs(u.valToPos(m.at, "x") - x) <= 8);
      return [...onLabel, ...onLine.filter((m) => !onLabel.some((l) => l.at === m.at && l.kind === m.kind))];
    };
    // A drag selects a window. It goes on while the pointer is outside the plot,
    // even outside the window, and an end beyond the plot is the plot's edge.
    // An end at or past the right edge, or within 12 px of it, is "now" on a
    // view ending now.
    u.over.addEventListener("mousedown", (e) => {
      if (e.button !== 0) return;
      this.dragged = false;
      const r = u.over.getBoundingClientRect(), x0 = e.clientX - r.left;
      const at = (ev) => Math.min(Math.max(ev.clientX - r.left, 0), r.width);
      const move = (ev) => {
        const x1 = at(ev);
        u.setSelect({left: Math.min(x0, x1), width: Math.abs(x1 - x0), top: 0, height: r.height}, false);
      };
      const up = (ev) => {
        document.removeEventListener("mousemove", move);
        document.removeEventListener("mouseup", up);
        const x1 = at(ev);
        u.setSelect({left: 0, width: 0, top: 0, height: 0}, false);
        if (Math.abs(x1 - x0) < 3) return;
        this.dragged = true;
        this.zoom(u, Math.min(x0, x1), Math.max(x0, x1), ev.clientX >= r.right - 12);
      };
      document.addEventListener("mousemove", move);
      document.addEventListener("mouseup", up);
    });
    u.over.addEventListener("mousemove", (e) => {
      const [m, ...more] = near(e);
      if (!m) return (this.tip.style.display = "none");
      const r = u.over.getBoundingClientRect(), host = this.el.getBoundingClientRect();
      const line = (m) => [`${m.kind === "mark" ? "mark: " : ""}${m.label || m.kind}`, m.detail, m.last ? `${time(m.at)} to ${time(m.last)}` : time(m.at)].filter(Boolean).join(" · ");
      this.tip.textContent = [m, ...more].map(line).join("\n");
      const x = r.left - host.left + u.valToPos(m.at, "x");
      this.tip.style.top = `${r.top - host.top + 4}px`;
      this.tip.style.display = "block";
      // Left of the line when it would overflow the chart on the right.
      const w = this.tip.offsetWidth;
      this.tip.style.left = `${x + 8 + w > host.width ? Math.max(0, x - 8 - w) : x + 8}px`;
    });
    u.over.addEventListener("mouseleave", () => (this.tip.style.display = "none"));
    u.over.addEventListener("click", (e) => {
      const [m] = near(e);
      // A marker already at the centre stays put, so a double-click there
      // steps back rather than centring it again.
      if (!m || this.dragged || Math.abs(u.valToPos(m.at, "x") - u.over.clientWidth / 2) <= 8) return;
      const half = Math.round((u.scales.x.max - u.scales.x.min) / 2);
      zooms.push();
      this.pushEvent("lookback:zoom", {from: m.at - half, to: m.at + half, centre: true});
    });
    // Double-click steps back one zoom level.
    // The previous window comes from this tab's history of zooms, which a
    // reload keeps; with none, the server goes back to the default range.
    u.over.addEventListener("dblclick", () => {
      const href = zooms.pop();
      if (href) this.js().patch(href); else this.pushEvent("lookback:back", {});
    });
  },

  // The table under the chart: one row per line, worst first as the server ranked them.
  // Checkboxes choose which series are drawn; a click on a name isolates its line.
  // With several series, each measure is a group of radio, latest and peak, and
  // the radio picks the measure drawn for that series.
  table() {
    const p = this.payload, many = several(p);
    const rows = this.charts.flatMap((c) => c.rows.map((r) => ({...r, chart: c})));
    const drawn = new Set(rows.map((r) => r.name));
    const extra = many ? (p.ranked || []).filter((l) => !drawn.has(l)) : [];
    const measures = many && p.measures ? p.measures : [];
    const mixed = new Set(rows.map((r) => r.measure)).size > 1;
    const vs = p.compare ? [`vs ${p.compare.label}`] : [];
    // Samples per series in the window: a column with several series, a caption with one.
    const counted = p.series.some((s) => s.count != null);
    // A count per series, a share where it has a denominator, and for a
    // distribution or summary the total its rows rank by.
    const countCol = many && counted ? ["count"] : [];
    const totals = many && p.series.some((s) => s.sum != null);
    const totalCol = totals ? [seconds[p.unit] ? "total time" : "total"] : [];
    const shareCol = many && p.series.some((s) => s.share != null) ? [p.share_label || "share"] : [];
    // An empty cell reads "–"; the heading says why: no samples in a recorded
    // bucket, or not recording.
    const empty = this.idx != null && rows.every((r) => r.chart.u.data[r.si][this.idx] == null);
    const state = this.idx == null ? null : slotState(p.coverage || [], this.idx) || (empty && (p.coverage || [])[this.idx] > 0 ? "no samples" : null);
    const at = this.at ? [time(this.at), state].filter(Boolean).join(" · ") : "latest";
    const wanted = this.wanted;
    const ticks = (label) => wanted.labels ? wanted.labels.includes(label) : drawn.has(label);
    const measureOf = (r) => wanted.measures.get(r.name) || wanted.measures.get("*") || r.measure;
    const t = document.createElement("table");
    t.className = "table table-sm mb-0 mt-2";
    t.style.cssText = "font-size:12px;line-height:1.2;width:auto";
    const th = (tr, text, opts = {}) => {
      const c = document.createElement("th");
      c.className = `font-weight-normal ${opts.cls || "text-muted"} pr-2`;
      c.style.whiteSpace = "nowrap";
      c.textContent = text;
      if (opts.span) c.colSpan = opts.span;
      tr.append(c);
    };
    const head = t.createTHead();
    if (measures.length) {
      const top = head.insertRow();
      th(top, "");
      th(top, mixed ? "mixed measures" : "", {cls: "text-warning"});
      [...countCol, ...totalCol, ...shareCol, ...vs].forEach(() => th(top, ""));
      // A click on a measure's heading picks it for every series.
      for (const m of measures) {
        th(top, measureName(m), {span: 3, cls: "text-muted text-center border-left"});
        const h = top.lastChild;
        h.style.cursor = "pointer";
        h.title = `${measureName(m)} for every series`;
        h.onclick = () => this.measure(m);
      }
      const sub = head.insertRow();
      ["", "", ...countCol, ...totalCol, ...shareCol, ...vs].forEach((c) => th(sub, c));
      // A radio over each measure's column picks it for every series; it is
      // on when every series that has the measure shows it.
      for (const m of measures) {
        th(sub, "", {cls: "text-muted border-left"});
        const radio = document.createElement("input");
        radio.type = "radio";
        radio.name = `${this.el.id}:*`;
        radio.title = `${measureName(m)} for every series`;
        const able = rows.filter((r) => (r.stats || {})[m]);
        radio.checked = able.length > 0 && able.every((r) => measureOf(r) === m);
        radio.disabled = !able.length;
        radio.onchange = () => this.measure(m);
        wide(sub.lastChild, radio);
        th(sub, "latest");
        th(sub, "peak");
      }
    } else {
      const row = head.insertRow();
      ["", "", ...countCol, ...totalCol, ...shareCol, at, "peak", ...vs].forEach((c) => th(row, c));
    }
    // A checkbox over the series' checkboxes ticks every series, or when all
    // are ticked goes back to the top ranked.
    if (many) {
      const labels = [...rows.map((r) => r.name), ...extra];
      const ticked = labels.filter(ticks).length;
      const all = this.checkbox(ticked === labels.length, (on) => this.choose(on ? labels : null), "");
      all.indeterminate = ticked > 0 && ticked < labels.length;
      all.title = ticked === labels.length ? "Show the top ranked series" : "Show every series";
      wide(head.rows[head.rows.length - 1].cells[0], all);
    }
    const body = t.createTBody();
    // Values stay on one line, so rows keep their height as the pointer moves.
    const cell = (tr, text, cls) => { const td = tr.insertCell(); td.textContent = text; td.style.whiteSpace = "nowrap"; if (cls) td.className = cls; return td; };

    rows.forEach((r) => {
      const tr = body.insertRow();
      const box = this.checkbox(many ? ticks(r.name) : r.chart.u.series[r.si].show, (on) => many ? this.pick(box) : this.remember(r, on), r.name);
      wide(tr.insertCell(), box);
      const name = tr.insertCell();
      // Styles set from script, not parsed from HTML, so a nonce-only CSP allows them.
      const swatch = document.createElement("span");
      swatch.style.cssText = `display:inline-block;width:18px;border-top:2px ${r.dash ? "dashed" : "solid"} ${r.focus ? r.colour : grey};vertical-align:middle;margin-right:6px`;
      name.append(swatch, r.name);
      if (r.sparse) {
        tr.className = "text-muted";
        const note = document.createElement("span");
        note.className = "font-italic ml-1";
        note.textContent = `too few samples for ${measureName(r.measure)}`;
        name.append(note);
      }
      name.style.cursor = "pointer";
      name.style.whiteSpace = "nowrap";
      name.onclick = () => this.isolate(r);
      if (countCol.length) cell(tr, fmt(r.count)).title = r.count == null ? "" : r.count.toLocaleString();
      if (totals) cell(tr, seconds[p.unit] ? duration(r.sum, p.unit) : fmt(r.sum));
      if (shareCol.length) cell(tr, r.share == null ? "" : pct(r.share));
      const value = this.idx != null ? r.chart.u.data[r.si][this.idx] : lastOf(r.values);
      const current = fmt(value);
      if (!measures.length) { cell(tr, current); cell(tr, fmt(peakOf(r.values))); }
      if (p.compare) {
        // Counters compare counts; other kinds the mean of the drawn values.
        const totals = p.kind === "counter" && r.count != null;
        const now = totals ? r.count : meanOf(r.values), then = totals ? r.oldCount : r.old && meanOf(r.old);
        const pct = now != null && then ? Math.abs(100 * (now - then) / then) : null;
        // The cell names what it compares, since rows can show different measures.
        const what = totals ? "count" : measureName(r.measure);
        const change = then === 0 && now ? "new" : pct == null ? "–" : `${now >= then ? "+" : "−"}${pct.toFixed(pct < 10 ? 1 : 0)}%`;
        cell(tr, change === "–" ? change : `${what} ${change}`);
      }
      for (const m of measures) {
        const chosen = measureOf(r) === m, stats = (r.stats || {})[m];
        const radio = document.createElement("input");
        radio.type = "radio";
        radio.name = `${this.el.id}:${r.name}`;
        radio.checked = chosen;
        radio.disabled = !stats;
        radio.onchange = () => this.measure(m, r.name);
        wide(cell(tr, "", "border-left"), radio);
        const strong = chosen ? "font-weight-bold" : "";
        cell(tr, chosen && r.measure === m ? current : fmt(stats && stats[0]), strong);
        cell(tr, fmt(stats && stats[1]), strong);
      }
      tr.onmouseenter = () => this.highlight(r);
      tr.onmouseleave = () => this.highlight(null);
    });

    const width = 2 + countCol.length + totalCol.length + shareCol.length + vs.length + (measures.length ? 3 * measures.length : 2);
    extra.forEach((label) => {
      const tr = body.insertRow();
      tr.className = "text-muted";
      wide(tr.insertCell(), this.checkbox(ticks(label), () => this.choose(this.ticked()), label));
      cell(tr, label);
      for (let k = 2; k < width; k++) cell(tr, "");
    });

    // Wide tables scroll inside the card rather than overflow it.
    const scroll = document.createElement("div");
    scroll.style.overflowX = "auto";
    scroll.append(t);
    const parts = [];
    if (p.copying) {
      const note = document.createElement("div");
      note.className = "text-muted font-italic mt-2";
      note.style.fontSize = "12px";
      note.textContent = "Older history is being copied from a previous file format; it appears as each series finishes.";
      parts.push(note);
    }
    const note = (text) => {
      const div = document.createElement("div");
      div.className = "text-muted mt-2";
      div.style.fontSize = "12px";
      div.textContent = text;
      parts.push(div);
    };
    // With compare, both windows are read in the buckets the longer reach needs.
    const bucket = p.compare ? `; ${span(bucketWidth(p))} buckets, shared with the compared window` : "";
    // While hovering, the bold cells hold the values at the pointer; the line
    // above the table says so, on the ranking's line so the table does not move.
    const hovered = measures.length && this.at ? `bold values at ${at}` : "";
    const ranked = [p.rank && `Series ranked ${p.rank}${bucket}`, hovered].filter(Boolean).join("; ");
    if (many && ranked) note(ranked[0].toUpperCase() + ranked.slice(1));
    // One tagged series: its tags, since the table names its lines by measure.
    const tags = !many && p.series[0] && p.series[0].tags ? Object.entries(p.series[0].tags) : [];
    if (tags.length || (!many && bucket)) note([tags.map(([k, v]) => `${k} ${v}`).join(", "), bucket.slice(2)].filter(Boolean).join("; "));
    parts.push(scroll);
    if (!many && counted) {
      const caption = document.createElement("div");
      caption.className = "text-muted mt-1";
      caption.style.fontSize = "12px";
      caption.textContent = `count ${fmt(p.series[0].count)} in this window`;
      parts.push(caption);
    }
    this.legend.replaceChildren(...parts);
    // The checkboxes line up with the plot's left edge, right of the y-axis;
    // measured after layout.
    requestAnimationFrame(() => {
      const box = this.legend.querySelector("input[type=checkbox]"), over = this.charts && this.charts[0].u.over;
      if (!box || !over || !box.offsetParent) return;
      const shift = over.getBoundingClientRect().left - box.getBoundingClientRect().left;
      this.legend.style.paddingLeft = `${Math.max(0, (parseFloat(this.legend.style.paddingLeft) || 0) + shift)}px`;
    });
  },

  checkbox(checked, change, value) {
    const box = document.createElement("input");
    box.type = "checkbox";
    box.checked = checked;
    box.value = value;
    box.onchange = () => change(box.checked);
    return box;
  },

  // The last ticked series stays ticked: a chart with none has nothing to draw.
  pick(box) {
    const labels = this.ticked();
    if (labels.length) this.choose(labels); else box.checked = true;
  },

  ticked() {
    return [...this.legend.querySelectorAll("tbody input[type=checkbox]:checked")].map((b) => b.value);
  },

  // `labels` null goes back to the top ranked.
  choose(labels) {
    this.wanted.labels = labels;
    this.keep({...this.picks, labels});
    this.send("lookback:series", {chart: this.el.id, labels});
  },

  // A measure for one series, or without a label for every series.
  measure(m, label) {
    if (!label) this.wanted.measures.clear();
    this.wanted.measures.set(label || "*", m);
    this.keep({...this.picks, measures: label ? {...this.picks.measures, [label]: m} : {"*": m}});
    this.send("lookback:measure", label ? {chart: this.el.id, label, measure: m} : {chart: this.el.id, measure: m});
  },

  keep(picks) {
    this.picks = picks;
    kept("localStorage", `picks:${this.el.id}`, picks);
  },

  send(event, payload) {
    this.pending++;
    this.pushEvent(event, payload, () => {
      if (--this.pending > 0) return;
      this.wanted = {labels: null, measures: new Map()};
      if (this.payload) this.table();
    });
  },

  toggle(r, on) {
    for (const i of [r.join, r.si, r.lo, r.cmp]) if (i != null) r.chart.u.setSeries(i, {show: on});
  },

  // A line ticked on or off on a one-series chart stays so across ranges.
  remember(r, on) {
    this.shown.set(r.measure, on);
    kept("localStorage", `shown:${this.el.id}`, Object.fromEntries(this.shown));
    this.toggle(r, on);
  },

  isolate(r) {
    const all = this.charts.flatMap((c) => c.rows.map((row) => [c, row]));
    const alone = this.isolated !== r.name;
    this.isolated = alone ? r.name : null;
    for (const [c, row] of all) this.toggle({...row, chart: c}, alone ? row.name === r.name : row.show);
  },

  highlight(r) {
    this.focus = r ? r.key : null;
    this.charts.forEach((c) => c.u.redraw(false));
  },

  hover(u) {
    const idx = u.cursor.idx;
    if (idx === this.idx) return;
    this.idx = idx;
    this.at = idx != null ? u.data[0][idx] : null;
    this.table();
  },

  destroy() {
    (this.charts || []).forEach((c) => c.u.destroy());
    this.charts = this.signature = this.isolated = this.focus = this.idx = this.at = null;
  },

  empty(e) {
    this.destroy();
    this.el.uplot = this.el.uplots = null;
    this.el.textContent = "";
    const note = document.createElement("p");
    note.className = "text-muted mb-0";
    note.style.fontSize = "13px";
    this.el.appendChild(note);
    note.textContent = e.quiet ? "No samples in this window."
      : e.off ? "Lookback was not recording in this window."
      : e.since ? `Recording started ${time(e.since)}. Points appear as each minute closes.`
      : "No data recorded yet. Points appear as each minute closes.";
    this.settle();
  },

  // Every chart on the page shows the new window at once, from the rows it
  // has, while the finer rows load.
  zoom(u, left, right, edge) {
    const from = Math.floor(u.posToVal(left, "x")), to = Math.ceil(u.posToVal(right, "x"));
    for (const el of document.querySelectorAll("[phx-hook$='LookbackChart']"))
      for (const each of el.uplots || []) each.setScale("x", {min: from, max: to});
    zooms.push();
    this.pushEvent("lookback:zoom", {from, to, edge});
  },
};
