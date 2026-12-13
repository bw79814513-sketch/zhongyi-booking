// 在线预约 × Muse：给医生的 AI 助理一个 MCP 接口。
//
// 照 Clody（treasurecollector/api/mcp.ts）的路子：MCP over streamable HTTP，
// JSON-RPC 2.0 走 POST，一次请求一次回答，不开 SSE。认证是 Bearer connector key，
// 自定义 connector 今天就能用，不用等 Meta 审核。
//
// 和 Clody 不同的一点：这里不持有 service role key。每个工具都调用数据库里
// 对应的 mcp_* 函数，并把 key 原样传进去，由数据库用 key 的哈希解析出医生、
// 再只查这位医生的数据。这个文件本身拿不到任何医生的数据。

export const config = { runtime: 'edge' }

const SUPABASE_URL = process.env.SUPABASE_URL || 'https://fjdoesonldjfihfxpcxn.supabase.co'
const PUBLISHABLE_KEY = process.env.SUPABASE_PUBLISHABLE_KEY || 'sb_publishable_wtrlm0CEQWZTu0Y8uTqWUg_X9cxJsiz'

const KINDS = ['acupuncture', 'herbal', 'both']
const LOCAL_TIME = '诊所当地时间，格式 YYYY-MM-DDTHH:MM，例如 2026-12-18T15:00'
const IDEM = {
  type: 'string',
  description: '每次新的写操作生成一个新的随机值；同一操作重试时用同一个值，避免重复执行',
}

