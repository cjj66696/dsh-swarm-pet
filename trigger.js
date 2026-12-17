/**
 * Pure keyword-delegation helpers for dsh-swarm-pet.
 *
 * The user-facing contract is deliberately tiny:
 *   - "swarm" (standalone word, case-insensitive) -> exactly 1 subagent
 *   - "zerg"  (standalone word, case-insensitive) -> exactly 10 subagents
 *   - both words in one message -> zerg wins (10 total, never 11)
 */

export const SWARM_COUNT = 1
export const ZERG_COUNT = 10

const TRIGGER_RE = /(?<![a-z])(swarm|zerg)(?![a-z])/gi

/** Words that carry no task by themselves after the keyword is removed. */
const FILLERS = [
  'please', 'pls', 'plz', 'go', 'start', 'now', 'ok', 'okay', 'just', 'do', 'it', 'some',
  'them', 'all', 'lets', "let's", 'agents', 'agent', 'subagents', 'subagent',
  '请', '帮我', '帮忙', '一下', '吧', '啊', '呀', '嘛', '呢', '了', '开', '来', '启动',
  '开始', '搞', '整', '走', '起', '上', '干', '干活', '子代理', '代理', '们', '个',
]

/**
 * Extract plain text from a DSH user-message content array / string.
 * @param {unknown} content
 * @returns {string}
 */
export function contentText(content) {
  if (typeof content === 'string') return content
  if (!Array.isArray(content)) return ''
  const parts = []
  for (const block of content) {
    if (typeof block === 'string') parts.push(block)
    else if (block && typeof block === 'object' && typeof block.text === 'string' && block.type === 'text') parts.push(block.text)
  }
  return parts.join('\n')
}

/**
 * @param {string} text
 * @returns {'swarm' | 'zerg' | null}
 */
export function detectTrigger(text) {
  if (typeof text !== 'string' || text.length === 0) return null
  TRIGGER_RE.lastIndex = 0
  const matches = new Set()
  let m
  while ((m = TRIGGER_RE.exec(text)) !== null) matches.add(m[1].toLowerCase())
  if (matches.has('zerg')) return 'zerg'
  if (matches.has('swarm')) return 'swarm'
  return null
}

/**
 * @param {'swarm' | 'zerg'} trigger
 * @returns {number}
 */
export function countFor(trigger) {
  return trigger === 'zerg' ? ZERG_COUNT : SWARM_COUNT
}

/**
 * Whether the message asks for anything beyond the trigger keyword itself.
 * @param {string} text
 * @returns {boolean}
 */
export function hasConcreteTask(text) {
  if (typeof text !== 'string') return false
  let rest = text.replace(TRIGGER_RE, ' ').replace(/[\s\p{P}\p{S}]+/gu, '').toLowerCase()
  for (const filler of FILLERS) {
    if (rest.includes(filler)) rest = rest.split(filler).join('')
  }
  return rest.length > 0
}

/**
 * Build the self-contained task prompt for an automatically started child.
 * @param {{ trigger: 'swarm' | 'zerg', index: number, total: number, text: string, noTask: boolean }} input
 * @returns {string}
 */
export function buildTaskPrompt({ trigger, index, total, text, noTask }) {
  if (noTask) {
    return [
      `You are subagent #${index} of ${total}, started automatically by the keyword "${trigger}".`,
      'The user did not give a concrete task in that message.',
      'Do not call any tools, do not read files, and do not modify anything.',
      `Reply with exactly one short line, in the user's language: "${trigger} 子代理 #${index}/${total} 已就绪，等待任务。"`,
    ].join('\n')
  }

  const task = String(text).trim()
  if (trigger === 'swarm') {
    return [
      'You are the single subagent started automatically by the keyword "swarm".',
      'The parent agent keeps the conversation; you do not share its in-flight context.',
      '',
      'User request (verbatim):',
      '"""',
      task,
      '"""',
      '',
      'Carry out this request as a self-contained task. Do not create further subagents.',
      'Do not ask the user questions; make reasonable assumptions and finish with a concise, concrete result the parent can merge.',
    ].join('\n')
  }

  return [
    `You are subagent #${index} of ${total}, started automatically by the keyword "zerg".`,
    'The parent agent keeps the conversation; you do not share its in-flight context.',
    '',
    'User request (verbatim):',
    '"""',
    task,
    '"""',
    '',
    `Work on one distinct, non-overlapping slice of this request: the slice that naturally belongs to position #${index} of ${total}.`,
    'Do not repeat work that belongs to other positions, and do not create further subagents.',
    'Prefer read-only investigation unless the request clearly asks for changes.',
    'Do not ask the user questions; make reasonable assumptions and return a concise, concrete result the parent can merge.',
  ].join('\n')
}
