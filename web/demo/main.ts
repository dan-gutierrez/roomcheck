// The demo page: a room drawn from above with draggable 5.1 speakers and a
// phone. The recording a phone at that spot would make is synthesised and
// analysed in a worker as soon as the room changes, and the result is drawn
// in the plan. A second tab plays the sweeps and records them with the
// microphone. No network requests; everything stays here.

import {
  FIVE_ONE,
  PHONE_MOVED_THRESHOLD_CM,
  analyze,
  analysisFor,
  createSequence,
  distancesM,
  renderChannels,
  type AnalysisResult,
  type Speaker,
} from '../src/index'
import { FIVE_ONE_SPEAKERS, ROOM, defaultRoom, synthesize, type RoomState, type Vec } from './room'
import { clampRoom, measure, placeLabels, toPx, type Geometry, type LabelText } from './labels'
import type { WorkRequest, WorkResponse } from './worker'
import { sweepStep } from './anim'

const SVG_NS = 'http://www.w3.org/2000/svg'
const SPEAKER_CLASS: Record<Speaker, string> = {
  L: 'c-L',
  C: 'c-C',
  R: 'c-R',
  LFE: 'c-LFE',
  Ls: 'c-Ls',
  Rs: 'c-Rs',
  Rls: 'c-Rls',
  Rrs: 'c-Rrs',
}

let room: RoomState = defaultRoom()
let geometry: Geometry | null = null
let last: WorkResponse | null = null
let dragging: { key: Speaker | 'phone'; pointerId: number; moved: boolean } | null = null
let pulseToken = 0

const plan = document.getElementById('plan') as unknown as SVGSVGElement
const wrap = plan.parentElement as HTMLDivElement
const resultsBody = document.getElementById('results-body') as HTMLTableSectionElement
const statusEl = document.getElementById('status') as HTMLParagraphElement
const summaryEl = document.getElementById('summary') as HTMLParagraphElement
const resetButton = document.getElementById('reset') as HTMLButtonElement

let ringsLayer: SVGGElement
let labelsLayer: SVGGElement
let pulseLayer: SVGGElement
const nodeGroups = new Map<Speaker | 'phone', SVGGElement>()

const tableCells = new Map<Speaker, { on: HTMLInputElement; found: HTMLTableCellElement; trueM: HTMLTableCellElement; error: HTMLTableCellElement; level: HTMLTableCellElement }>()

function el<K extends keyof SVGElementTagNameMap>(name: K, attrs: Record<string, string | number> = {}): SVGElementTagNameMap[K] {
  const node = document.createElementNS(SVG_NS, name)
  for (const [k, v] of Object.entries(attrs)) node.setAttribute(k, String(v))
  return node
}

function reducedMotion(): boolean {
  return window.matchMedia('(prefers-reduced-motion: reduce)').matches
}

// MARK: Plan drawing

function roomPx(p: Vec): Vec {
  const g = geometry as Geometry
  return toPx(g, p)
}

function clampToRoom(p: Vec): Vec {
  return clampRoom(p)
}