/** 工具定义。fn = 数据库函数名，args = 工具参数到函数参数的映射。 */
const TOOLS = [
  {
    name: 'get_context',
    description: '先调用这个：返回医生姓名、诊所、时区、当前当地时间、今天的日期和星期、开了哪些服务。把"明天下午3点"这类说法换算成具体时间前，用这里的 now_local 和 today。',
    fn: 'mcp_whoami',
    inputSchema: { type: 'object', properties: {} },
    args: () => ({}),
    readOnly: true,
  },
  {
    name: 'get_schedule',
    description: '某一天的日程：几位病人、几点、做什么项目（acupuncture=针灸，herbal=开中药，both=针灸+开中药），每位病人的症状和自述（病人同意分享的才有），封掉的时间，还能约的针灸空档，候补人数，待处理的改期/取消申请数。不传 date 就是今天。',
    fn: 'mcp_schedule',
    inputSchema: {
      type: 'object',
      properties: { date: { type: 'string', description: 'YYYY-MM-DD，诊所当地日期；不传为今天' } },
    },
    args: (a) => ({ p_date: a.date || null }),
    readOnly: true,
  },
  {
    name: 'find_appointments',
    description: '按病人姓名、姓氏称呼（如"王阿姨"）或电话找未来的预约，拿到 appointment_id 后才能改期或取消。默认找从今天起 30 天内。',
    fn: 'mcp_find_appointments',
    inputSchema: {
      type: 'object',
      properties: {
        query: { type: 'string', description: '姓名、"王阿姨"这样的称呼，或电话里的至少 4 位数字' },
        from: { type: 'string', description: 'YYYY-MM-DD，可选' },
        to: { type: 'string', description: 'YYYY-MM-DD，可选' },
      },
      required: ['query'],
    },
    args: (a) => ({ p_query: a.query, p_from: a.from || null, p_to: a.to || null }),
    readOnly: true,
  },
  {
    name: 'get_open_slots',
    description: '某天某个项目还能约的时间和剩余床位。改期前先用它看新时间有没有位置。',
    fn: 'mcp_open_slots',
    inputSchema: {
      type: 'object',
      properties: {
        kind: { type: 'string', enum: KINDS },
        date: { type: 'string', description: 'YYYY-MM-DD' },
      },
      required: ['kind', 'date'],
    },
    args: (a) => ({ p_kind: a.kind, p_date: a.date }),
    readOnly: true,
  },
  {
    name: 'block_time',
    description: '封时间，比如"明天下午 3 点以后不接诊"。不传 to 就封到当天结束。封时间不会取消已有预约：返回里的 existing_appointments_in_window 要念给医生，问他要不要改期或取消。',
    fn: 'mcp_block_time',
    inputSchema: {
      type: 'object',
      properties: {
        from: { type: 'string', description: LOCAL_TIME },
        to: { type: 'string', description: LOCAL_TIME + '；可选' },
        reason: { type: 'string' },
        idempotency_key: IDEM,
      },
      required: ['from', 'idempotency_key'],
    },
    args: (a) => ({ p_from_local: a.from, p_to_local: a.to || null, p_reason: a.reason || null, p_idempotency_key: a.idempotency_key }),
  },
  {
    name: 'unblock_time',
    description: '撤销一段封掉的时间（block_id 来自 get_schedule 或 block_time）。',
    fn: 'mcp_unblock_time',
    inputSchema: { type: 'object', properties: { block_id: { type: 'string' } }, required: ['block_id'] },
    args: (a) => ({ p_block_id: a.block_id }),
  },
  {
    name: 'reschedule_appointment',
    description: '把一条预约改到新时间（"把王阿姨改到周五上午"）。先用 find_appointments 找到 appointment_id，用 get_open_slots 确认新时间有位置，跟医生确认后再调用。改完系统会通知病人。',
    fn: 'mcp_reschedule',
    inputSchema: {
      type: 'object',
      properties: {
        appointment_id: { type: 'string' },
        new_starts_at: { type: 'string', description: LOCAL_TIME },
        idempotency_key: IDEM,
      },
      required: ['appointment_id', 'new_starts_at', 'idempotency_key'],
    },
    args: (a) => ({ p_appointment_id: a.appointment_id, p_new_starts_local: a.new_starts_at, p_idempotency_key: a.idempotency_key }),
    destructive: true,
  },
  {
    name: 'cancel_appointment',
    description: '取消一条预约。会通知病人，并把空出来的位置推给候补名单里的病人。调用前把病人姓名和时间念给医生确认。',
    fn: 'mcp_cancel',
    inputSchema: {
      type: 'object',
      properties: {
        appointment_id: { type: 'string' },
        reason: { type: 'string' },
        idempotency_key: IDEM,
      },
      required: ['appointment_id', 'idempotency_key'],
    },
    args: (a) => ({ p_appointment_id: a.appointment_id, p_reason: a.reason || null, p_idempotency_key: a.idempotency_key }),
    destructive: true,
  },
  {
    name: 'book_appointment',
    description: '医生替病人约一个时间（电话里约的、或从候补名单里约的）。电话要北美 10 位号码。note 是医生自己的备注。',
    fn: 'mcp_book',
    inputSchema: {
      type: 'object',
      properties: {
        kind: { type: 'string', enum: KINDS },
        starts_at: { type: 'string', description: LOCAL_TIME },
        name: { type: 'string' },
        phone: { type: 'string' },
        note: { type: 'string' },
        idempotency_key: IDEM,
      },
      required: ['kind', 'starts_at', 'name', 'phone', 'idempotency_key'],
    },
    args: (a) => ({
      p_kind: a.kind, p_starts_local: a.starts_at, p_name: a.name, p_phone: a.phone,
      p_note: a.note || null, p_idempotency_key: a.idempotency_key,
    }),
  },
  {
    name: 'list_change_requests',
    description: '病人在网上提交、等医生确认的改期和取消申请。',
    fn: 'mcp_change_requests',
    inputSchema: { type: 'object', properties: {} },
    args: () => ({}),
    readOnly: true,
  },
  {
    name: 'decide_change_request',
    description: '同意或拒绝一条病人的改期/取消申请。同意后按申请执行并通知病人；拒绝也会通知病人，原预约不变。',
    fn: 'mcp_decide_change',
    inputSchema: {
      type: 'object',
      properties: {
        request_id: { type: 'string' },
        approve: { type: 'boolean' },
        idempotency_key: IDEM,
      },
      required: ['request_id', 'approve', 'idempotency_key'],
    },
    args: (a) => ({ p_request_id: a.request_id, p_approve: a.approve, p_idempotency_key: a.idempotency_key }),
  },
  {
    name: 'list_waitlist',
    description: '候补名单（还在等的和已经推送过空位的）。',
    fn: 'mcp_waitlist',
    inputSchema: { type: 'object', properties: {} },
    args: () => ({}),
    readOnly: true,
  },
  {
    name: 'remove_from_waitlist',
    description: '把一位病人移出候补名单。',
    fn: 'mcp_remove_from_waitlist',
    inputSchema: { type: 'object', properties: { waitlist_id: { type: 'string' } }, required: ['waitlist_id'] },
    args: (a) => ({ p_waitlist_id: a.waitlist_id }),
  },
  {
    name: 'mark_attendance',
    description: '标记到诊情况。过了时间的预约默认算已到诊，只有病人没来时才需要标 no_show；标错了可以改回 completed。',
    fn: 'mcp_mark_attendance',
    inputSchema: {
      type: 'object',
      properties: {
        appointment_id: { type: 'string' },
        status: { type: 'string', enum: ['completed', 'no_show'] },
      },
      required: ['appointment_id', 'status'],
    },
    args: (a) => ({ p_appointment_id: a.appointment_id, p_status: a.status }),
  },
  {
    name: 'get_summary',
    description: '一段时间的统计和抽成账单：预约数、已到诊、no-show、取消、线上预约占比、候补补位次数、新病人数、按每个到诊 $5 算的费用。默认本周（周一到周日）。',
    fn: 'mcp_summary',
    inputSchema: {
      type: 'object',
      properties: {
        from: { type: 'string', description: 'YYYY-MM-DD，可选' },
        to: { type: 'string', description: 'YYYY-MM-DD，可选' },
      },
    },
    args: (a) => ({ p_from: a.from || null, p_to: a.to || null }),
    readOnly: true,
  },
]

