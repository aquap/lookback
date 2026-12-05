// Chart hook for Lookback.Page: the body of a function that returns the hook.

// Vertical lines: deploys solid, restarts dotted, migrations dashed, marks in another colour.
const markerStyle = {deploy: [[], "#6b7280"], restart: [[2, 3], "#6b7280"], migration: [[6, 4], "#6b7280"], mark: [[], "#d97706"]};

function drawMarkers(u, markers) {
  const ctx = u.ctx, {top, height} = u.bbox;
  ctx.save();
  ctx.lineWidth = 1;
  let labelEnd = -Infinity;
  for (const m of markers) {
    const x = Math.round(u.valToPos(m.at, "x", true));
    if (x < u.bbox.left || x > u.bbox.left + u.bbox.width) continue;
    const [dash, colour] = markerStyle[m.kind] || markerStyle.mark;
    ctx.setLineDash(dash);
    ctx.strokeStyle = colour;
    ctx.beginPath();
    ctx.moveTo(x, top);
    ctx.lineTo(x, top + height);
    ctx.stroke();
    // A label that would overlap the previous one is skipped.
    if (m.kind !== "restart" && m.label) {
      ctx.fillStyle = colour;
      ctx.textAlign = "left";
      ctx.textBaseline = "top";
      ctx.font = `${10 * devicePixelRatio}px system-ui, sans-serif`;
      // Beside the line, on its left when it would run past the plot's right edge.
      const w = ctx.measureText(m.label).width, gap = 4 * devicePixelRatio;
      const lx = x + gap + w > u.bbox.left + u.bbox.width ? x - gap - w : x + gap;
      if (lx < labelEnd) continue;
      ctx.fillText(m.label, lx, top + 2 * devicePixelRatio);
      labelEnd = lx + w + 2 * gap;
    }
  }
  ctx.restore();
}

// Grey bars over display buckets with missing data: no rows, or rows covering
// less than the whole span. Buckets before the first row or after the last are left clear.
function drawCoverage(u, c) {
  if (!c) return;
  const ctx = u.ctx, {top, height} = u.bbox;
  const first = c.values.findIndex((v) => v != null);
  const last = c.values.findLastIndex((v) => v != null);
  ctx.save();
  ctx.fillStyle = "rgba(107, 114, 128, 0.15)";
  c.values.forEach((v, i) => {
    if (i < first || i > last || v >= 1) return;
    const x0 = u.valToPos(c.start + i * c.width, "x", true);
    const x1 = u.valToPos(c.start + (i + 1) * c.width, "x", true);
    ctx.fillRect(x0, top, x1 - x0, height);
  });
  ctx.restore();
}

// HTTP status series: success green, redirects blue, client errors purples, server errors reds.
const statusColours = {"1": ["#64748b"], "2": ["#16a34a", "#15803d", "#22c55e"], "3": ["#2563eb", "#0891b2"],
  "4": ["#9333ea", "#c026d3", "#7c3aed", "#a855f7"], "5": ["#dc2626", "#b91c1c", "#ef4444", "#991b1b"]};

function statusColour(label, seen) {
  const m = /^([1-5])(xx|\d\d)$/.exec(label);
  if (!m) return null;
  const shades = statusColours[m[1]];
  const n = seen[m[1]] = (seen[m[1]] ?? -1) + 1;
  return shades[n % shades.length];
}

// Indices of values with gaps on both sides, which uPlot would not draw.
function lonePoints(u, si, show) {
  if (show) return null;
  const d = u.data[si], idxs = [];
  for (let i = 0; i < d.length; i++)
    if (d[i] != null && d[i - 1] == null && d[i + 1] == null) idxs.push(i);
  return idxs;
}

