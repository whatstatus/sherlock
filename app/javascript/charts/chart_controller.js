import { Controller } from "@hotwired/stimulus"
import { LineChart, AreaChart, SimpleBarChart, HeatmapChart, DonutChart, Ruler, AxisChartsTooltip, CartesianScales } from "@carbon/charts"

// Carbon ends a one-point tooltip with a "Group" row. Where that only repeats the title or the
// x axis, the chart sets the group's label to false and the row goes. Charts that shade outages also
// list the ones in the step the pointer is over, from the hovered point to the next.
const getItems = AxisChartsTooltip.prototype.getItems
AxisChartsTooltip.prototype.getItems = function (event) {
  const items = getItems.call(this, event).filter((item) => item.label !== false)
  const { outageItems } = this.getOptions()
  const at = event.detail.data?.[0]?.date
  if (!outageItems || !(at instanceof Date)) return items
  const next = this.model.getDisplayData().reduce((found, d) => (d.date > at && (!found || d.date < found) ? d.date : found), null)
  return [ ...items, ...outageItems(at, next || at) ]
}

// Carbon's ruler only shows the tooltip within 5px of a point, so between points most of a line chart
// didn't react. Snap the pointer to the point whose step it's over: lines step after each point, so
// that's the last one at or before it, or the first one left of all of them.
const showRuler = Ruler.prototype.showRuler
Ruler.prototype.showRuler = function (event, [ x, y ]) {
  const scales = this.services.cartesianScales
  const horizontal = scales.getOrientation() === "horizontal"
  const at = horizontal ? y : x
  const data = this.model.getDisplayData()
  let before = -Infinity, first = Infinity
  for (const datum of data) {
    const value = scales.getDomainValue(datum)
    if (value <= at && value > before) before = value
    if (value < first) first = value
  }
  const snapped = before > -Infinity ? before : first
  showRuler.call(this, event, horizontal ? [ x, snapped ] : [ snapped, y ])
  if (this.getOptions().hoverDots && snapped !== this.dotsAt) drawDots(this, data, snapped)
}

// Line charts mark where the ruler crosses each line, in the line's color. The dots sit in the
// ruler's group, so they hide with it, and are only redrawn when the ruler moves to another point.
function drawDots(ruler, data, at) {
  const scales = ruler.services.cartesianScales
  const { groupMapsTo } = ruler.getOptions().data
  ruler.dotsAt = at
  const points = data.filter((d) => scales.getDomainValue(d) === at && d[scales.getRangeIdentifier(d)] != null && !d[groupMapsTo].endsWith(SAMPLE))
  ruler.parent.select("g.ruler").selectAll("circle.hover-dot").data(points).join("circle")
    .attr("class", "hover-dot").attr("r", 4)
    .attr("cx", at).attr("cy", (d) => scales.getRangeValue(d))
    .style("fill", (d) => ruler.model.getStrokeColor(d[groupMapsTo], d[scales.getDomainIdentifier(d)], d))
}

const hideRuler = Ruler.prototype.hideRuler
Ruler.prototype.hideRuler = function () {
  this.dotsAt = null
  return hideRuler.call(this)
}

// Carbon debounces the ruler on charts with more than 100 points, by up to 600ms depending on the
// count, so the tooltip only moved once the pointer stopped. Follow the pointer, once per frame.
Ruler.prototype.addBackdropEventListeners = function () {
  this.isEventListenerAdded = true
  let frame = null, last = null
  const move = (event) => {
    last = event
    frame ??= requestAnimationFrame(() => {
      frame = null
      const point = new DOMPoint(last.clientX, last.clientY).matrixTransform(this.parent.node().getScreenCTM().inverse())
      this.showRuler(last, [ point.x, point.y ])
    })
  }
  const leave = () => {
    cancelAnimationFrame(frame)
    frame = null
    this.hideRuler()
  }
  this.backdrop.on("mousemove mouseover", move).on("mouseout", leave)
}

