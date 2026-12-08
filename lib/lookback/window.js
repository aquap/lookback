// Hook for the custom window's button: the body of a function that returns the hook.
// A fixed window reads start to end in the charts' time zone, without the date
// where it is today, or where the end falls on the start's day. A window that
// follows the latest data reads from how long ago it starts to "now"; its
// title gives the clock times.
const zoned = (z) => { if (!z) return undefined; try { new Intl.DateTimeFormat(undefined, {timeZone: z}); return z; } catch (_) { return undefined; } };

// "31 minutes ago", "5 hours ago", "12 days ago", to the nearest whole unit.
const ago = (s) => {
  const [n, unit] = s < 5400 ? [Math.round(s / 60), "minute"] : s < 2 * 86400 ? [Math.round(s / 3600), "hour"] : [Math.round(s / 86400), "day"];
  return `${n} ${unit}${n === 1 ? "" : "s"} ago`;
};

return {
  mounted() {
    this.render();
    this.timer = setInterval(() => this.render(), 15000);
  },

  updated() { this.render(); },

  destroyed() { clearInterval(this.timer); },

  render() {
    const d = this.el.dataset, zone = zoned(d.zone), now = Date.now() / 1000;
    const from = d.last ? now - Number(d.last) : Number(d.from), to = d.last ? null : Number(d.to);
    const at = (t) => new Date(t * 1000);
    const day = (t) => at(t).toLocaleDateString("en-CA", {timeZone: zone});
    const hm = (t) => at(t).toLocaleTimeString(undefined, {timeZone: zone, hour: "2-digit", minute: "2-digit", hourCycle: "h23"});
    const date = (t) => at(t).toLocaleDateString(undefined, {timeZone: zone, day: "numeric", month: "short", year: day(t).slice(0, 4) === day(now).slice(0, 4) ? undefined : "numeric"});
    const start = day(from) === day(now) ? hm(from) : `${date(from)} ${hm(from)}`;
    const end = to == null ? hm(now) : day(to) === day(from) ? hm(to) : `${date(to)} ${hm(to)}`;
    this.el.textContent = d.last ? `${ago(Number(d.last))} – now` : `${start} – ${end}`;
    this.el.title = `${start} – ${end}. Double-click a chart to go back.`;
  },
};