function buildPlan(): void {
  geometry = measure(wrap.clientWidth || 320)
  const g = geometry
  plan.setAttribute('viewBox', `0 0 ${g.width} ${g.height}`)
  plan.setAttribute('preserveAspectRatio', 'xMidYMid meet')
  plan.replaceChildren()
  nodeGroups.clear()

  const rw = ROOM.width * g.pxPerM
  const rh = ROOM.depth * g.pxPerM

  const defs = el('defs')
  const clip = el('clipPath', { id: 'room-clip' })
  clip.appendChild(el('rect', { x: g.left, y: g.top, width: rw, height: rh, rx: 4 }))
  defs.appendChild(clip)
  plan.appendChild(defs)

  // Floor and walls.
  plan.appendChild(el('rect', { class: 'floor', x: g.left, y: g.top, width: rw, height: rh, rx: 4 }))
  const grid = el('g', { class: 'plan-grid' })
  for (let x = 1; x < ROOM.width; x++) {
    grid.appendChild(el('line', { x1: g.left + x * g.pxPerM, y1: g.top, x2: g.left + x * g.pxPerM, y2: g.top + rh }))
  }
  for (let y = 1; y < ROOM.depth; y++) {
    grid.appendChild(el('line', { x1: g.left, y1: g.top + y * g.pxPerM, x2: g.left + rw, y2: g.top + y * g.pxPerM }))
  }
  plan.appendChild(grid)
  plan.appendChild(el('rect', { class: 'plan-wall', x: g.left, y: g.top, width: rw, height: rh, rx: 4 }))

  // Furniture: a rug, a sofa along the back wall, a TV on the front wall.
  const rug = { x: g.left + 1.1 * g.pxPerM, y: g.top + 1.7 * g.pxPerM, w: 2.8 * g.pxPerM, h: 1.6 * g.pxPerM }
  plan.appendChild(el('rect', { class: 'rug', x: rug.x, y: rug.y, width: rug.w, height: rug.h, rx: 6 }))

  const sofaX = g.left + 1.55 * g.pxPerM
  const sofaW = 1.9 * g.pxPerM
  const sofaY = g.top + 3.28 * g.pxPerM
  const sofaH = 0.78 * g.pxPerM
  const sofa = el('g', { class: 'sofa' })
  sofa.appendChild(el('rect', { class: 'sofa-back', x: sofaX, y: sofaY, width: sofaW, height: sofaH * 0.34, rx: 6 }))
  sofa.appendChild(el('rect', { class: 'sofa-seat', x: sofaX, y: sofaY + sofaH * 0.28, width: sofaW, height: sofaH * 0.72, rx: 7 }))
  sofa.appendChild(el('line', { x1: sofaX + sofaW / 2, y1: sofaY + sofaH * 0.3, x2: sofaX + sofaW / 2, y2: sofaY + sofaH }))
  sofa.appendChild(el('rect', { class: 'sofa-arm', x: sofaX - 4, y: sofaY + 4, width: 12, height: sofaH - 4, rx: 5 }))
  sofa.appendChild(el('rect', { class: 'sofa-arm', x: sofaX + sofaW - 8, y: sofaY + 4, width: 12, height: sofaH - 4, rx: 5 }))
  plan.appendChild(sofa)

  const tvW = 1.35 * g.pxPerM
  const tvH = 8
  const tvX = g.left + (ROOM.width * g.pxPerM - tvW) / 2
  const tvY = g.top + 3
  const tv = el('g', { class: 'tv' })
  tv.appendChild(el('rect', { x: tvX - 6, y: tvY - 2, width: tvW + 12, height: tvH + 4, rx: 3 }))
  tv.appendChild(el('rect', { class: 'tv-screen', x: tvX, y: tvY, width: tvW, height: tvH, rx: 1 }))
  plan.appendChild(tv)

  ringsLayer = el('g', { class: 'rings', 'clip-path': 'url(#room-clip)' })
  plan.appendChild(ringsLayer)

  for (const s of FIVE_ONE_SPEAKERS) addSpeakerNode(s)

  const phoneGroup = el('g', { class: 'node phone', id: 'phone-node', role: 'slider', tabindex: 0 })
  phoneGroup.setAttribute('aria-label', 'Phone position. Use the arrow keys to move it.')
  phoneGroup.appendChild(el('rect', { class: 'hit', x: -g.hit / 2, y: -g.hit / 2, width: g.hit, height: g.hit }))
  phoneGroup.appendChild(el('rect', { class: 'focus-ring', x: -g.cab * 0.36 - 5, y: -g.cab * 0.56 - 5, width: g.cab * 0.72 + 10, height: g.cab * 1.12 + 10, rx: 8 }))
  phoneGroup.appendChild(el('rect', { class: 'phone-body', x: -g.cab * 0.32, y: -g.cab * 0.5, width: g.cab * 0.64, height: g.cab, rx: 6 }))
  phoneGroup.appendChild(el('rect', { class: 'phone-screen', x: -g.cab * 0.25, y: -g.cab * 0.42, width: g.cab * 0.5, height: g.cab * 0.72, rx: 2 }))
  phoneGroup.appendChild(el('circle', { class: 'phone-dot', cx: 0, cy: g.cab * 0.42, r: Math.max(1.6, g.cab * 0.045) }))
  plan.appendChild(phoneGroup)
  nodeGroups.set('phone', phoneGroup)
  attachDrag(phoneGroup, 'phone')
  positionNode('phone')

  labelsLayer = el('g', { class: 'labels' })
  plan.appendChild(labelsLayer)
  pulseLayer = el('g', { class: 'pulse-layer' })
  plan.appendChild(pulseLayer)

  drawOverlay()
}