// Byte axes tick on round numbers of the unit they're written in, 2, 4, 6 TiB rather than 1.82,
// 3.64, 5.46 TiB. The ticks follow the scale Carbon picks, which leaves out trackers hidden in the legend.
const getScaleDomain = CartesianScales.prototype.getScaleDomain
CartesianScales.prototype.getScaleDomain = function (position) {
  const domain = getScaleDomain.call(this, position)
  const axis = this.model.getOptions().axes[position]
  const [ low, high ] = domain
  if (!axis?.byteBase || domain.length !== 2 || low === high) return domain
  const unit = axis.byteBase ** Math.max(0, Math.floor(Math.log(Math.max(-low, high)) / Math.log(axis.byteBase)))
  const rough = (high - low) / unit / 6
  const power = 10 ** Math.floor(Math.log10(rough))
  const step = Math.max(1, [ 1, 2, 2.5, 5, 10 ].find((m) => m * power >= rough) * power * unit)
  const first = Math.floor(low / step), last = Math.ceil(high / step)
  axis.ticks.values = Array.from({ length: last - first + 1 }, (_, i) => (first + i) * step)
  return [ first * step, last * step ]
}

// Intl formatters are slow to build, and tooltips format on every new point.
const DAY = new Intl.DateTimeFormat("en", { weekday: "short", month: "short", day: "numeric" })
const SHORT_DAY = new Intl.DateTimeFormat("en", { month: "short", day: "numeric" })
const TIME = new Intl.DateTimeFormat("en-GB", { hour: "2-digit", minute: "2-digit" })
const WHOLE = new Intl.NumberFormat("en")
const COMPACT = new Intl.NumberFormat("en", { notation: "compact", maximumSignificantDigits: 3 })

const PALETTE = [ "--accent", "#d08c4a", "#8f7fc4", "#3f9c9a", "#b8a046", "#7890a8" ]
const SAMPLE = " (sample)"
const SAMPLE_STEPS = 60

// Static chart: the server embeds the points as JSON, the controller renders once.
// Types: line, area, bar (over time); column (one bar per label); donut; heatmap.
// Units: "bytes" | "ratio" | "count".
// Step: a bar chart's interval in seconds, so each bar is as wide as the time it covers. Carbon would
// size bars by how many there are, which makes a few hours of data into a few fat bars.
// Mirror: a group drawn below zero, so upload and download bars don't cover each other.
// Sample: { from, since, shape } draws grey placeholder history from the start of the range to the
// first real point, when tracking began inside the range.
// Outages: [{ name, what, from, to }] shaded behind charts over time; to is null while it goes on.
export default class extends Controller {
  static targets = [ "canvas", "table", "outageKey" ]
  static values = { points: Array, labels: Object, colors: Object, unit: String, type: { type: String, default: "line" }, filled: Boolean, dots: Boolean, binary: { type: Boolean, default: true }, height: { type: String, default: "260px" }, sample: Object, step: Number, mirror: String, title: String, outages: Array }

  connect() {
    this.#render()
  }

  disconnect() {
    this.chart?.destroy()
    this.layer?.remove()
    this.chart = this.layer = null
  }

  // A page refresh morphs the page into the server's HTML, where the canvas is empty. Keep the drawn
  // chart, and redraw once the new values are in (morphed). A canvas that is going away still goes.
  keepCanvas(event) {
    if (this.hasCanvasTarget && event.target === this.canvasTarget && event.detail.newElement) event.preventDefault()
  }

  // The table toggle and the outage key are the chart's to show or hide.
  keepTableToggle(event) {
    const own = (this.hasTableTarget && event.target === this.tableTarget) || (this.hasOutageKeyTarget && event.target === this.outageKeyTarget)
    if (own && event.detail.attributeName === "hidden") event.preventDefault()
  }