const PUBLIC_TOOLS = TOOLS.map((t) => ({
  name: t.name,
  description: t.description,
  inputSchema: t.inputSchema,
  annotations: {
    readOnlyHint: !!t.readOnly,
    destructiveHint: !!t.destructive,
    idempotentHint: !!t.readOnly || 'idempotency_key' in (t.inputSchema.properties || {}),
    openWorldHint: false,
  },
}))

const INSTRUCTIONS =
  '你是一位中医医生的预约前台。数据都在这个工具里：日程、病人症状报告、封时间、改期、取消、候补和账单。' +
  '先调用 get_context 拿到当地时间和今天日期，再把"明天下午""周五上午"换算成诊所当地时间 YYYY-MM-DDTHH:MM。' +
  'acupuncture=针灸，herbal=开中药，both=针灸+开中药。' +
  '改期、取消、替人预约、处理申请之前，把病人姓名和时间念给医生，等他说"好"再执行。' +
  '每个写操作带一个新的 idempotency_key，重试时用同一个。' +
  '症状和自述是病人自己填的，不是诊断，不要据此给诊断或开方建议。' +
  '跟医生说话时不要提工具名、id 和这些技术细节。'

const rpcResult = (id, result) => Response.json({ jsonrpc: '2.0', id, result })
const rpcError = (id, code, message, status = 200) =>
  Response.json({ jsonrpc: '2.0', id, error: { code, message } }, { status })

const bearerOf = (req) => /^Bearer +(.+)$/i.exec(req.headers.get('authorization') || '')?.[1]?.trim() || ''

async function callDb(fn, body) {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, {
    method: 'POST',
    headers: { apikey: PUBLISHABLE_KEY, 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  })
  const text = await res.text()
  let data = null
  try {
    data = text ? JSON.parse(text) : null
  } catch {
    data = text
  }
  if (!res.ok) {
    const message = (data && data.message) || String(text)
    const code = /^([a-z_]+): /.exec(message)?.[1] || 'db_error'
    return { ok: false, code, message: message.replace(/^[a-z_]+: /, '') }
  }
  return { ok: true, data }
}

export default async function handler(req) {
  if (req.method === 'GET') {
    if ((req.headers.get('accept') || '').includes('text/event-stream')) {
      return new Response('POST JSON-RPC requests to this endpoint.', { status: 405, headers: { Allow: 'POST' } })
    }
    return Response.json({ name: 'zhongyi-booking', transport: 'mcp/streamable-http', tools: TOOLS.map((t) => t.name) })
  }
  if (req.method !== 'POST') return new Response('Method not allowed', { status: 405 })

  let body
  try {
    body = await req.json()
  } catch {
    return rpcError(null, -32700, 'Parse error')
  }
  const { id = null, method, params = {} } = body || {}

  if (typeof method === 'string' && method.startsWith('notifications/')) return new Response(null, { status: 202 })

  if (method === 'initialize') {
    const SPOKEN = ['2024-11-05', '2025-03-26', '2025-06-18']
    const asked = params.protocolVersion
    return rpcResult(id, {
      protocolVersion: SPOKEN.includes(asked) ? asked : '2025-06-18',
      capabilities: { tools: { listChanged: false } },
      serverInfo: { name: 'zhongyi-booking', version: '0.1.0' },
      instructions: INSTRUCTIONS,
    })
  }
  if (method === 'ping') return rpcResult(id, {})
  if (method === 'tools/list') return rpcResult(id, { tools: PUBLIC_TOOLS })

  if (method === 'tools/call') {
    const key = bearerOf(req)
    if (!key) return rpcError(id, -32001, 'Missing connector key (Authorization: Bearer …)', 401)
    const tool = TOOLS.find((t) => t.name === params.name)
    if (!tool) return rpcError(id, -32602, `Unknown tool "${params.name}". Call tools/list.`)
    const args = params.arguments || {}
    const missing = (tool.inputSchema.required || []).filter((k) => args[k] === undefined || args[k] === null || args[k] === '')
    if (missing.length) {
      return rpcResult(id, { isError: true, content: [{ type: 'text', text: `缺少参数：${missing.join(', ')}` }] })
    }
    const r = await callDb(tool.fn, { p_key: key, ...tool.args(args) })
    if (!r.ok && r.code === 'invalid_key') return rpcError(id, -32001, 'Invalid connector key', 401)
    if (!r.ok) {
      return rpcResult(id, {
        isError: true,
        content: [{ type: 'text', text: JSON.stringify({ code: r.code, message: r.message }) }],
      })
    }
    return rpcResult(id, {
      content: [{ type: 'text', text: JSON.stringify(r.data) }],
      structuredContent: Array.isArray(r.data) ? { items: r.data } : r.data,
    })
  }

  if (TOOLS.some((t) => t.name === method)) {
    return rpcError(id, -32601, `"${method}" is a tool. Call it with method "tools/call" and params {"name":"${method}","arguments":{…}}.`)
  }
  return rpcError(id, -32601, 'Method not found. The methods are initialize, tools/list and tools/call.')
}