function addSpeakerNode(s: Speaker): void {
  const g = geometry as Geometry
  const off = !Number.isFinite(room.trims[s])
  const node = el('g', { class: `node sp ${SPEAKER_CLASS[s]}`, id: `node-${s}`, role: 'button', tabindex: 0 })
  node.setAttribute('data-speaker', s)
  node.setAttribute('aria-pressed', String(!off))
  node.appendChild(el('rect', { class: 'hit', x: -g.hit / 2, y: -g.hit / 2, width: g.hit, height: g.hit }))
  node.appendChild(el('rect', { class: 'focus-ring', x: -g.cab / 2 - 5, y: -g.cab * 0.42 - 5, width: g.cab + 10, height: g.cab * 0.84 + 10, rx: 8 }))
  node.appendChild(el('rect', { class: 'cabinet', x: -g.cab / 2, y: -g.cab * 0.42, width: g.cab, height: g.cab * 0.84, rx: 4 }))
  if (s === 'LFE') {
    node.appendChild(el('circle', { class: 'cone', cx: 0, cy: 0, r: g.cab * 0.32 }))
    node.appendChild(el('circle', { class: 'cone-inner', cx: 0, cy: 0, r: g.cab * 0.12 }))
  } else {
    node.appendChild(el('circle', { class: 'cone', cx: 0, cy: g.cab * 0.06, r: g.cab * 0.24 }))
    node.appendChild(el('circle', { class: 'cone-inner', cx: 0, cy: g.cab * 0.06, r: g.cab * 0.09 }))
    node.appendChild(el('circle', { class: 'tweeter', cx: 0, cy: -g.cab * 0.26, r: g.cab * 0.08 }))
  }
  node.appendChild(el('line', { class: 'unplug-slash', x1: -g.cab * 0.55, y1: -g.cab * 0.55, x2: g.cab * 0.55, y2: g.cab * 0.55 }))
  plan.appendChild(node)
  nodeGroups.set(s, node)
  attachDrag(node, s)
  positionNode(s)
}

function positionNode(key: Speaker | 'phone'): void {
  const node = nodeGroups.get(key)
  if (!node) return
  const p = roomPx(key === 'phone' ? room.phone : room.positions[key])
  node.setAttribute('transform', `translate(${p.x.toFixed(1)} ${p.y.toFixed(1)})`)
  if (key !== 'phone') {
    const s = key as Speaker
    const off = !Number.isFinite(room.trims[s])
    node.classList.toggle('off', off)
    node.setAttribute('aria-pressed', String(!off))
    const cell = tableCells.get(s)
    if (cell) cell.on.checked = !off
  } else {
    node.setAttribute('aria-valuetext', `${room.phone.x.toFixed(2)} metres across, ${room.phone.y.toFixed(2)} metres back`)
  }
}

function clientToRoom(ev: PointerEvent): Vec | null {
  const g = geometry
  const ctm = plan.getScreenCTM()
  if (!g || !ctm) return null
  const pt = plan.createSVGPoint()
  pt.x = ev.clientX
  pt.y = ev.clientY
  const svg = pt.matrixTransform(ctm.inverse())
  return { x: (svg.x - g.left) / g.pxPerM, y: (svg.y - g.top) / g.pxPerM }
}

function attachDrag(node: SVGGElement, key: Speaker | 'phone'): void {
  node.addEventListener('pointerdown', (ev) => {
    if (ev.button !== 0 && ev.pointerType === 'mouse') return
    ev.preventDefault()
    node.setPointerCapture(ev.pointerId)
    dragging = { key, pointerId: ev.pointerId, moved: false }
    node.focus({ preventScroll: true })
  })
  node.addEventListener('pointermove', (ev) => {
    if (!dragging || dragging.key !== key || dragging.pointerId !== ev.pointerId) return
    const p = clientToRoom(ev)
    if (!p) return
    const clamped = clampToRoom(p)
    const cur = key === 'phone' ? room.phone : room.positions[key]
    if (Math.hypot(clamped.x - cur.x, clamped.y - cur.y) * (geometry as Geometry).pxPerM > 3) dragging.moved = true
    setPosition(key, clamped, false)
  })
  const end = (ev: PointerEvent) => {
    if (!dragging || dragging.key !== key || dragging.pointerId !== ev.pointerId) return
    const moved = dragging.moved
    dragging = null
    if (!moved && key !== 'phone') toggleSpeaker(key as Speaker)
    else scheduleAnalysis(60)
  }
  node.addEventListener('pointerup', end)
  node.addEventListener('pointercancel', end)
  node.addEventListener('keydown', (ev) => {
    const step = ev.shiftKey ? 0.25 : 0.05
    let dx = 0
    let dy = 0
    if (ev.key === 'ArrowLeft') dx = -step
    else if (ev.key === 'ArrowRight') dx = step
    else if (ev.key === 'ArrowUp') dy = -step
    else if (ev.key === 'ArrowDown') dy = step
    else if (key !== 'phone' && (ev.key === 'Enter' || ev.key === ' ')) {
      ev.preventDefault()
      toggleSpeaker(key as Speaker)
      return
    } else return
    ev.preventDefault()
    const cur = key === 'phone' ? room.phone : room.positions[key]
    setPosition(key, clampToRoom({ x: cur.x + dx, y: cur.y + dy }), true)
  })
}