  morphed(event) {
    if (event.target === this.element && this.#key() !== this.renderedKey) this.#render()
  }

  // Draws into a new layer over the old chart and swaps when it's done, so a redraw never flashes empty.
  #render() {
    this.renderedKey = this.#key()
    const old = this.chart
    const oldLayer = this.layer
    this.chart = this.layer = null
    if ((this.pointsValue.length === 0 && !this.sampleValue.shape) || !this.hasCanvasTarget) {
      old?.destroy()
      oldLayer?.remove()
      return
    }
    const layer = document.createElement("div")
    const mount = document.createElement("div")
    layer.append(mount)
    this.samples = this.#samples()
    if (this.samples.length) {
      layer.append(this.#sampleMark())
      layer.dataset.sampleGroups = new Set(this.samples.map((p) => p.group)).size
    }
    if (old) layer.style.cssText = "position: absolute; inset: 0"
    this.canvasTarget.append(layer)
    const [ Chart, options ] = this.#build()
    this.chart = new Chart(mount, {
      data: [ ...this.#data(), ...this.samples ].map((p) => (this.#mirrored(p.group) ? { ...p, value: -p.value } : p)),
      options: {
        height: this.heightValue,
        theme: getComputedStyle(document.documentElement).colorScheme === "dark" ? "g100" : "white",
        animations: false,
        toolbar: { enabled: false },
        ...options,
        // Carbon cuts tooltip text past 16 characters, which would cut long tracker names.
        tooltip: { ...options.tooltip, truncation: { type: "none" } }
      }
    })
    this.layer = layer
    const chart = this.chart
    chart.services.events.addEventListener("render-finished", () => {
      this.#shadeOutages(chart, mount)
      this.#placeSampleMark(chart, mount)
    })
    if (!old) return
    let swapped = false
    const swap = () => {
      if (swapped) return
      swapped = true
      old.destroy()
      oldLayer.remove()
      layer.style.cssText = ""
    }
    this.chart.services.events.addEventListener("render-finished", swap, { once: true })
    setTimeout(swap, 1000)
  }

  // Everything the server sends that changes the drawing.
  #key() {
    return [ "points", "labels", "colors", "unit", "type", "filled", "dots", "binary", "height", "sample", "step", "mirror", "title", "outages" ].map((name) => this.element.getAttribute(`data-chart-${name}-value`)).join("|")
  }

  toggleTable() {
    this.tableTarget.hidden = !this.tableTarget.hidden
    this.canvasTarget.hidden = !this.tableTarget.hidden
  }

  #data() {
    if (this.pointsValue[0]?.date === undefined) return this.pointsValue
    return this.pointsValue.map((p) => ({ ...p, date: new Date(p.date) }))
  }

