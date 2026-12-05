// Chart hook for Lookback.Page: the body of a function that returns the hook.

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
    const n = p.series[0] ? p.series[0].cols[p.columns[0]].length : 0;
    const x = Array.from({length: n}, (_, i) => p.start + i * p.step);
    const series = [{}];
    const data = [x];
    const colours = ["#2563eb", "#dc2626", "#16a34a", "#9333ea", "#ea580c"];
    // Shown from the legend on demand.
    const hidden = ["p90", "p999"];

    p.series.forEach((s, si) => {
      p.columns.forEach((col, ci) => {
        const values = s.cols[col];
        const many = p.series.length > 1;
        series.push({
          label: many ? `${s.label} ${col}` : col,
          stroke: colours[(many ? si : ci) % colours.length],
          width: ci === 0 ? 1.5 : 1,
          show: !hidden.includes(col),
          points: {filter: lonePoints},
        });
        data.push(values);
      });
    });

    const opts = {
      width: this.el.clientWidth || 800,
      height: 240,
      series,
      axes: [{}, {label: p.unit === "unit" ? "" : p.unit}],
      cursor: {drag: {x: true, y: false}},
      hooks: {setSelect: [(u) => this.zoom(u)]},
    };

    if (this.chart) this.chart.destroy();
    this.chart = this.el.uplot = new window.uPlot(opts, data, this.el);
    this.el.ondblclick = () => this.pushEvent("lookback:reset", {});
  },

  zoom(u) {
    if (u.select.width < 2) return;
    const from = Math.floor(u.posToVal(u.select.left, "x"));
    const to = Math.ceil(u.posToVal(u.select.left + u.select.width, "x"));
    clearTimeout(this.timer);
    this.timer = setTimeout(() => this.pushEvent("lookback:zoom", {from, to}), 250);
  },
};
