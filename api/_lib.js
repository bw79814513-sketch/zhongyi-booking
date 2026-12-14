// /api/* 共用：调数据库函数、调 Stripe、发邮件。文件名带下划线，Vercel 不把它当成路由。
//
// 没有 npm（也不想要），Stripe 和 Resend 都直接 fetch 它们的 REST 接口。

export const SUPABASE_URL = process.env.SUPABASE_URL || 'https://fjdoesonldjfihfxpcxn.supabase.co'
const PUBLISHABLE_KEY = process.env.SUPABASE_PUBLISHABLE_KEY || 'sb_publishable_wtrlm0CEQWZTu0Y8uTqWUg_X9cxJsiz'

export const STRIPE_KEY = process.env.STRIPE_SECRET_KEY || ''
export const SERVICE_SECRET = process.env.SERVICE_SECRET || ''
export const NOTIFY_EMAIL = process.env.NOTIFY_EMAIL || 'bw79814513@gmail.com'

export function json(body, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' } })
}

export class DbError extends Error {
  constructor(code, message, status) { super(message); this.code = code; this.status = status }
}

/** 调 public / mcp_ / svc_ 函数。数据库报的 'code: 消息' 拆成 DbError。 */
export async function db(fn, body) {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, {
    method: 'POST',
    headers: { apikey: PUBLISHABLE_KEY, Authorization: `Bearer ${PUBLISHABLE_KEY}`, 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  })
  const text = await res.text()
  const data = text ? JSON.parse(text) : null
  if (!res.ok) {
    const msg = (data && data.message) || `HTTP ${res.status}`
    const m = /^([a-z_]+): (.*)$/s.exec(msg)
    throw new DbError(m ? m[1] : 'db_error', m ? m[2] : msg, res.status)
  }
  return data
}

/** Stripe REST：表单编码，嵌套对象展开成 a[b][c]=… */
function form(obj, prefix = '', out = new URLSearchParams()) {
  for (const [k, v] of Object.entries(obj)) {
    if (v == null) continue
    const key = prefix ? `${prefix}[${k}]` : k
    if (Array.isArray(v)) v.forEach((x, i) => (typeof x === 'object' ? form(x, `${key}[${i}]`, out) : out.append(`${key}[${i}]`, String(x))))
    else if (typeof v === 'object') form(v, key, out)
    else out.append(key, String(v))
  }
  return out
}

export async function stripe(method, path, params, idempotencyKey) {
  const headers = { Authorization: `Bearer ${STRIPE_KEY}` }
  let url = `https://api.stripe.com/v1/${path}`
  let body
  if (method === 'GET') { if (params) url += '?' + form(params) }
  else { body = form(params || {}); headers['Content-Type'] = 'application/x-www-form-urlencoded' }
  if (idempotencyKey) headers['Idempotency-Key'] = idempotencyKey
  const res = await fetch(url, { method, headers, body })
  const data = await res.json()
  if (!res.ok) throw new Error(`stripe ${path}: ${data?.error?.message || res.status}`)
  return data
}

/** Stripe-Signature 头：t=…,v1=…；签名是 HMAC-SHA256(secret, `${t}.${body}`)，5 分钟内有效 */
export async function verifyStripe(rawBody, header, secret) {
  if (!header || !secret) return false
  const parts = Object.fromEntries(header.split(',').map((p) => p.split('=')).filter((p) => p.length === 2).map(([k, v]) => [k, v]))
  const sigs = header.split(',').filter((p) => p.startsWith('v1=')).map((p) => p.slice(3))
  const t = parts.t
  if (!t || !sigs.length || Math.abs(Date.now() / 1000 - Number(t)) > 300) return false
  const k = await crypto.subtle.importKey('raw', new TextEncoder().encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign'])
  const mac = await crypto.subtle.sign('HMAC', k, new TextEncoder().encode(`${t}.${rawBody}`))
  const hex = [...new Uint8Array(mac)].map((b) => b.toString(16).padStart(2, '0')).join('')
  return sigs.some((s) => s.length === hex.length && [...s].reduce((acc, c, i) => acc | (c.charCodeAt(0) ^ hex.charCodeAt(i)), 0) === 0)
}

/** 发一封通知邮件。没配 RESEND_API_KEY 就不发，返回 false；发信失败也不影响主流程。 */
export async function notify(subject, text) {
  const key = process.env.RESEND_API_KEY
  if (!key) return false
  try {
    const res = await fetch('https://api.resend.com/emails', {
      method: 'POST',
      headers: { Authorization: `Bearer ${key}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ from: process.env.NOTIFY_FROM || '在线预约 <onboarding@resend.dev>', to: [NOTIFY_EMAIL], subject, text }),
    })
    return res.ok
  } catch { return false }
}
