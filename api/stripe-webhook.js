// Stripe 回调。只认签名对得上的请求；处理三件事：
//   checkout.session.completed（setup）→ 把这张卡设成默认付款方式，记下品牌和后四位
//   invoice.paid                         → 月结单标记已收
//   invoice.payment_failed               → 月结单标记扣款失败（Stripe 自己会按设置重试）
// 其余事件回 200 但什么都不做——回包里写明 ignored，免得在 Stripe 后台看到 200 就以为处理了。
import { db, json, stripe, verifyStripe, SERVICE_SECRET } from './_lib.js'

export const config = { runtime: 'edge' }

export default async function handler(req) {
  if (req.method !== 'POST') return json({ error: 'method' }, 405)
  const raw = await req.text()
  if (!(await verifyStripe(raw, req.headers.get('stripe-signature'), process.env.STRIPE_WEBHOOK_SECRET))) {
    return json({ error: 'bad_signature' }, 400)
  }
  const ev = JSON.parse(raw)
  const o = ev.data?.object || {}
  const svc = (fn, args) => db(fn, { p_secret: SERVICE_SECRET, ...args })

  if (ev.type === 'checkout.session.completed' && o.mode === 'setup' && o.setup_intent) {
    const si = await stripe('GET', `setup_intents/${o.setup_intent}`, { expand: ['payment_method'] })
    const pm = si.payment_method
    await stripe('POST', `customers/${o.customer}`, { invoice_settings: { default_payment_method: pm.id } })
    await svc('svc_set_card', { p_customer: o.customer, p_brand: pm.card?.brand || 'card', p_last4: pm.card?.last4 || '????' })
    return json({ handled: ev.type })
  }
  if (ev.type === 'invoice.paid' || ev.type === 'invoice.payment_failed') {
    await svc('svc_invoice_status', { p_invoice: o.id, p_status: ev.type === 'invoice.paid' ? 'paid' : 'failed' })
    return json({ handled: ev.type })
  }
  return json({ ignored: ev.type })
}