function setPosition(key: Speaker | 'phone', p: Vec, analyse: boolean): void {
  if (key === 'phone') room.phone = p
  else room.positions[key] = p
  positionNode(key)
  drawOverlay()
  if (analyse) scheduleAnalysis(180)
  else statusEl.textContent = 'Release to analyse the new position.'
}

function toggleSpeaker(s: Speaker): void {
  room.trims[s] = Number.isFinite(room.trims[s]) ? -Infinity : 0
  positionNode(s)
  drawOverlay()
  scheduleAnalysis(0)
}

// MARK: Result drawing

function speakerLabel(s: Speaker, result: WorkResponse | null): LabelText {
  if (!result) return { lines: [s, 'measuring...'], state: 'waiting' }
  const a = analysisFor(result.result, s)
  if (!a || a.missing) return { lines: [s, 'not heard'], state: 'missing' }
  const d = result.foundM[s]
  const truth = result.truthM[s]
  if (d === undefined || truth === undefined) return { lines: [s, 'heard'], state: 'ok' }
  const errCm = Math.round((d - truth) * 100)
  const sign = errCm > 0 ? '+' : errCm < 0 ? '-' : ''
  return { lines: [`${s} ${d.toFixed(2)} m`, `error ${sign}${Math.abs(errCm)} cm`], state: Math.abs(errCm) > 10 ? 'far' : 'ok' }
}

function drawOverlay(): void {
  const g = geometry
  if (!g) return
  ringsLayer.replaceChildren()
  labelsLayer.replaceChildren()

  const phone = roomPx(room.phone)
  // While a node is dragged the last result stays drawn, so the plan does not
  // blank out; the analysis runs as soon as the drag ends.
  const current = last
  if (current) {
    // One colour for every arc: where an arc crosses its speaker, the found
    // distance agrees with the true one. Only the part of the circle near the
    // speaker is drawn, about 40 degrees each side, so the plan stays calm.
    const ARC_HALF_RAD = (40 * Math.PI) / 180
    for (const s of FIVE_ONE_SPEAKERS) {
      const d = current.foundM[s]
      if (d === undefined || d <= 0) continue
      const a = analysisFor(current.result, s)
      if (!a || a.missing) continue
      const sp = roomPx(room.positions[s])
      const r = d * g.pxPerM
      const angle = Math.atan2(sp.y - phone.y, sp.x - phone.x)
      const at = (theta: number): Vec => ({ x: phone.x + r * Math.cos(theta), y: phone.y + r * Math.sin(theta) })
      const start = at(angle - ARC_HALF_RAD)
      const end = at(angle + ARC_HALF_RAD)
      const sweep = 1
      const path = `M ${start.x.toFixed(1)} ${start.y.toFixed(1)} A ${r.toFixed(1)} ${r.toFixed(1)} 0 0 ${sweep} ${end.x.toFixed(1)} ${end.y.toFixed(1)}`
      ringsLayer.appendChild(el('path', { class: 'ring', d: path }))
    }
  }

  const items: { key: string; anchor: Vec; text: LabelText; side: 'above' | 'below' }[] = [
    {
      key: 'phone',
      anchor: phone,
      text: { lines: [`${room.phone.x.toFixed(1)} m, ${room.phone.y.toFixed(1)} m`], state: 'ok' },
      side: 'above',
    },
  ]
  for (const s of FIVE_ONE_SPEAKERS) {
    const front = s === 'L' || s === 'C' || s === 'R'
    items.push({ key: s, anchor: roomPx(room.positions[s]), text: speakerLabel(s, current), side: front ? 'above' : 'below' })
  }
  for (const box of placeLabels(g, items)) addLabel(box.key, box.text, box.x, box.y, box.w, box.h)
}

