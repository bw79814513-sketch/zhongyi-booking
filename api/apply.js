// 医生在 /join 提交开通申请：写进 applications，再发一封邮件通知我们去 /admin 审核。
import { db, json, notify, DbError } from './_lib.js'

export const config = { runtime: 'edge' }

const KIND_ZH = { acupuncture: '针灸', herbal: '开中药' }

export default async function handler(req) {
  if (req.method !== 'POST') return json({ error: 'method' }, 405)
  let b
  try { b = await req.json() } catch { return json({ code: 'bad_request', message: '请求格式不对' }, 400) }
  try {
    const r = await db('public_apply', {
      p_clinic: b.clinic, p_doctor: b.doctor, p_phone: b.phone, p_email: b.email, p_city: b.city || null,
      p_beds: Number.isInteger(b.beds) ? b.beds : null, p_services: Array.isArray(b.services) ? b.services : [],
      p_note: b.note || null, p_language: b.language || 'zh',
    })
    const origin = new URL(req.url).origin
    const emailed = await notify(`新的开通申请：${b.clinic} · ${b.doctor}`, [
      `诊所：${b.clinic}`, `医生：${b.doctor}`, `电话：${b.phone}`, `邮箱：${b.email}`,
      `城市：${b.city || '—'}`, `床位：${b.beds || '—'}`,
      `服务：${(b.services || []).map((k) => KIND_ZH[k] || k).join('、') || '—'}`,
      `备注：${b.note || '—'}`, '', `去审核：${origin}/admin`,
    ].join('\n'))
    return json({ ok: true, application_id: r.application_id, emailed })
  } catch (e) {
    if (e instanceof DbError) return json({ code: e.code, message: e.message }, 400)
    return json({ code: 'network', message: '提交失败，请稍后再试' }, 502)
  }
}
