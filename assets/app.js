// 共用：配置、中英文案、调数据库函数、日期工具
const CONFIG = window.BOOKING_CONFIG || {}

const I18N = {
  zh: {
    lang_switch: 'English',
    choose_doctor: '选择医生',
    choose_service: '选择服务',
    choose_time: '选择时间',
    symptoms: '哪里不舒服？（可多选）',
    describe: '详细描述（可选）',
    describe_ph: '例如：右肩痛三周，晚上更明显，睡不好',
    consent: '同意把以上症状和描述分享给医生（只有为您看诊的医生能看到，不用于诊断以外的用途）',
    consent_off: '不勾选也可以预约，只是医生看不到您填的症状。',
    your_info: '您的信息',
    name: '姓名',
    phone: '电话',
    phone_ph: '例如 604 555 1234',
    submit: '确认预约',
    minutes: '分钟',
    kind_acupuncture: '针灸', kind_herbal: '开中药', kind_both: '针灸 + 开中药',
    no_slots: '这天已约满或不出诊。',
    join_waitlist: '加入候补名单',
    waitlist_title: '加入候补名单',
    waitlist_desc: '有人取消时，诊所会按排队顺序联系您。',
    preferred_date: '希望的日期（可选）',
    note: '备注（可选）',
    waitlist_submit: '加入候补',
    waitlist_done: '已加入候补名单。有空位时诊所会联系您。',
    booked_title: '预约成功',
    booked_when: '时间',
    booked_save: '请保存下面这个链接，以后改期或取消都用它：',
    copy: '复制链接', copied: '已复制', add_calendar: '加到手机日历（会提前提醒）',
    reminder_note: '请记下预约时间。要改期或取消，打开上面的链接就行。',
    loading: '加载中…',
    not_found: '找不到这家诊所，请检查链接。',
    weekday: ['日', '一', '二', '三', '四', '五', '六'],
    today: '今天', tomorrow: '明天',
    manage_title: '我的预约',
    status_booked: '已预约', status_completed: '已就诊', status_no_show: '未到', status_cancelled: '已取消',
    req_reschedule: '申请改期', req_cancel: '申请取消',
    req_pending_cancel: '已申请取消，等待医生确认。',
    req_pending_reschedule: '已申请改到 {t}，等待医生确认。',
    req_note: '改期和取消都要医生确认后才生效。之后回到这个链接就能看到结果。',
    req_declined: '医生没有同意上次的申请，原预约不变。如有疑问请致电诊所。',
    pick_new_time: '选择新的时间',
    confirm_cancel: '确定要申请取消这个预约吗？',
    send_request: '提交申请',
    call_clinic: '诊所电话',
    err: {
      slot_full: '这个时间刚被约满了，请换一个。', too_soon: '这个时间太近了，请选晚一点的或直接打电话。',
      bad_phone: '请填写 10 位北美电话号码。', bad_name: '请填写姓名。', too_many: '这个电话已经有 2 个未来的预约了，如需更多请联系诊所。',
      not_open: '这个时间不可预约，请换一个。', not_found: '找不到这个预约，请检查链接。', not_booked: '这个预约已经不能修改。',
      network: '网络出错了，请稍后再试。',
    },
  },
  en: {
    lang_switch: '中文',
    choose_doctor: 'Choose a practitioner',
    choose_service: 'Choose a service',
    choose_time: 'Choose a time',
    symptoms: 'What brings you in? (choose any)',
    describe: 'Details (optional)',
    describe_ph: 'e.g. right shoulder pain for three weeks, worse at night',
    consent: 'Share these symptoms and details with the practitioner (only the practitioner treating you can see them).',
    consent_off: 'You can still book without this; the practitioner just won’t see your notes.',
    your_info: 'Your details',
    name: 'Name',
    phone: 'Phone',
    phone_ph: 'e.g. 604 555 1234',
    submit: 'Book appointment',
    minutes: 'min',
    kind_acupuncture: 'Acupuncture', kind_herbal: 'Herbal consult', kind_both: 'Acupuncture + Herbal',
    no_slots: 'No openings on this day.',
    join_waitlist: 'Join the waitlist',
    waitlist_title: 'Join the waitlist',
    waitlist_desc: 'If someone cancels, the clinic will contact people in the order they joined.',
    preferred_date: 'Preferred date (optional)',
    note: 'Note (optional)',
    waitlist_submit: 'Join waitlist',
    waitlist_done: 'You are on the waitlist. The clinic will contact you when a spot opens.',
    booked_title: 'You are booked',
    booked_when: 'Time',
    booked_save: 'Save this link — you will need it to reschedule or cancel:',
    copy: 'Copy link', copied: 'Copied', add_calendar: 'Add to my calendar (with reminders)',
    reminder_note: 'Please note your appointment time. Use the link above to reschedule or cancel.',
    loading: 'Loading…',
    not_found: 'Clinic not found. Please check the link.',
    weekday: ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'],
    today: 'Today', tomorrow: 'Tmrw',
    manage_title: 'My appointment',
    status_booked: 'Booked', status_completed: 'Completed', status_no_show: 'Missed', status_cancelled: 'Cancelled',
    req_reschedule: 'Request a new time', req_cancel: 'Request cancellation',
    req_pending_cancel: 'Cancellation requested — waiting for the practitioner to confirm.',
    req_pending_reschedule: 'Requested a move to {t} — waiting for the practitioner to confirm.',
    req_note: 'Changes take effect once the practitioner confirms. Check back on this link for the result.',
    req_declined: 'The practitioner could not accept your last request; your original time stands. Please call the clinic with questions.',
    pick_new_time: 'Pick a new time',
    confirm_cancel: 'Request to cancel this appointment?',
    send_request: 'Send request',
    call_clinic: 'Clinic phone',
    err: {
      slot_full: 'That time was just taken. Please pick another.', too_soon: 'That time is too soon. Please pick a later one or call us.',
      bad_phone: 'Please enter a 10-digit North American phone number.', bad_name: 'Please enter your name.',
      too_many: 'This phone already has 2 upcoming appointments. Please call the clinic for more.',
      not_open: 'That time is not available. Please pick another.', not_found: 'Appointment not found. Please check the link.',
      not_booked: 'This appointment can no longer be changed.', network: 'Network error. Please try again.',
    },
  },
}