function addLabel(key: string, label: LabelText, cx: number, cy: number, w: number, h: number): void {
  const g = geometry as Geometry
  const group = el('g', { class: `label ${label.state} ${key === 'phone' ? '' : SPEAKER_CLASS[key as Speaker]}` })
  group.setAttribute('data-for', key)
  group.appendChild(el('rect', { class: 'label-bg', x: cx - w / 2, y: cy - h / 2, width: w, height: h, rx: 7 }))
  label.lines.forEach((line, i) => {
    const t = el('text', {
      class: i === 0 ? 'line-1' : 'line-2',
      x: cx,
      y: cy + (i === 0 ? -g.font * 0.5 : g.font * 0.55),
      'font-size': i === 0 ? g.font : g.font - 1,
    })
    t.textContent = line
    group.appendChild(t)
  })
  labelsLayer.appendChild(group)
}

/** A short animation of each sweep going from its speaker to the phone. Skipped with reduced motion. */
function playSweeps(result: WorkResponse | null): void {
  const token = ++pulseToken
  pulseLayer.replaceChildren()
  if (!result || reducedMotion()) return
  const g = geometry as Geometry
  const phone = roomPx(room.phone)
  const resultFor = result.result
  const tour: { s: Speaker; from: Vec }[] = []
  for (const slot of resultFor.speakers) {
    if (slot.missing) continue
    const s = slot.speaker
    if (!FIVE_ONE_SPEAKERS.includes(s)) continue
    tour.push({ s, from: roomPx(room.positions[s]) })
  }
  if (tour.length === 0) return
  const line = el('line', { class: 'pulse-line' })
  const dot = el('circle', { class: 'pulse-dot', r: 5 })
  pulseLayer.appendChild(line)
  pulseLayer.appendChild(dot)
  const start = performance.now()

  const frame = (now: number) => {
    if (token !== pulseToken) return
    const step = sweepStep(now - start, tour.length)
    if (step.done) {
      line.setAttribute('opacity', '0')
      dot.setAttribute('opacity', '0')
      highlight(null)
      return
    }
    const leg = tour[step.index]
    const u = step.u
    const ease = u * u * (3 - 2 * u)
    const x = leg.from.x + (phone.x - leg.from.x) * ease
    const y = leg.from.y + (phone.y - leg.from.y) * ease
    line.setAttribute('x1', String(leg.from.x))
    line.setAttribute('y1', String(leg.from.y))
    line.setAttribute('x2', String(x))
    line.setAttribute('y2', String(y))
    line.setAttribute('opacity', String(0.55 * (1 - ease * 0.5)))
    line.setAttribute('class', `pulse-line ${SPEAKER_CLASS[leg.s]}`)
    dot.setAttribute('cx', String(x))
    dot.setAttribute('cy', String(y))
    dot.setAttribute('opacity', String(1 - ease * 0.3))
    dot.setAttribute('class', `pulse-dot ${SPEAKER_CLASS[leg.s]}`)
    highlight(leg.s)
    window.requestAnimationFrame(frame)
  }
  window.requestAnimationFrame(frame)
}

function highlight(s: Speaker | null): void {
  for (const node of labelsLayer.querySelectorAll('.label')) {
    node.classList.toggle('active', s !== null && node.getAttribute('data-for') === s)
  }
}

// MARK: Analysis in a worker

let worker: Worker | null = null
let workerFailed = false
let nextRequest = 1
let inFlight = false
let queued: RoomState | null = null
let queueTimer = 0

function ensureWorker(): void {
  if (worker || workerFailed) return
  try {
    worker = new Worker(new URL('./worker.ts', import.meta.url), { type: 'module' })
    worker.onmessage = (ev: MessageEvent<WorkResponse>) => {
      const resp = ev.data
      inFlight = false
      if (resp.id === latestRequested || !queued) {
        last = resp
        renderResult(resp)
        playSweeps(resp)
        if (!queued) {
          statusEl.textContent = `Analysed ${resp.seconds.toFixed(1)} s of synthesised audio.`
        }
      }
      if (queued) startNext()
    }
    worker.onerror = () => {
      workerFailed = true
      worker = null
      inFlight = false
      if (queued) startNext()
      else scheduleAnalysis(0)
    }
  } catch {
    workerFailed = true
  }
}

let latestRequested = 0

function scheduleAnalysis(delayMs: number): void {
  window.clearTimeout(queueTimer)
  statusEl.textContent = 'Analysing...'
  queueTimer = window.setTimeout(() => {
    queued = structuredClone(room)
    if (!inFlight) startNext()
  }, delayMs)
}

