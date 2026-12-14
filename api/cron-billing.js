// 每月出账和扣款。Vercel cron 调用时会带 Authorization: Bearer $CRON_SECRET。
//
//   ?step=close    每月 1 号：把上个月每位医生的账单锁定成快照（到诊明细 × 单价，不封顶）
//   ?step=invoice  每月 5 号：给已锁定、金额 > 0、绑了卡的账单在 Stripe 开发票并自动扣卡
//
// 中间留 4 天，是给医生在工作台核对明细、把没来的标成"没来"的时间——标了之后我们在 /admin 重新出账即可。
// 没绑卡的不扣，留在 /admin 里人工跟进。
import { db, json, stripe, STRIPE_KEY, SERVICE_SECRET } from './_lib.js'

export const config = { runtime: 'edge' }

/** 温哥华时间的"上个月 1 号" */
function lastMonth() {
  const [y, m] = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Vancouver', year: 'numeric', month: '2-digit' })
    .format(new Date()).split('-').map(Number)
  const d = new Date(Date.UTC(y, m - 2, 1))
  return d.toISOString().slice(0, 10)
}

export default async function handler(req) {
  if (!process.env.CRON_SECRET || req.headers.get('authorization') !== `Bearer ${process.env.CRON_SECRET}`) {
    return json({ error: 'unauthorized' }, 401)
  }
  if (!SERVICE_SECRET) return json({ error: 'SERVICE_SECRET not set' }, 500)
  const url = new URL(req.url)
  const step = url.searchParams.get('step')
  const month = url.searchParams.get('month') || lastMonth()
  const svc = (fn, args) => db(fn, { p_secret: SERVICE_SECRET, ...args })

  if (step === 'close') {
    const rows = await svc('svc_close_month', { p_month: month })
    return json({ step, month, statements: rows.length, total_cad: rows.reduce((s, r) => s + Number(r.amount_cad), 0) })
  }

  if (step === 'invoice') {
    if (!STRIPE_KEY) return json({ step, month, skipped: 'STRIPE_SECRET_KEY not set' })
    const due = await svc('svc_statements_to_invoice', { p_month: month })
    const results = []
    for (const s of due) {
      try {
        const ym = s.month.slice(0, 7)
        const inv = await stripe('POST', 'invoices', {
          customer: s.customer, currency: 'cad', collection_method: 'charge_automatically', auto_advance: true,
          pending_invoice_items_behavior: 'exclude', description: `在线预约服务费 ${ym}`,
          metadata: { statement_id: s.statement_id },
        }, `invoice-${s.statement_id}`)
        await stripe('POST', 'invoiceitems', {
          customer: s.customer, invoice: inv.id, currency: 'cad', amount: Math.round(Number(s.amount_cad) * 100),
          description: `${ym} 已到诊 ${s.billable} 个 × $${Number(s.fee_per_visit_cad).toFixed(2)}`,
        }, `item-${s.statement_id}`)
        await stripe('POST', `invoices/${inv.id}/finalize`, { auto_advance: true }, `finalize-${s.statement_id}`)
        await svc('svc_mark_invoiced', { p_statement: s.statement_id, p_invoice: inv.id })
        results.push({ statement_id: s.statement_id, invoice: inv.id })
      } catch (e) {
        results.push({ statement_id: s.statement_id, error: String(e.message || e) })
      }
    }
    return json({ step, month, due: due.length, results })
  }

  return json({ error: 'step must be close or invoice' }, 400)
}