let LANG = (() => {
  try {
    const saved = localStorage.getItem('lang')
    if (saved === 'zh' || saved === 'en') return saved
  } catch {}
  // 目标病人以华人为主，默认中文；页面右上角可切换
  return 'zh'
})()

function t(key) {
  return key.split('.').reduce((o, k) => (o ? o[k] : undefined), I18N[LANG]) ?? key
}
function setLang(l) {
  LANG = l
  try { localStorage.setItem('lang', l) } catch {}
  document.documentElement.lang = l === 'zh' ? 'zh-CN' : 'en'
}

class ApiError extends Error {
  constructor(code, message) { super(message); this.code = code }
}

async function rpc(fn, body) {
  let res
  try {
    res = await fetch(`${CONFIG.supabaseUrl}/rest/v1/rpc/${fn}`, {
      method: 'POST',
      headers: { apikey: CONFIG.publishableKey, 'Content-Type': 'application/json' },
      body: JSON.stringify(body),
    })
  } catch {
    throw new ApiError('network', 'network')
  }
  const text = await res.text()
  const data = text ? JSON.parse(text) : null
  if (!res.ok) {
    const msg = (data && data.message) || ''
    const code = /^([a-z_]+): /.exec(msg)?.[1] || 'network'
    throw new ApiError(code, msg.replace(/^[a-z_]+: /, ''))
  }
  return data
}

function errText(e) {
  return t('err.' + (e.code || 'network')) !== 'err.' + e.code ? t('err.' + e.code) : (e.message || t('err.network'))
}