function startNext(): void {
  const target = queued
  queued = null
  if (!target) return
  const id = nextRequest++
  latestRequested = id
  inFlight = true
  statusEl.textContent = 'Analysing...'
  ensureWorker()
  if (worker) {
    const req: WorkRequest = { id, room: target }
    worker.postMessage(req)
  } else {
    // Fallback when a worker cannot be created: run after the next paint.
    window.setTimeout(() => {
      const { recording, truthM } = synthesize(target, sequence, 12345)
      const result = analyze(recording, sequence, 'L')
      const ref = result.referenceSpeaker
      const refTrue = ref ? truthM[ref] : undefined
      const foundM = ref && refTrue !== undefined ? distancesM(result, refTrue) : {}
      const resp: WorkResponse = { id, result, truthM, foundM, seconds: recording.length / sequence.sampleRate }
      inFlight = false
      if (id === latestRequested || !queued) {
        last = resp
        renderResult(resp)
        playSweeps(resp)
        if (!queued) statusEl.textContent = `Analysed ${resp.seconds.toFixed(1)} s of synthesised audio.`
      }
      if (queued) startNext()
    }, 20)
  }
}

// MARK: Table

function buildTable(): void {
  resultsBody.replaceChildren()
  tableCells.clear()
  for (const s of FIVE_ONE_SPEAKERS) {
    const tr = document.createElement('tr')
    const name = document.createElement('td')
    name.className = 'speaker'
    name.textContent = s
    tr.appendChild(name)

    const onCell = document.createElement('td')
    const label = document.createElement('label')
    label.className = 'toggle'
    const box = document.createElement('input')
    box.type = 'checkbox'
    box.className = 'switch'
    box.checked = Number.isFinite(room.trims[s])
    box.setAttribute('aria-label', `${s} plugged in`)
    box.addEventListener('change', () => {
      room.trims[s] = box.checked ? 0 : -Infinity
      positionNode(s)
      drawOverlay()
      scheduleAnalysis(0)
    })
    label.appendChild(box)
    onCell.appendChild(label)
    tr.appendChild(onCell)

    const found = document.createElement('td')
    found.className = 'found'
    found.textContent = '...'
    const trueM = document.createElement('td')
    trueM.className = 'col-true'
    trueM.textContent = '-'
    const error = document.createElement('td')
    error.textContent = '-'
    const level = document.createElement('td')
    level.textContent = '-'
    tr.appendChild(found)
    tr.appendChild(trueM)
    tr.appendChild(error)
    tr.appendChild(level)
    resultsBody.appendChild(tr)
    tableCells.set(s, { on: box, found, trueM, error, level })
  }
}

function renderResult(resp: WorkResponse): void {
  drawOverlay()
  const result: AnalysisResult = resp.result
  for (const s of FIVE_ONE_SPEAKERS) {
    const cell = tableCells.get(s)
    if (!cell) continue
    const a = analysisFor(result, s)
    const truth = resp.truthM[s]
    cell.trueM.textContent = truth !== undefined ? `${truth.toFixed(2)} m` : '-'
    cell.found.className = 'found'
    cell.error.className = 'error'
    if (!a || a.missing) {
      cell.found.textContent = 'not heard'
      cell.found.className = 'found missing'
      cell.error.textContent = '-'
      cell.level.textContent = '-'
      continue
    }
    const d = resp.foundM[s]
    cell.found.textContent = d !== undefined ? `${d.toFixed(2)} m` : 'heard'
    if (d !== undefined && truth !== undefined) {
      const errCm = Math.round((d - truth) * 100)
      const sign = errCm > 0 ? '+' : errCm < 0 ? '-' : ''
      cell.error.textContent = `${sign}${Math.abs(errCm)} cm`
      const good = Math.abs(errCm) <= 10
      cell.found.classList.add(good ? 'ok' : 'warn')
      cell.error.classList.add(good ? 'ok' : 'warn')
    } else {
      cell.error.textContent = '-'
    }
    const lv = a.levelDb
    cell.level.textContent = lv === null ? '-' : `${lv >= 0 ? '+' : ''}${lv.toFixed(1)} dB`
  }

  const missing = result.speakers.filter((s) => s.missing).map((s) => s.speaker)
  const parts: string[] = []
  if (missing.length) parts.push(`Not heard: ${missing.join(', ')}.`)
  else parts.push(`All ${result.speakers.length} speakers were heard.`)
  if (result.sameSource) parts.push('Every speaker seems to play the same sound.')
  if (result.phoneMovedCm !== null) parts.push(`Phone movement between the syncs: ${result.phoneMovedCm.toFixed(1)} cm.`)
  if (!result.anchoredOnSync) parts.push('The labels were not anchored on both sync sweeps.')
  parts.push(`Reference speaker: ${result.referenceSpeaker ?? 'none'}.`)
  summaryEl.textContent = parts.join(' ')
}