return {
  mounted() {
    this.handleEvent("lookback:data", (p) => p.id === this.el.id && this.draw(p));
  },

  draw(p) {
    if (p.empty) return this.empty(p.empty.since);
    // A display bucket holding several rows arrives as a low and a high value;
    // it is drawn as a shaded band between them, the high value as the line.
    const paired = p.step !== p.tier;
    const width = paired ? 2 * p.step : p.step;
    const first = p.series[0] ? p.series[0].cols[p.columns[0]] : [];
    const n = paired ? first.length / 2 : first.length;
    const x = Array.from({length: n}, (_, i) => p.start + i * width);
    const pick = (values, k) => Array.from({length: n}, (_, i) => (paired ? values[2 * i + k] : values[i]) ?? null);
    const series = [{}];
    const data = [x];
    const bands = [];
    const pairs = {};
    const colours = ["#2563eb", "#dc2626", "#16a34a", "#9333ea", "#ea580c", "#0891b2", "#be185d", "#4d7c0f", "#a16207", "#475569"];
    const many = p.series.length > 1;
    // With several series, one line each: p99, mean or last. Others from the legend.
    const hidden = many ? ["p50", "p90", "p999", "min", "max"] : ["p90", "p999"];

    const add = (label, values, colour, opts) => {
      series.push({label, stroke: colour, points: {filter: lonePoints}, ...opts});
      data.push(values);
      return series.length - 1;
    };

    // With several series, the other columns are left out rather than listed hidden.
    const columns = many ? p.columns.filter((c) => !hidden.includes(c)) : p.columns;

    // Each series keeps one colour, shared by its compared window.
    const seen = {};
    const seriesColours = p.series.map((s, si) => statusColour(s.label, seen) || colours[si % colours.length]);
    const colourOf = (si, ci) => many ? seriesColours[si] : colours[ci % colours.length];

    p.series.forEach((s, si) => {
      columns.forEach((col, ci) => {
        const colour = colourOf(si, ci);
        const show = !hidden.includes(col);
        const label = many ? `${s.label} ${col}` : col;
        const hi = add(label, pick(s.cols[col], paired ? 1 : 0), colour, {width: 1.5, show});
        if (!paired) return;
        const lo = add(`${label} (low)`, pick(s.cols[col], 0), colour, {width: 0.5, show, alpha: 0.6});
        pairs[hi] = lo;
        bands.push({series: [hi, lo], fill: colour + "22"});
      });
    });

    // The compared window: same colours at lower intensity, on the current window's grid.
    if (p.compare) {
      p.compare.series.forEach((s, si) => {
        columns.forEach((col, ci) => {
          if (hidden.includes(col)) return;
          const values = s.cols[col] || [];
          add(`${many ? s.label + " " : ""}${col} (${p.compare.label})`, pick(values, paired ? 1 : 0),
            colourOf(si, ci) + "66", {width: 1, dash: [3, 3]});
        });
      });
    }

    const lows = new Set(Object.values(pairs));
    const opts = {
      width: this.el.clientWidth || 800,
      height: 240,
      series,
      bands,
      axes: [{}, {label: p.unit === "unit" ? "" : p.unit, size: 70, labelGap: 8}],
      cursor: {drag: {x: true, y: false}},
      hooks: {
        init: [(u) => u.root.querySelectorAll(".u-legend .u-series").forEach((el, i) => lows.has(i) && (el.style.display = "none"))],
        setSeries: [(u, i, o) => pairs[i] && u.setSeries(pairs[i], {show: o.show})],
        setSelect: [(u) => this.zoom(u)],
        drawClear: [(u) => drawCoverage(u, this.coverage)],
        draw: [(u) => drawMarkers(u, this.markers)],
      },
    };

    // A refresh with the same series keeps the chart, so legend toggles survive.
    this.markers = p.markers || [];
    this.coverage = {start: p.start, width, values: (p.series[0] && p.series[0].coverage) || []};
    const labels = series.map((s) => s.label).join("|") + paired;
    if (this.chart && this.labels === labels) return this.chart.setData(data);
    this.labels = labels;
    if (this.chart) this.chart.destroy();
    this.el.textContent = "";
    this.chart = this.el.uplot = new window.uPlot(opts, data, this.el);
    this.el.ondblclick = () => this.pushEvent("lookback:reset", {});
  },

  empty(since) {
    if (this.chart) this.chart.destroy();
    this.el.textContent = "";
    this.chart = this.el.uplot = this.labels = null;
    const note = document.createElement("p");
    note.className = "text-muted small mb-0";
    this.el.appendChild(note);
    note.textContent = since
      ? `Recording started ${new Date(since * 1000).toLocaleString()}. Points appear as each minute closes.`
      : "No data recorded yet. Points appear as each minute closes.";
  },

  zoom(u) {
    if (u.select.width < 2) return;
    const from = Math.floor(u.posToVal(u.select.left, "x"));
    const to = Math.ceil(u.posToVal(u.select.left + u.select.width, "x"));
    clearTimeout(this.timer);
    this.timer = setTimeout(() => this.pushEvent("lookback:zoom", {from, to}), 250);
  },
};