/** 诊所时区的今天 YYYY-MM-DD */
function todayIn(tz) {
  return new Intl.DateTimeFormat('en-CA', { timeZone: tz, year: 'numeric', month: '2-digit', day: '2-digit' }).format(new Date())
}
function addDays(ymd, n) {
  const [y, m, d] = ymd.split('-').map(Number)
  const dt = new Date(Date.UTC(y, m - 1, d + n))
  return dt.toISOString().slice(0, 10)
}
function weekdayOf(ymd) {
  const [y, m, d] = ymd.split('-').map(Number)
  return new Date(Date.UTC(y, m - 1, d)).getUTCDay()
}
/** '2026-12-18T15:00' → 中文 "12月18日 周五 15:00" / English "Fri, Dec 18 · 15:00" */
function fmtLocal(local) {
  if (!local) return ''
  const [date, time] = local.split('T')
  const [, m, d] = date.split('-').map(Number)
  const wd = t('weekday')[weekdayOf(date)]
  if (LANG === 'zh') return `${m}月${d}日 周${wd} ${time || ''}`.trim()
  const mon = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'][m - 1]
  return `${wd}, ${mon} ${d}${time ? ' · ' + time : ''}`
}
function kindLabel(k) { return t('kind_' + k) }

function h(tag, attrs = {}, ...children) {
  const el = document.createElement(tag)
  for (const [k, v] of Object.entries(attrs || {})) {
    if (v === false || v == null) continue
    if (k === 'class') el.className = v
    else if (k.startsWith('on')) el.addEventListener(k.slice(2), v)
    else if (k === 'html') el.innerHTML = v
    else el.setAttribute(k, v === true ? '' : v)
  }
  for (const c of children.flat()) {
    if (c == null || c === false) continue
    el.append(c instanceof Node ? c : document.createTextNode(String(c)))
  }
  return el
}

/** 日期条 + 时间格子，病人预约和申请改期共用 */
function timePicker({ practitioner, kind, tz, onPick }) {
  const box = h('div')
  const daysEl = h('div', { class: 'days' })
  const timesEl = h('div')
  box.append(daysEl, timesEl)
  const today = todayIn(tz)
  const horizon = Math.min(practitioner.horizon_days || 30, 30)
  const workdays = new Set(practitioner.weekdays || [])
  let pickedDay = null
  let pickedTime = null

  async function loadDay(day) {
    pickedDay = day
    pickedTime = null
    onPick(null)
    ;[...daysEl.children].forEach((b) => b.classList.toggle('on', b.dataset.day === day))
    timesEl.replaceChildren(h('p', { class: 'muted' }, t('loading')))
    try {
      const slots = await rpc('public_slots', { p_practitioner: practitioner.id, p_kind: kind, p_date: day })
      if (pickedDay !== day) return
      if (!slots.length) {
        timesEl.replaceChildren(h('p', { class: 'muted' }, t('no_slots')))
        box.dispatchEvent(new CustomEvent('empty', { detail: day }))
        return
      }
      const grid = h('div', { class: 'times' })
      for (const s of slots) {
        const b = h('button', { class: 'choice', type: 'button', onclick: () => {
          pickedTime = s.starts_at
          ;[...grid.children].forEach((x) => x.classList.toggle('on', x === b))
          onPick({ starts_at: s.starts_at, local: `${day}T${s.time}` })
        } }, s.time)
        grid.append(b)
      }
      timesEl.replaceChildren(grid)
    } catch (e) {
      timesEl.replaceChildren(h('p', { class: 'error' }, errText(e)))
    }
  }

  let first = null
  for (let i = 0; i <= horizon; i++) {
    const day = addDays(today, i)
    const wd = weekdayOf(day)
    if (workdays.size && !workdays.has(wd)) continue
    const label = i === 0 ? t('today') : i === 1 ? t('tomorrow') : (LANG === 'zh' ? '周' : '') + t('weekday')[wd]
    const [, m, d] = day.split('-').map(Number)
    const b = h('button', { class: 'choice day', type: 'button', 'data-day': day, onclick: () => loadDay(day) },
      label, h('small', {}, `${m}/${d}`))
    daysEl.append(b)
    if (!first) first = day
  }
  if (first) loadDay(first)
  else timesEl.replaceChildren(h('p', { class: 'muted' }, t('no_slots')))
  return box
}