// MARK: Controls

function bindControls(): void {
  resetButton.addEventListener('click', () => {
    window.clearTimeout(queueTimer)
    room = defaultRoom()
    for (const s of FIVE_ONE_SPEAKERS) positionNode(s)
    positionNode('phone')
    syncControlInputs()
    scheduleAnalysis(0)
  })
  const rt60 = document.getElementById('rt60') as HTMLInputElement
  const rt60Out = document.getElementById('rt60-out') as HTMLOutputElement
  rt60.addEventListener('input', () => {
    room.rt60 = Number(rt60.value)
    rt60Out.textContent = `${room.rt60.toFixed(2)} s`
    scheduleAnalysis(180)
  })
  const noise = document.getElementById('noise') as HTMLInputElement
  const noiseOut = document.getElementById('noise-out') as HTMLOutputElement
  noise.addEventListener('input', () => {
    room.noiseDb = Number(noise.value)
    noiseOut.textContent = `${room.noiseDb} dB`
    scheduleAnalysis(180)
  })
  let resizeTimer = 0
  window.addEventListener('resize', () => {
    window.clearTimeout(resizeTimer)
    resizeTimer = window.setTimeout(() => {
      buildPlan()
      if (last) renderResult(last)
    }, 120)
  })
}

function syncControlInputs(): void {
  const rt60 = document.getElementById('rt60') as HTMLInputElement
  const noise = document.getElementById('noise') as HTMLInputElement
  rt60.value = String(room.rt60)
  noise.value = String(room.noiseDb)
  ;(document.getElementById('rt60-out') as HTMLOutputElement).textContent = `${room.rt60.toFixed(2)} s`
  ;(document.getElementById('noise-out') as HTMLOutputElement).textContent = `${room.noiseDb} dB`
}

// MARK: Tabs

function bindTabs(): void {
  const tabs = Array.from(document.querySelectorAll('[role="tab"]')) as HTMLButtonElement[]
  const select = (tab: HTMLButtonElement) => {
    for (const t of tabs) {
      const on = t === tab
      t.setAttribute('aria-selected', String(on))
      t.tabIndex = on ? 0 : -1
      const panel = document.getElementById(t.getAttribute('aria-controls') as string)
      if (panel) panel.hidden = !on
    }
  }
  tabs.forEach((tab, i) => {
    tab.addEventListener('click', () => select(tab))
    tab.addEventListener('keydown', (ev) => {
      if (ev.key !== 'ArrowRight' && ev.key !== 'ArrowLeft') return
      ev.preventDefault()
      const next = tabs[(i + (ev.key === 'ArrowRight' ? 1 : tabs.length - 1)) % tabs.length]
      next.focus()
      select(next)
    })
  })
}

// MARK: Microphone tab