  #build() {
    const groups = [ ...new Set(this.pointsValue.map((p) => p.group)) ]
    const style = getComputedStyle(document.documentElement)
    const palette = PALETTE.map((c) => (c.startsWith("--") ? style.getPropertyValue(c).trim() : c))
    const grey = style.getPropertyValue("--line-strong").trim()
    const samples = [ ...new Set(this.samples.map((p) => p.group)) ]
    // Groups a tracker names carry its own color; the rest fall back to the palette.
    const custom = this.colorsValue || {}
    const colors = { scale: Object.fromEntries([ ...groups.map((g, i) => [ g, custom[g] || palette[i % palette.length] ]), ...samples.map((g) => [ g, grey ]) ]) }
    // Tooltips pass every cell through here, labels and tracker names too, so only numbers are formatted.
    const byteBase = this.unitValue === "bytes" ? (this.binaryValue ? 1024 : 1000) : undefined
    const grid = { x: { enabled: false }, ...(byteBase && { y: { alignWithAxisTicks: true } }) }
    const tooltip = { valueFormatter: (v) => (v instanceof Date ? this.#date(v) : typeof v === "number" ? this.#format(this.mirrorValue ? Math.abs(v) : v) : v) }

    switch (this.typeValue) {
      case "heatmap":
        return [ HeatmapChart, {
          axes: {
            // Titles name the axes in the tooltip; the CSS hides them on the chart itself.
            bottom: { mapsTo: "x", scaleType: "labels", domain: this.labelsValue.x, title: this.labelsValue.x_title, ticks: { values: this.#sparseLabels(), rotation: "never" } },
            // Carbon draws the first label at the bottom; we want Monday on top.
            left: { mapsTo: "y", scaleType: "labels", domain: [ ...this.labelsValue.y ].reverse(), title: this.labelsValue.y_title }
          },
          // Carbon splits 0..max into equal color bands, so one huge day (a catch-up after a gap) put
          // nearly every other day in the lightest band. The scale tops out at a busy day instead;
          // anything above it takes the darkest color.
          heatmap: { colorLegend: { title: "Uploaded" }, divider: { state: "on" }, colorDomain: { min: 0, max: this.#heatmapMax() } },
          locale: { number: (v) => this.#format(v, true), translations: { total: "Uploaded" } },
          color: { gradient: { colors: this.#gradient() } },
          tooltip
        } ]
      case "column":
        return [ SimpleBarChart, {
          legend: { enabled: false },
          color: { scale: Object.fromEntries(groups.map((g) => [ g, palette[0] ])) },
          grid,
          axes: {
            // Titles name the axes in the tooltip, where the x axis already names the bar.
            bottom: { mapsTo: "group", scaleType: "labels", title: this.labelsValue.x_title },
            left: { mapsTo: "value", title: this.labelsValue.y_title, byteBase, ticks: { formatter: (v) => this.#format(v, true) } }
          },
          locale: { translations: { group: false } },
          tooltip: { ...tooltip, groupLabel: false }
        } ]
      case "donut":
        return [ DonutChart, {
          color: colors,
          legend: { alignment: "center" },
          donut: { alignment: "center", center: { label: "Uploaded", numberFormatter: (v) => this.#format(v) } },
          tooltip
        } ]
      default: {
        const group = groups.length + samples.length > 1 && (Object.keys(custom).length ? "Tracker" : "Group")
        const type = this.typeValue === "line" && this.filledValue && groups.length === 1 && !this.samples.length ? AreaChart : this.typeValue === "bar" ? SimpleBarChart : LineChart
        return [ type, {
          legend: { enabled: groups.length > 1, alignment: "left" },
          color: colors,
          // Stats only change when a poll comes in, so the value holds until the next one.
          curve: "curveStepAfter",
          hoverDots: this.typeValue !== "bar",
          // A lone real point has no line to draw, so it gets a dot. Placeholder lines never do.
          points: { enabled: this.dotsValue || this.#lonePoint(), filled: this.samples.length > 0 || undefined, radius: 2 },
          ...(this.stepValue && { bars: { width: this.#barWidth(), maxWidth: 16 } }),
          ...(this.typeValue !== "bar" && {
            getStrokeColor: (group, label, datum) => (this.#placeholderDot(group, datum) ? "transparent" : colors.scale[group]),
            getFillColor: (group, label, datum) => (this.#placeholderDot(group, datum) ? "transparent" : colors.scale[group])
          }),
          grid,
          // Carbon rounds the time axis out to whole ticks by default, which leaves empty days on both
          // sides. The axis spans the data, so the newest point is at the right edge.
          timeScale: { addSpaceOnEdges: 0 },
          axes: {
            // The title names the axis in the tooltip; the CSS hides it on the chart itself.
            bottom: { mapsTo: "date", scaleType: "time", title: "Time", domain: this.#barDomain(), thresholds: this.#trackingStart(), ticks: { number: this.#tickCount(), formatter: (d) => this.#tick(d) } },
            // Placeholder bars without any real ones have no scale worth labelling.
            left: { mapsTo: "value", title: this.titleValue, includeZero: this.unitValue !== "ratio", byteBase, ticks: { formatter: (v) => (this.#scaleless() || this.#fractionalCount(v) ? "" : this.#format(this.mirrorValue ? Math.abs(v) : v, true)) } }
          },
          // A lone group is the chart's title already. Totals would add up ratios, or subtract the mirrored
          // download from the upload.
          locale: { translations: { group } },
          tooltip: { ...tooltip, groupLabel: group, showTotal: false },
          ...(this.outagesValue.length && { outageItems: (from, to) => this.#outageItems(from, to) })
        } ]
      }
    }
  }

  // Placeholder points from the start of the range to the first real point, per group. A line's last
  // placeholder sits on its first real point so the two join. Seeded by the tracking start, so the
  // shape stays the same across reloads.
  #samples() {
    const { from, since, shape } = this.sampleValue
    if (!shape) return []
    const real = this.#data()
    const start = new Date(from).getTime()
    const end = real.length ? Math.min(...real.map((p) => p.date.getTime())) : new Date(since).getTime()
    const groups = real.length ? [ ...new Set(real.map((p) => p.group)) ] : [ "Placeholder" ]
    this.sampleEnd = new Date(end)
    // Placeholder bars come one per interval, like the real ones.
    const steps = this.stepValue ? Math.min(500, Math.max(1, Math.round((end - start) / (this.stepValue * 1000)))) : SAMPLE_STEPS
    return groups.flatMap((group) => {
      const values = real.filter((p) => p.group === group).map((p) => p.value)
      const walk = this.#walk(shape, values, this.#random(`${since}|${group}`), steps)
      return walk.map((value, i) => ({
        group: group + SAMPLE,
        date: new Date(start + ((end - start) * i) / steps),
        value: this.unitValue === "count" ? Math.round(value) : value
      }))
    })
  }

  // Works backwards from the first real value: totals only shrink into the past, levels wander with
  // a gentle upward trend, intervals scatter around the real average.
  #walk(shape, values, random, steps) {
    if (shape === "interval") {
      const typical = values.length ? values.reduce((a, b) => a + b, 0) / values.length : 0
      const base = typical > 0 ? typical : 1
      return Array.from({ length: steps }, () => (random() < 0.1 ? 0 : base * Math.exp((random() - 0.5) * 1.2)))
    }
    const anchor = values[0] ?? 0
    const scale = Math.abs(anchor) || 1
    const walk = [ anchor ]
    let value = anchor
    for (let i = 0; i < steps; i++) {
      value = shape === "total"
        ? value - (random() < 0.3 ? 0 : random() * scale * 0.008)
        : value - scale * 0.003 + (random() - 0.5) * scale * 0.035
      if (anchor >= 0) value = Math.max(0, value)
      walk.unshift(value)
    }
    return walk
  }

  // mulberry32, seeded from a string.
  #random(seed) {
    let a = [ ...seed ].reduce((h, c) => Math.imul(h ^ c.charCodeAt(0), 2654435761), 1779033703) >>> 0
    return () => {
      a = (a + 0x6d2b79f5) | 0
      let t = Math.imul(a ^ (a >>> 15), 1 | a)
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296
    }
  }

  #mirrored(group) {
    return this.mirrorValue && (group === this.mirrorValue || group === this.mirrorValue + SAMPLE)
  }

  #lonePoint() {
    const counts = {}
    this.pointsValue.forEach((p) => { counts[p.group] = (counts[p.group] || 0) + 1 })
    return Object.values(counts).includes(1)
  }

  // Carbon asks for about seven time ticks however narrow the chart is, and writes the first one in
  // full ("Oct 24, 10:45 AM"), so labels ran into each other. One tick per 80px, and short labels.
  #tickCount() {
    return Math.max(2, Math.floor((this.canvasTarget.clientWidth - 70) / 80))
  }

  // A year on Jan 1, a date at midnight, otherwise the time, in 24 hours like the rest of Sherlock.
  #tick(date) {
    // Daily data has nothing to say about hours, so those ticks stay blank.
    if (this.stepValue >= 86400 && (date.getHours() || date.getMinutes())) return ""
    if (date.getHours() || date.getMinutes()) return TIME.format(date)
    if (date.getMonth() === 0 && date.getDate() === 1) return String(date.getFullYear())
    return SHORT_DAY.format(date)
  }

  // A whole date for tooltips: "Sat, Oct 25, 02:00".
  #date(date) {
    return `${DAY.format(date)}, ${TIME.format(date)}`
  }

  // Bars fill most of their interval across the plot, which is the canvas less the value axis.
  // Bars are centred on their time, and the axis ends at the first and last one, so they'd stick half
  // out of the chart. Half a step more on each side keeps them inside. Lines keep the plain data span.
  #barDomain() {
    if (this.typeValue !== "bar" || !this.stepValue) return undefined
    const times = [ ...this.#data(), ...this.samples ].map((p) => p.date.getTime())
    const half = (this.stepValue * 1000) / 2
    return [ new Date(Math.min(...times) - half), new Date(Math.max(...times) + half) ]
  }

  #barWidth() {
    const times = [ ...this.#data(), ...this.samples ].map((p) => p.date.getTime())
    const step = this.stepValue * 1000
    const span = Math.max(...times) - Math.min(...times) + step
    return Math.min(16, Math.max(1, ((this.canvasTarget.clientWidth - 70) * step * 0.7) / span))
  }

  // Lines pass all their points to the color callbacks, dots pass one.
  #placeholderDot(group, datum) {
    return group.endsWith(SAMPLE) && datum && !Array.isArray(datum)
  }

  #scaleless() {
    return this.samples.length > 0 && this.sampleValue.shape === "interval" && !this.pointsValue.some((p) => p.value > 0)
  }

  #trackingStart() {
    if (!this.samples.length) return []
    return [ { value: this.sampleEnd, label: "Tracking since", valueFormatter: (d) => this.#date(new Date(d)), fillColor: getComputedStyle(document.documentElement).getPropertyValue("--muted").trim() } ]
  }

  // On charts with a line per tracker, only the outages of trackers with a line that isn't hidden in the
  // legend. Charts of one tracker show all of its outages.
  #outages(chart = this.chart) {
    const outages = this.outagesValue.map((o) => ({ ...o, from: new Date(o.from), to: o.to ? new Date(o.to) : null }))
    if (!Object.keys(this.colorsValue || {}).length || !chart) return outages
    const active = chart.model.getActiveDataGroupNames()
    return outages.filter((o) => active.includes(o.name))
  }

  // Shades each outage across the plot, behind the lines and bars, after every draw: Carbon redraws on
  // resize and legend clicks. Short outages stay 2px wide, so a 20-minute one still shows on a year.
  #shadeOutages(chart, mount) {
    const backdrop = mount.querySelector("svg.chart-grid-backdrop")
    let shaded = 0
    if (backdrop && this.outagesValue.length) {
      const scale = chart.services.cartesianScales.getMainXScale()
      const [ left, right ] = scale.range()
      const now = new Date()
      let layer = backdrop.parentNode.querySelector(":scope > g.chart-outages")
      if (!layer) {
        layer = document.createElementNS("http://www.w3.org/2000/svg", "g")
        layer.setAttribute("class", "chart-outages")
        layer.setAttribute("aria-hidden", "true")
      }
      backdrop.after(layer)
      layer.replaceChildren()
      for (const outage of this.#outages(chart)) {
        const start = Math.max(left, scale(outage.from))
        const end = Math.min(right, scale(outage.to || now))
        if (end < left || start > right || end < start) continue
        const rect = document.createElementNS("http://www.w3.org/2000/svg", "rect")
        const width = Math.max(2, end - start)
        rect.setAttribute("x", Math.min(start, right - width))
        rect.setAttribute("y", backdrop.getAttribute("y"))
        rect.setAttribute("width", width)
        rect.setAttribute("height", backdrop.getAttribute("height"))
        layer.append(rect)
        shaded++
      }
    }
    if (this.hasOutageKeyTarget) this.outageKeyTarget.hidden = shaded === 0
  }

  // Tooltip rows for the outages between two times: "Redacted  Tracker down for 2h 30m".
  #outageItems(from, to) {
    const color = getComputedStyle(document.documentElement).getPropertyValue("--down").trim()
    return this.#outages().filter((o) => o.from <= to && (!o.to || o.to >= from)).map((o) => ({
      label: o.name,
      value: o.to ? `${o.what} down for ${this.#duration(o.to - o.from)}` : `${o.what} down since ${this.#date(o.from)}`,
      color
    }))
  }

  // 45m, 2h 30m, 3d 4h.
  #duration(ms) {
    const minutes = Math.max(1, Math.round(ms / 60000))
    if (minutes < 60) return `${minutes}m`
    const hours = Math.floor(minutes / 60)
    if (hours < 24) return minutes % 60 ? `${hours}h ${minutes % 60}m` : `${hours}h`
    return hours % 24 ? `${Math.floor(hours / 24)}d ${hours % 24}h` : `${Math.floor(hours / 24)}d`
  }

  // A faint "Sample" across the placeholder part of the chart, placed by #placeSampleMark.
  #sampleMark() {
    const mark = document.createElement("span")
    mark.className = "chart-sample-mark"
    mark.setAttribute("aria-hidden", "true")
    mark.append(Object.assign(document.createElement("span"), { textContent: "Sample" }))
    return mark
  }

  // Covers the plot from its left edge to where tracking began, after every draw like the outages,
  // since Carbon redraws on resize. The CSS hides the word when that part is too narrow for it.
  #placeSampleMark(chart, mount) {
    const mark = mount.parentNode.querySelector(":scope > .chart-sample-mark")
    const backdrop = mount.querySelector("svg.chart-grid-backdrop")
    if (!mark || !backdrop) return
    const scale = chart.services.cartesianScales.getMainXScale()
    const [ left, right ] = scale.range()
    const end = Math.min(right, Math.max(left, scale(this.sampleEnd)))
    const top = Number(backdrop.getAttribute("y"))
    const height = Number(backdrop.getAttribute("height"))
    const toScreen = backdrop.parentNode.getScreenCTM()
    const origin = this.canvasTarget.getBoundingClientRect()
    Object.assign(mark.style, {
      left: `${toScreen.e + toScreen.a * left - origin.left}px`,
      top: `${toScreen.f + toScreen.d * top - origin.top}px`,
      width: `${toScreen.a * (end - left)}px`,
      height: `${toScreen.d * height}px`
    })
  }

  // Five steps from --accent-soft to --accent, so heatmaps follow the theme.
  // The 90th percentile of the days with upload, or the largest day when there are only a few.
  #heatmapMax() {
    const values = this.pointsValue.map((p) => p.value).filter((v) => v > 0).sort((a, b) => a - b)
    if (values.length < 10) return values.at(-1) || 1
    return values[Math.floor(values.length * 0.9) - 1]
  }

  #gradient() {
    const style = getComputedStyle(document.documentElement)
    const from = this.#rgb(style.getPropertyValue("--accent-soft"))
    const to = this.#rgb(style.getPropertyValue("--accent"))
    return [ 0, 0.125, 0.25, 0.375, 0.5, 0.625, 0.75, 0.875, 1 ].map((t) => "#" + from.map((c, i) => Math.round(c + (to[i] - c) * t).toString(16).padStart(2, "0")).join(""))
  }

  #rgb(hex) {
    const h = hex.trim().replace("#", "")
    return [ 0, 2, 4 ].map((i) => parseInt(h.slice(i, i + 2), 16))
  }

  // Long label axes (24 hours, 26 weeks) would overlap, so only every few labels are drawn.
  // Carbon ignores tick formatters on label axes, so pass the labels to draw as tick values.
  #sparseLabels() {
    const labels = this.labelsValue.x || []
    const step = Math.ceil(labels.length / Math.min(12, this.#tickCount()))
    return labels.filter((_, i) => i % step === 0)
  }

  // Small counts get ticks like 0.5, which would round to the label of the tick beside them.
  #fractionalCount(value) {
    return this.unitValue === "count" && !Number.isInteger(value)
  }

  // Sizes keep three digits: 8.33 TiB, 24.9 GiB, 512 GiB. Axes drop a ratio's trailing zeros (160)
  // and write large counts short (1.2M).
  #format(value, axis = false) {
    if (value === null || value === undefined) return "—"
    if (this.unitValue === "ratio") return axis ? String(Number(value.toFixed(2))) : Number(value).toFixed(2)
    // Bonus points come with cents; whole points read better, as in the table.
    if (this.unitValue === "count") return (axis && Math.abs(value) >= 10000 ? COMPACT : WHOLE).format(Math.round(value))
    const base = this.binaryValue ? 1024 : 1000
    const units = this.binaryValue ? [ "B", "KiB", "MiB", "GiB", "TiB", "PiB" ] : [ "B", "KB", "MB", "GB", "TB", "PB" ]
    let size = Math.abs(value), i = 0
    while (size >= base && i < units.length - 1) { size /= base; i++ }
    const digits = i === 0 || size >= 100 ? 0 : size >= 10 ? 1 : 2
    return `${value < 0 ? "−" : ""}${Number(size.toFixed(digits))} ${units[i]}`
  }
}
