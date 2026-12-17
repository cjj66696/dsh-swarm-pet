/**
 * dsh-swarm-pet — keyword delegation + Q版大肥鱼 desktop pets for DSH subagents.
 *
 * Host half:
 *   - watches user messages entering a top-level agent step
 *   - standalone "swarm" starts 1 subagent, standalone "zerg" starts 10
 *   - tracks every subagent (keyword-driven or model-driven) through
 *     subagent/start, subagent/end, session/event and session/disposed
 *   - publishes the current pet roster to a JSON state file
 *   - keeps a small PowerShell/WPF overlay alive that paints one transparent,
 *     always-on-top 大肥鱼 window per subagent on the Windows desktop
 *
 * The overlay is intentionally a separate Windows PowerShell process: Host
 * plugins run inside DSH, and a plugin must not reparent or inject UI into the
 * DSH renderer to draw outside its window.
 */

import { spawn } from 'node:child_process'
import { createHash } from 'node:crypto'
import { appendFileSync, existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import {
  ZERG_COUNT,
  SWARM_COUNT,
  buildTaskPrompt,
  contentText,
  countFor,
  detectTrigger,
  hasConcreteTask,
} from './trigger.js'

export const name = 'swarm-pet'
export const inject = ['subagents', 'agents', 'systemPrompt']

const PACKAGE_DIR = path.dirname(fileURLToPath(import.meta.url))
const OVERLAY_SCRIPT = path.join(PACKAGE_DIR, 'overlay.ps1')
const DEFAULT_ASSET_DIR = path.join(PACKAGE_DIR, 'assets', 'pets', 'fat-fish')

const DEFAULT_CONFIG = {
  autoSpawn: true,
  provider: 'spawn',
  lingerMs: 15000,
  maxPets: 30,
  overlayEnabled: true,
  powershellPath: '',
  assetsDir: '',
  stateDir: '',
}

function defaultPowershellPath() {
  // DSH's host process may not inherit an interactive PATH; prefer the
  // absolute Windows PowerShell path and fall back to PATH lookup only when
  // that file is unexpectedly absent.
  const root = process.env.SystemRoot || process.env.WINDIR || 'C:\\Windows'
  const absolute = path.join(root, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe')
  return existsSync(absolute) ? absolute : 'powershell.exe'
}

const BUBBLES = {
  starting: '新订单来啦！',
  thinking: '让我想想…',
  working: '吭哧吭哧干活中…',
  waiting: '等你批准呢～',
  review: '整理一下战果…',
  done: '搞定啦！夸夸我！',
  failed: '呜…翻车了',
  aborted: '被叫停啦',
  click: '贴贴！',
}

const TERMINAL = new Set(['done', 'failed', 'aborted'])

const PROMPT_SECTION = [
  '### Keyword delegation active (swarm / zerg)',
  'This deployment runs the swarm-pet plugin. When a user message contains the standalone word "swarm", the Harness automatically starts exactly 1 subagent; "zerg" starts exactly 10; if both words appear, zerg wins and 10 are started in total. Each subagent is shown as a desktop pet.',
  'Do NOT call the subagent tool again merely because of that keyword: the host has already created the required children before this step, and calling the tool would create duplicates. Use their completion notices and messages normally. Explicit delegation requests beyond the keyword still use the subagent tool as usual.',
].join('\n')

function normalizeConfig(raw) {
  const input = raw && typeof raw === 'object' ? raw : {}
  const config = { ...DEFAULT_CONFIG, ...input }
  config.autoSpawn = config.autoSpawn !== false
  config.overlayEnabled = config.overlayEnabled !== false
  config.provider = typeof config.provider === 'string' && config.provider.trim() !== '' ? config.provider.trim() : 'spawn'
  config.lingerMs = clampInt(config.lingerMs, 0, 3_600_000, DEFAULT_CONFIG.lingerMs)
  config.maxPets = clampInt(config.maxPets, 1, 200, DEFAULT_CONFIG.maxPets)
  config.powershellPath = typeof config.powershellPath === 'string' && config.powershellPath.trim() !== ''
    ? config.powershellPath.trim()
    : defaultPowershellPath()
  config.assetsDir = typeof config.assetsDir === 'string' && config.assetsDir.trim() !== ''
    ? config.assetsDir.trim()
    : DEFAULT_ASSET_DIR
  config.stateDir = typeof config.stateDir === 'string' && config.stateDir.trim() !== ''
    ? config.stateDir.trim()
    : path.join(process.env.DSH_HOME || path.join(homedir(), '.dsh'), 'swarm-pet')
  return config
}

function clampInt(value, min, max, fallback) {
  const n = typeof value === 'number' ? value : Number(value)
  if (!Number.isFinite(n)) return fallback
  return Math.min(max, Math.max(min, Math.trunc(n)))
}

function isSubagent(agent) {
  return agent?.session?.header?.origin === 'subagent'
}

function isCapacityError(error) {
  const code = String(error?.code ?? '')
  const message = String(error?.message ?? error ?? '')
  return code.includes('ACTIVATION_LIMIT_REACHED') || message.includes('ACTIVATION_LIMIT_REACHED')
}

function isProcessAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false
  try {
    process.kill(pid, 0)
    return true
  } catch (error) {
    return error?.code === 'EPERM'
  }
}

/**
 * @param {import('@deepseek-ai/cordis').Context} ctx
 * @param {Record<string, unknown>} [rawConfig]
 */
export function apply(ctx, rawConfig = {}) {
  const config = normalizeConfig(rawConfig)
  const stateFile = path.join(config.stateDir, 'state.json')
  const positionsFile = path.join(config.stateDir, 'positions.json')
  const pidFile = path.join(config.stateDir, 'overlay.pid')
  const disposers = []
  const knownProviders = new Set()

  const hostLogFile = path.join(config.stateDir, 'host.log')
  const log = (...args) => {
    try {
      const fallback = args.map(arg => {
        if (arg instanceof Error) return arg.stack || arg.message
        if (typeof arg === 'string') return arg
        try { return JSON.stringify(arg) } catch { return String(arg) }
      }).join(' ')
      appendFileSync(hostLogFile, `[${new Date().toISOString()}] ${fallback}\n`, 'utf8')
    } catch {
      // File logging must never break delegation or pet rendering.
    }
    try {
      const logger = ctx.logger
      if (logger && typeof logger.info === 'function') logger.info('[swarm-pet]', ...args)
      else console.log('[swarm-pet]', ...args)
    } catch {
      // Logging must never break delegation or pet rendering.
    }
  }

  try {
    mkdirSync(config.stateDir, { recursive: true })
  } catch (error) {
    log('cannot create state directory', config.stateDir, error)
  }

  /** @type {Map<string, any>} */
  const pets = new Map()
  /** @type {Map<string, string>} */
  const labelByChild = new Map()
  /** @type {Set<string>} */
  const processedMessages = new Set()
  /** @type {Array<{parent:any,trigger:'swarm'|'zerg',index:number,total:number,text:string,noTask:boolean,label:string}>} */
  const pending = []
  let disposed = false
  let pumping = false
  let publishTimer = null
  let pumpTimer = null
  let healthTimer = null
  let overlayProcess = null
  let overlayFailures = 0

  const publishSoon = () => {
    if (disposed || publishTimer !== null) return
    publishTimer = setTimeout(() => {
      publishTimer = null
      publishState()
    }, 60)
    publishTimer.unref?.()
  }

  function serializablePets() {
    return [...pets.values()].slice(0, config.maxPets).map(pet => ({
      id: pet.id,
      runId: pet.runId ?? null,
      name: pet.name,
      label: pet.label,
      trigger: pet.trigger ?? null,
      index: pet.index ?? null,
      total: pet.total ?? null,
      provider: pet.provider ?? null,
      status: pet.status,
      bubble: pet.bubble,
      createdAt: pet.createdAt,
      updatedAt: pet.updatedAt,
      endedAt: pet.endedAt ?? null,
    }))
  }

  function publishState() {
    if (disposed) return
    const data = {
      version: 1,
      hostPid: process.pid,
      updatedAt: Date.now(),
      shutdown: false,
      config: { lingerMs: config.lingerMs },
      pets: serializablePets(),
    }
    const body = JSON.stringify(data, null, 2)
    try {
      const tmp = `${stateFile}.${process.pid}.tmp`
      writeFileSync(tmp, body, 'utf8')
      try {
        renameSync(tmp, stateFile)
      } catch {
        writeFileSync(stateFile, body, 'utf8')
        try { unlinkSync(tmp) } catch { /* ignore */ }
      }
    } catch (error) {
      log('cannot write state file', stateFile, error)
    }
  }

  function overlayPid() {
    try {
      return Number(readFileSync(pidFile, 'utf8').trim())
    } catch {
      return 0
    }
  }

  function overlayIsAlive() {
    return isProcessAlive(overlayPid())
  }

  function ensureOverlay() {
    if (disposed || !config.overlayEnabled) return
    if (overlayIsAlive()) return
    if (!existsSync(OVERLAY_SCRIPT)) {
      log('overlay script is missing', OVERLAY_SCRIPT)
      return
    }
    if (!existsSync(config.assetsDir)) {
      log('pet assets directory is missing', config.assetsDir)
      return
    }
    if (overlayFailures >= 5) return
    try {
      const child = spawn(config.powershellPath, [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy', 'Bypass',
        '-STA',
        '-WindowStyle', 'Hidden',
        '-File', OVERLAY_SCRIPT,
        '-StateFile', stateFile,
        '-PositionsFile', positionsFile,
        '-PidFile', pidFile,
        '-AssetDir', config.assetsDir,
      ], {
        // Do NOT detach: on Windows, a detached Windows PowerShell started
        // from Node exits immediately before running the script. The DSH host
        // is long-lived, and the overlay stops itself when hostPid is gone, so
        // a normal child process is both alive and crash-safe.
        detached: false,
        stdio: 'ignore',
        windowsHide: true,
      })
      overlayProcess = child
      overlayFailures += 1
      child.on('error', (error) => {
        overlayProcess = null
        log('failed to start desktop overlay', error?.message ?? error)
      })
      child.on('exit', () => {
        overlayProcess = null
      })
      child.unref()
      log('desktop overlay starting', overlayProcess?.pid ?? '?')
    } catch (error) {
      overlayFailures += 1
      log('failed to start desktop overlay', error?.message ?? error)
    }
  }

  function displayName(label) {
    return `大肥鱼 · ${label}`
  }

  function resolveAgentLabel(info) {
    try {
      const agent = ctx.agents.get(info.id)
      if (agent) {
        const names = ctx.subagents.namesOf(agent)
        if (names?.self) return String(names.self).replace(/^lead\//, '')
      }
    } catch {
      // External or already-disposed children have no live member name.
    }
    return info.local === false ? `${info.provider} 子代理` : '子代理'
  }

  function newPet(info, label) {
    const now = Date.now()
    return {
      id: String(info.id),
      runId: info.runId !== undefined ? String(info.runId) : null,
      label,
      name: displayName(label),
      trigger: null,
      index: null,
      total: null,
      provider: info.provider ?? null,
      local: info.local !== false,
      status: 'thinking',
      bubble: BUBBLES.thinking,
      createdAt: now,
      updatedAt: now,
      endedAt: null,
      terminal: false,
      removeTimer: null,
    }
  }

  function clearRemoval(pet) {
    if (pet.removeTimer !== null) {
      clearTimeout(pet.removeTimer)
      pet.removeTimer = null
    }
  }

  function scheduleRemoval(pet) {
    clearRemoval(pet)
    const linger = config.lingerMs
    pet.removeTimer = setTimeout(() => {
      pet.removeTimer = null
      if (pets.get(pet.id) !== pet) return
      pets.delete(pet.id)
      publishState()
      void pumpPending()
    }, linger)
    pet.removeTimer.unref?.()
  }

  function setStatus(pet, status, bubble) {
    if (!pet || pet.terminal) return
    const nextBubble = bubble ?? BUBBLES[status] ?? pet.bubble
    const terminal = TERMINAL.has(status)
    pet.status = status
    pet.bubble = nextBubble
    pet.updatedAt = Date.now()
    if (terminal) {
      pet.terminal = true
      pet.endedAt = pet.updatedAt
      scheduleRemoval(pet)
    } else {
      pet.endedAt = null
      clearRemoval(pet)
    }
    publishSoon()
  }

  function handleSubagentStart(info) {
    const id = String(info.id)
    const label = labelByChild.get(id) ?? resolveAgentLabel(info)
    let pet = pets.get(id)
    if (pet === undefined) {
      pet = newPet(info, label)
      pets.set(id, pet)
      if (pets.size > config.maxPets) {
        // Keep the most recently created pets; completed ones are removed by TTL anyway.
        const oldest = [...pets.values()].filter(p => !p.terminal).sort((a, b) => a.createdAt - b.createdAt)[0]
        if (oldest && oldest.id !== id) {
          clearRemoval(oldest)
          pets.delete(oldest.id)
        }
      }
    } else {
      // A new activation (e.g. a cold-resumed local child) resets the old pet.
      clearRemoval(pet)
      pet.runId = info.runId !== undefined ? String(info.runId) : pet.runId
      pet.provider = info.provider ?? pet.provider
      pet.local = info.local !== false
      pet.label = label
      pet.name = displayName(label)
      pet.trigger = null
      pet.index = null
      pet.total = null
      pet.status = 'thinking'
      pet.bubble = BUBBLES.starting
      pet.createdAt = Date.now()
      pet.updatedAt = pet.createdAt
      pet.endedAt = null
      pet.terminal = false
    }
    publishSoon()
    ensureOverlay()
  }

  function handleSubagentEnd(info) {
    const id = String(info.id)
    let pet = pets.get(id)
    if (pet === undefined) {
      pet = newPet(info, labelByChild.get(id) ?? resolveAgentLabel(info))
      pets.set(id, pet)
    }
    const reason = String(info.stopReason ?? '')
    let status = 'failed'
    if (reason === 'completed') status = 'done'
    else if (reason === 'aborted') status = 'aborted'
    pet.runId = info.runId !== undefined ? String(info.runId) : pet.runId
    pet.provider = info.provider ?? pet.provider
    pet.terminal = false
    setStatus(pet, status)
    void pumpPending()
  }

  function ensurePetForSession(session) {
    if (session?.header?.origin !== 'subagent') return undefined
    const id = String(session.id)
    let pet = pets.get(id)
    if (pet === undefined) {
      pet = newPet({
        id,
        local: true,
        provider: 'unknown',
        runId: null,
      }, labelByChild.get(id) ?? '子代理')
      pets.set(id, pet)
      publishSoon()
      ensureOverlay()
    }
    return pet
  }

  function handleSessionEvent(session, event) {
    if (disposed || session?.header?.origin !== 'subagent') return
    const pet = ensurePetForSession(session)
    if (!pet || pet.terminal) return
    switch (event?.type) {
      case 'turn/start':
      case 'step/start':
      case 'user/message':
        setStatus(pet, 'thinking')
        break
      case 'tool/call':
        setStatus(pet, 'working')
        break
      case 'tool/result':
        setStatus(pet, 'working')
        break
      case 'assistant/message':
        setStatus(pet, 'review')
        break
      case 'turn/end': {
        const kind = event?.data?.reason?.kind
        if (kind === 'completed') setStatus(pet, 'done')
        else if (kind === 'aborted') setStatus(pet, 'aborted')
        else setStatus(pet, 'failed')
        break
      }
      default:
        break
    }
  }

  function updateAutoPetLabel(childId, item) {
    const pet = pets.get(String(childId))
    if (!pet) return
    pet.label = item.label
    pet.name = displayName(item.label)
    pet.trigger = item.trigger
    pet.index = item.index
    pet.total = item.total
    pet.updatedAt = Date.now()
    publishSoon()
  }

  function chooseProvider() {
    const candidates = [config.provider, 'spawn', 'fork', ...[...knownProviders].sort()]
    for (const candidate of candidates) {
      if (!candidate) continue
      try {
        if (typeof ctx.subagents.getProvider === 'function' && ctx.subagents.getProvider(candidate)) return candidate
      } catch {
        // try the next candidate
      }
    }
    return undefined
  }

  function schedulePump() {
    if (disposed || pumpTimer !== null || pending.length === 0) return
    pumpTimer = setTimeout(() => {
      pumpTimer = null
      void pumpPending()
    }, 1500)
    pumpTimer.unref?.()
  }

  async function pumpPending() {
    if (disposed || pumping) return
    pumping = true
    try {
      let progress = true
      while (progress && pending.length > 0 && !disposed) {
        progress = false
        for (let index = 0; index < pending.length && !disposed;) {
          const item = pending[index]
          const provider = chooseProvider()
          if (provider === undefined) {
            log('no subagent provider is available; dropping queued keyword task', item.label)
            pending.splice(index, 1)
            continue
          }
          try {
            const activation = await ctx.subagents.startActivation({
              provider,
              label: item.label,
              prompt: [{ type: 'text', text: buildTaskPrompt(item) }],
              parent: item.parent,
              signal: new AbortController().signal,
              delivery: 'parent',
            })
            labelByChild.set(String(activation.childId), item.label)
            updateAutoPetLabel(activation.childId, item)
            pending.splice(index, 1)
            progress = true
          } catch (error) {
            if (isCapacityError(error)) {
              index += 1
            } else {
              log('keyword subagent start failed', item.label, error?.message ?? error)
              pending.splice(index, 1)
            }
          }
        }
      }
    } finally {
      pumping = false
      if (pending.length > 0) schedulePump()
    }
  }

  async function handlePreStep(payload, next) {
    try {
      if (!disposed && config.autoSpawn && payload?.agent && !isSubagent(payload.agent)) {
        const texts = []
        let marked = false
        for (const message of payload.messages ?? []) {
          if (message?.source?.kind !== 'user') continue
          const text = contentText(message.content)
          const key = message.id !== undefined
            ? `id:${String(message.id)}`
            : `h:${createHash('sha1').update(text).digest('hex')}`
          if (processedMessages.has(key)) continue
          processedMessages.add(key)
          marked = true
          if (text !== '') texts.push(text)
          if (processedMessages.size > 500) {
            const first = processedMessages.values().next().value
            if (first !== undefined) processedMessages.delete(first)
          }
        }
        if (marked) {
          const joined = texts.join('\n')
          const trigger = detectTrigger(joined)
          if (trigger !== null) {
            const total = countFor(trigger)
            const noTask = !hasConcreteTask(joined)
            for (let i = 1; i <= total; i += 1) {
              pending.push({
                parent: payload.agent,
                trigger,
                index: i,
                total,
                text: joined,
                noTask,
                label: total > 1 ? `${trigger} #${i}/${total}` : `${trigger} #1`,
              })
            }
            log(`keyword "${trigger}" detected -> starting ${total} subagent(s)`)
            await pumpPending()
          }
        }
      }
    } catch (error) {
      log('keyword handling failed', error?.message ?? error)
    }
    return next()
  }

  // ── registrations ──────────────────────────────────────────────────────────
  if (typeof ctx.subagents.getProvider === 'function') {
    for (const candidate of [config.provider, 'spawn', 'fork']) {
      try { if (ctx.subagents.getProvider(candidate)) knownProviders.add(candidate) } catch { /* ignore */ }
    }
  }

  const add = (disposer) => { if (typeof disposer === 'function') disposers.push(disposer) }

  add(ctx.on('subagent/provider-added', (provider) => { if (provider?.name) knownProviders.add(provider.name) }))
  add(ctx.on('subagent/provider-removed', (providerName) => { knownProviders.delete(providerName) }))
  add(ctx.on('agent/pre-step', handlePreStep))
  add(ctx.on('subagent/start', handleSubagentStart))
  add(ctx.on('subagent/end', handleSubagentEnd))
  add(ctx.on('session/event', handleSessionEvent))
  add(ctx.on('session/disposed', (session) => {
    if (session?.header?.origin !== 'subagent') return
    const pet = pets.get(String(session.id))
    if (pet && !pet.terminal) setStatus(pet, 'aborted')
    void pumpPending()
  }))
  add(ctx.on('agent/disposed', ({ agent }) => {
    if (agent?.session?.header?.origin !== 'subagent') return
    const pet = pets.get(String(agent.session.id))
    if (pet && !pet.terminal) setStatus(pet, 'aborted')
  }))

  // Existing live subagents (plugin hot-reload, resume): give them pets immediately.
  try {
    const liveAgents = typeof ctx.agents.list === 'function' ? ctx.agents.list() : []
    for (const agent of liveAgents) {
      if (agent?.session?.header?.origin !== 'subagent') continue
      const info = {
        id: String(agent.session.id),
        runId: null,
        provider: 'resumed',
        local: true,
      }
      handleSubagentStart(info)
    }
  } catch (error) {
    log('could not scan live subagents', error?.message ?? error)
  }

  if (config.autoSpawn) {
    add(ctx.systemPrompt.section({
      name: 'swarm-pet:keyword-delegation',
      order: 2850,
      text: PROMPT_SECTION,
      interpolate: false,
    }))
  }

  publishState()
  ensureOverlay()

  healthTimer = setInterval(() => {
    if (disposed) return
    if (overlayIsAlive()) {
      overlayFailures = 0
      return
    }
    if (overlayFailures < 5) ensureOverlay()
  }, 15000)
  healthTimer.unref?.()

  function cleanup() {
    if (disposed) return
    disposed = true
    if (publishTimer !== null) clearTimeout(publishTimer)
    if (pumpTimer !== null) clearTimeout(pumpTimer)
    if (healthTimer !== null) clearInterval(healthTimer)
    for (const pet of pets.values()) clearRemoval(pet)
    for (const dispose of disposers.splice(0)) {
      try { dispose() } catch { /* ignore */ }
    }
    try {
      writeFileSync(stateFile, JSON.stringify({ version: 1, hostPid: process.pid, shutdown: true, pets: [] }), 'utf8')
    } catch { /* ignore */ }
    const pid = overlayPid()
    if (isProcessAlive(pid)) {
      try { process.kill(pid) } catch { /* ignore */ }
    }
    try { unlinkSync(pidFile) } catch { /* ignore */ }
    if (overlayProcess) {
      try { overlayProcess.kill() } catch { /* ignore */ }
      overlayProcess = null
    }
  }

  if (typeof ctx.effect === 'function') ctx.effect(() => cleanup)
  try { add(ctx.on('dispose', cleanup)) } catch { /* ignore */ }
}

export { DEFAULT_ASSET_DIR, OVERLAY_SCRIPT, ZERG_COUNT, SWARM_COUNT }