function bindMicrophone(): void {
  const start = document.getElementById('mic-start') as HTMLButtonElement
  const stop = document.getElementById('mic-stop') as HTMLButtonElement
  const status = document.getElementById('mic-status') as HTMLParagraphElement
  const body = document.getElementById('mic-body') as HTMLTableSectionElement
  const summary = document.getElementById('mic-summary') as HTMLParagraphElement
  let running = false

  const stopAll = () => {
    running = false
    stop.disabled = true
    start.disabled = false
  }

  start.addEventListener('click', async () => {
    if (running) return
    body.replaceChildren()
    summary.textContent = ''
    start.disabled = true
    status.textContent = 'Waiting for microphone permission...'
    try {
      const audio = new AudioContext()
      await audio.resume()
      const stream = await navigator.mediaDevices.getUserMedia({
        audio: { echoCancellation: false, noiseSuppression: false, autoGainControl: false },
      })
      running = true
      stop.disabled = false
      const sr = audio.sampleRate
      // Build the sequence at the device's own rate so times line up exactly.
      const seq =
        Math.abs(sr - sequence.sampleRate) < 1
          ? sequence
          : createSequence(FIVE_ONE, 'standard', { sampleRate: sr })
      if (!seq) throw new Error('could not build a sequence for this sample rate')
      const source = audio.createMediaStreamSource(stream)
      const recorder = audio.createScriptProcessor(4096, 1, 1)
      const recorded: Float32Array[] = []
      let total = 0
      recorder.onaudioprocess = (ev) => {
        if (!running) return
        const input = ev.inputBuffer.getChannelData(0)
        recorded.push(new Float32Array(input))
        total += input.length
      }
      const mute = audio.createGain()
      mute.gain.value = 0
      source.connect(recorder)
      recorder.connect(mute)
      mute.connect(audio.destination)

      // Play the sequence out of the default output.
      const channels = renderChannels(seq)
      const buffer = audio.createBuffer(channels.length, channels[0].length, sr)
      channels.forEach((ch, i) => buffer.copyToChannel(new Float32Array(ch), i))
      const player = audio.createBufferSource()
      player.buffer = buffer
      player.connect(audio.destination)
      const startedAt = audio.currentTime
      status.textContent = 'Playing the sweeps and recording. Keep the room quiet.'
      player.start(startedAt)

      const lastSlot = seq.schedule[seq.schedule.length - 1]
      const seconds = lastSlot.offsetMs / 1000 + seq.sweepSeconds + 0.9
      await new Promise<void>((resolve) => {
        const timer = window.setTimeout(resolve, seconds * 1000)
        stop.addEventListener(
          'click',
          () => {
            window.clearTimeout(timer)
            resolve()
          },
          { once: true },
        )
      })
      running = false
      stop.disabled = true
      try {
        player.stop()
      } catch {
        /* already ended */
      }
      recorder.disconnect()
      source.disconnect()
      for (const track of stream.getTracks()) track.stop()
      await audio.close()

      // Put the recording together; its first sample is the recorder's first callback.
      const rec = new Float64Array(total)
      let at = 0
      for (const chunk of recorded) {
        rec.set(chunk, at)
        at += chunk.length
      }
      status.textContent = `Recorded ${(total / sr).toFixed(1)} s. Analysing in your browser...`
      await new Promise<void>((r) => window.setTimeout(r, 20))
      const result = analyze(rec, seq)
      renderMic(result, body, summary)
      status.textContent = 'Done. The recording was analysed here and was not uploaded.'
      start.disabled = false
    } catch (err) {
      stopAll()
      status.textContent = `Could not record: ${err instanceof Error ? err.message : String(err)}`
    }
  })
}

function renderMic(result: AnalysisResult, body: HTMLTableSectionElement, summary: HTMLParagraphElement): void {
  body.replaceChildren()
  for (const a of result.speakers) {
    const tr = document.createElement('tr')
    const name = document.createElement('td')
    name.className = 'speaker'
    name.textContent = a.speaker
    tr.appendChild(name)
    const found = document.createElement('td')
    found.textContent = a.missing ? 'not heard' : 'heard'
    if (a.missing) found.className = 'missing'
    tr.appendChild(found)
    const timing = document.createElement('td')
    timing.textContent = a.arrivalMs === null ? '-' : `${a.arrivalMs >= 0 ? '+' : ''}${a.arrivalMs.toFixed(2)} ms`
    tr.appendChild(timing)
    const level = document.createElement('td')
    level.textContent = a.levelDb === null ? '-' : `${a.levelDb >= 0 ? '+' : ''}${a.levelDb.toFixed(1)} dB`
    tr.appendChild(level)
    body.appendChild(tr)
  }
  const heard = result.speakers.filter((s) => !s.missing).length
  const parts = [`${heard} of ${result.speakers.length} speakers heard.`]
  if (result.referenceSpeaker) parts.push(`Timing is relative to ${result.referenceSpeaker}.`)
  else parts.push('No speaker was heard clearly enough.')
  if (result.phoneMovedCm !== null && result.phoneMovedCm >= PHONE_MOVED_THRESHOLD_CM) {
    parts.push('The recording suggests the phone moved during the take.')
  }
  if (result.sameSource) parts.push('Every speaker seems to play the same sound.')
  summary.textContent = parts.join(' ')
}

// MARK: Start

const seq = createSequence(FIVE_ONE, 'standard')
if (!seq) throw new Error('could not build the sequence')
const sequence: NonNullable<typeof seq> = seq
buildTable()
buildPlan()
bindControls()
bindTabs()
bindMicrophone()
syncControlInputs()
scheduleAnalysis(0)
