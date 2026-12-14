// 医生在工作台点"绑定银行卡"：建 Stripe customer（第一次），再开一个 setup 模式的 Checkout，
// 卡号只在 Stripe 的页面上填，我们这边从头到尾碰不到。绑完由 webhook 记下卡的品牌和后四位。
import { db, json, stripe, STRIPE_KEY, SERVICE_SECRET, DbError } from './_lib.js'

export const config = { runtime: 'edge' }

export default async function handler(req) {
  if (req.method !== 'POST') return json({ error: 'method' }, 405)
  if (!STRIPE_KEY || !SERVICE_SECRET) return json({ code: 'not_configured', message: '在线扣卡还在开通中，暂时由我们人工对账。' }, 503)
  const auth = req.headers.get('authorization') || ''
  const key = auth.startsWith('Bearer ') ? auth.slice(7).trim() : ''
  try {
    const ctx = await db('mcp_billing_context', { p_key: key })
    if (ctx.is_demo) return json({ code: 'demo', message: '示范诊所不能绑卡。' }, 400)
    let customer = ctx.stripe_customer_id
    if (!customer) {
      const c = await stripe('POST', 'customers', {
        name: `${ctx.clinic} · ${ctx.doctor}`, email: ctx.email || undefined,
        metadata: { practitioner_id: ctx.practitioner_id },
      }, `customer-${ctx.practitioner_id}`)
      customer = c.id
      await db('svc_set_customer', { p_secret: SERVICE_SECRET, p_practitioner: ctx.practitioner_id, p_customer: customer })
    }
    const origin = new URL(req.url).origin
    const s = await stripe('POST', 'checkout/sessions', {
      mode: 'setup', customer, currency: 'cad', payment_method_types: ['card'],
      success_url: `${origin}/doctor?tab=stats&card=ok`, cancel_url: `${origin}/doctor?tab=stats`,
      metadata: { practitioner_id: ctx.practitioner_id },
    })
    return json({ url: s.url })
  } catch (e) {
    if (e instanceof DbError) return json({ code: e.code, message: e.message }, e.code === 'invalid_key' ? 401 : 400)
    return json({ code: 'stripe', message: '暂时连不上 Stripe，请稍后再试。' }, 502)
  }
}
