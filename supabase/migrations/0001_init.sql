-- 在线预约 · 中医预约系统 · 初始结构
--
-- 安全模型：所有表开 RLS 且不写任何 policy，匿名和登录用户都直接读不到任何一行。
-- 唯一的入口是下面的 security definer 函数：
--   public_*  病人端网站用，只按诊所 slug / 预约管理 token 读写，绝不返回别的病人
--   mcp_*     Muse 和网页版今日名单用，第一个参数是医生的 connector key，
--             函数内部用 key 的哈希解析出医生，之后每条查询都带这个医生的 id
--   admin_*   只给我们自己在 SQL 里用（上门开通时铸 key），匿名不可执行
-- 这样 Vercel 上不需要放 service role key，前端拿到的只有公开的 publishable key。

create extension if not exists pgcrypto with schema extensions;

-- ── 诊所与医生 ──────────────────────────────────────────────────────────

create table clinics (
  id uuid primary key default gen_random_uuid(),
  slug text not null unique check (slug ~ '^[a-z0-9-]{2,40}$'),
  name_zh text not null,
  name_en text not null,
  timezone text not null default 'America/Vancouver',
  phone text,
  address text,
  created_at timestamptz not null default now()
);

create table practitioners (
  id uuid primary key default gen_random_uuid(),
  clinic_id uuid not null references clinics(id) on delete cascade,
  name_zh text not null,
  name_en text not null,
  -- 同一时刻最多接几位：针灸留针时医生可以去看下一位，所以按床位 / 房间数放，不是 1 对 1
  capacity int not null default 2 check (capacity between 1 and 20),
  slot_minutes int not null default 30 check (slot_minutes in (15, 20, 30, 60)),
  booking_horizon_days int not null default 30 check (booking_horizon_days between 1 and 120),
  -- 病人至少提前多少分钟才能在网上约
  min_lead_minutes int not null default 60 check (min_lead_minutes between 0 and 2880),
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create type service_kind as enum ('acupuncture', 'herbal', 'both');

create table services (
  id uuid primary key default gen_random_uuid(),
  practitioner_id uuid not null references practitioners(id) on delete cascade,
  kind service_kind not null,
  duration_minutes int not null check (duration_minutes between 10 and 240),
  active boolean not null default true,
  unique (practitioner_id, kind)
);

-- 每周固定出诊时间（诊所当地时间）。weekday: 0 = 周日 … 6 = 周六
create table working_hours (
  id uuid primary key default gen_random_uuid(),
  practitioner_id uuid not null references practitioners(id) on delete cascade,
  weekday smallint not null check (weekday between 0 and 6),
  start_time time not null,
  end_time time not null,
  check (end_time > start_time)
);

-- 封掉的时间（"明天下午 3 点以后不接诊"）
create table time_blocks (
  id uuid primary key default gen_random_uuid(),
  practitioner_id uuid not null references practitioners(id) on delete cascade,
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  reason text,
  created_via text not null default 'muse' check (created_via in ('muse', 'web', 'admin')),
  created_at timestamptz not null default now(),
  check (ends_at > starts_at)
);
create index time_blocks_window on time_blocks (practitioner_id, starts_at, ends_at);

-- 症状清单，按针灸 / 中药分开。'both' 取两者并集。
-- 以后医生想改清单，改这张表即可，不用改代码。
create table symptom_options (
  kind service_kind not null check (kind <> 'both'),
  code text not null,
  label_zh text not null,
  label_en text not null,
  sort int not null default 0,
  primary key (kind, code)
);

-- ── 病人与预约 ──────────────────────────────────────────────────────────

create table patients (
  id uuid primary key default gen_random_uuid(),
  -- 病人挂在医生名下：每位医生只看自己的病人
  practitioner_id uuid not null references practitioners(id) on delete cascade,
  name text not null check (length(name) between 1 and 60),
  phone text not null check (phone ~ '^[0-9]{10,11}$'),
  language text not null default 'zh' check (language in ('zh', 'en')),
  created_at timestamptz not null default now(),
  unique (practitioner_id, phone)
);

create type appointment_status as enum ('booked', 'completed', 'no_show', 'cancelled');

create table appointments (
  id uuid primary key default gen_random_uuid(),
  practitioner_id uuid not null references practitioners(id) on delete cascade,
  patient_id uuid not null references patients(id) on delete cascade,
  service_id uuid not null references services(id),
  kind service_kind not null,
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  status appointment_status not null default 'booked',
  -- 病人勾选同意分享才会存；不同意就不存症状，不是存了不给看
  consent_share boolean not null default false,
  symptoms text[] not null default '{}',
  description text check (description is null or length(description) <= 1000),
  first_visit boolean not null default false,
  manage_token_hash text unique,
  source text not null check (source in ('web', 'muse', 'doctor_web')),
  from_waitlist boolean not null default false,
  cancel_reason text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (ends_at > starts_at)
);
create index appointments_window on appointments (practitioner_id, starts_at);
create index appointments_patient on appointments (patient_id);

-- 病人自助改期 / 取消：先经医生确认，再通知病人
create table change_requests (
  id uuid primary key default gen_random_uuid(),
  appointment_id uuid not null references appointments(id) on delete cascade,
  kind text not null check (kind in ('cancel', 'reschedule')),
  new_starts_at timestamptz,
  status text not null default 'pending' check (status in ('pending', 'approved', 'declined', 'withdrawn')),
  requested_at timestamptz not null default now(),
  decided_at timestamptz,
  check ((kind = 'reschedule') = (new_starts_at is not null))
);
create unique index change_requests_one_pending on change_requests (appointment_id) where status = 'pending';

create table waitlist (
  id uuid primary key default gen_random_uuid(),
  practitioner_id uuid not null references practitioners(id) on delete cascade,
  kind service_kind not null,
  name text not null check (length(name) between 1 and 60),
  phone text not null check (phone ~ '^[0-9]{10,11}$'),
  language text not null default 'zh' check (language in ('zh', 'en')),
  preferred_date date,
  note text check (note is null or length(note) <= 300),
  status text not null default 'waiting' check (status in ('waiting', 'offered', 'booked', 'removed')),
  created_at timestamptz not null default now(),
  offered_at timestamptz
);
create index waitlist_open on waitlist (practitioner_id, status);

-- 要发给病人的消息。提醒渠道（短信 / 微信 / 邮件）还没定，所以先全部落在这张表里，
-- status = 'pending' 就是"还没发出去"。接上发送服务之前，没有任何消息真的到达病人。
create table notifications (
  id uuid primary key default gen_random_uuid(),
  practitioner_id uuid not null references practitioners(id) on delete cascade,
  appointment_id uuid references appointments(id) on delete cascade,
  waitlist_id uuid references waitlist(id) on delete cascade,
  to_phone text not null,
  language text not null default 'zh',
  template text not null,
  payload jsonb not null default '{}',
  status text not null default 'pending' check (status in ('pending', 'sent', 'failed', 'skipped')),
  created_at timestamptz not null default now(),
  sent_at timestamptz
);
create index notifications_pending on notifications (status, created_at);

-- ── Muse 连接 ───────────────────────────────────────────────────────────

-- 只存哈希。明文只在开通时显示一次，丢了就重新铸一把，旧的吊销。
create table connector_keys (
  id uuid primary key default gen_random_uuid(),
  practitioner_id uuid not null references practitioners(id) on delete cascade,
  label text not null check (length(label) between 1 and 60),
  key_hash text not null unique,
  key_prefix text not null check (length(key_prefix) <= 16),
  last_used_at timestamptz,
  revoked_at timestamptz,
  created_at timestamptz not null default now()
);

-- 写操作的幂等记录：agent 会重试，同一个 idempotency_key 第二次来直接返回第一次的结果
create table connector_writes (
  practitioner_id uuid not null references practitioners(id) on delete cascade,
  idempotency_key text not null check (length(idempotency_key) between 1 and 128),
  tool text not null,
  result jsonb not null,
  created_at timestamptz not null default now(),
  primary key (practitioner_id, idempotency_key)
);

-- 所有表：RLS 开启、没有 policy、对 anon / authenticated 不授任何表权限
do $$
declare t text;
begin
  foreach t in array array['clinics','practitioners','services','working_hours','time_blocks','symptom_options',
    'patients','appointments','change_requests','waitlist','notifications','connector_keys','connector_writes']
  loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke all on table %I from anon, authenticated', t);
  end loop;
end $$;

-- ── 内部工具函数（匿名不可执行）──────────────────────────────────────────

create function _err(p_code text, p_message text) returns void
language plpgsql as $$
begin
  -- message 用 "code: 说明" 的形状，前端和 MCP 都按冒号前的 code 分支
  raise exception '%: %', p_code, p_message using errcode = 'P0001';
end $$;

create function _phone(p_raw text) returns text
language plpgsql immutable as $$
declare d text := regexp_replace(coalesce(p_raw, ''), '[^0-9]', '', 'g');
begin
  if length(d) = 11 and left(d, 1) = '1' then d := substr(d, 2); end if;
  if length(d) <> 10 then perform _err('bad_phone', '请填写 10 位北美电话号码'); end if;
  return d;
end $$;

create function _tz(p_practitioner uuid) returns text
language sql stable security definer set search_path = public as $$
  select c.timezone from practitioners p join clinics c on c.id = p.clinic_id where p.id = p_practitioner
$$;

-- 诊所当地时间文本（'2026-12-18T15:00' / '2026-12-18 15:00'）转成时间点
create function _local_to_ts(p_practitioner uuid, p_local text) returns timestamptz
language plpgsql stable security definer set search_path = public as $$
begin
  if p_local is null or p_local !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}' then
    perform _err('bad_time', '时间格式应为诊所当地时间 YYYY-MM-DDTHH:MM');
  end if;
  return (replace(left(p_local, 16), 'T', ' ')::timestamp) at time zone _tz(p_practitioner);
end $$;

create function _local_text(p_practitioner uuid, p_ts timestamptz) returns text
language sql stable security definer set search_path = public as $$
  select to_char(p_ts at time zone _tz(p_practitioner), 'YYYY-MM-DD"T"HH24:MI')
$$;

create function _today(p_practitioner uuid) returns date
language sql stable security definer set search_path = public as $$
  select (now() at time zone _tz(p_practitioner))::date
$$;

-- 某个时间窗是否在出诊时间内、且没被封
create function _slot_is_open(p_practitioner uuid, p_starts timestamptz, p_ends timestamptz) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare
  tz text := _tz(p_practitioner);
  ls timestamp := p_starts at time zone tz;
  le timestamp := p_ends at time zone tz;
begin
  if ls::date <> (le - interval '1 second')::date then return false; end if;
  if not exists (
    select 1 from working_hours wh
    where wh.practitioner_id = p_practitioner
      and wh.weekday = extract(dow from ls)
      and ls::time >= wh.start_time
      and le::time <= wh.end_time
      and le::date = ls::date
  ) then return false; end if;
  if exists (
    select 1 from time_blocks b
    where b.practitioner_id = p_practitioner and b.starts_at < p_ends and b.ends_at > p_starts
  ) then return false; end if;
  return true;
end $$;

-- 这个时间窗还剩几个位置（按床位数减去重叠的已约预约，可排除某一条自己）
create function _remaining(p_practitioner uuid, p_starts timestamptz, p_ends timestamptz, p_exclude uuid default null)
returns int
language sql stable security definer set search_path = public as $$
  select p.capacity - (
    select count(*)::int from appointments a
    where a.practitioner_id = p_practitioner and a.status = 'booked'
      and a.starts_at < p_ends and a.ends_at > p_starts
      and (p_exclude is null or a.id <> p_exclude)
  )
  from practitioners p where p.id = p_practitioner
$$;

create function _duration(p_practitioner uuid, p_kind service_kind) returns int
language plpgsql stable security definer set search_path = public as $$
declare d int;
begin
  select duration_minutes into d from services where practitioner_id = p_practitioner and kind = p_kind and active;
  if d is null then perform _err('no_service', '这位医生没有开这项服务'); end if;
  return d;
end $$;

-- 某天某项服务的所有起始时间及剩余位置（不看提前量，不过滤满的）
create function _day_slots(p_practitioner uuid, p_kind service_kind, p_date date)
returns table (starts_at timestamptz, remaining int)
language plpgsql stable security definer set search_path = public as $$
declare
  tz text := _tz(p_practitioner);
  dur interval := make_interval(mins => _duration(p_practitioner, p_kind));
  step interval;
begin
  select make_interval(mins => slot_minutes) into step from practitioners where id = p_practitioner;
  return query
    select s, _remaining(p_practitioner, s, s + dur)
    from working_hours wh,
      generate_series((p_date + wh.start_time) at time zone tz, ((p_date + wh.end_time) at time zone tz) - dur, step) s
    where wh.practitioner_id = p_practitioner
      and wh.weekday = extract(dow from p_date)
      and not exists (
        select 1 from time_blocks b
        where b.practitioner_id = p_practitioner and b.starts_at < s + dur and b.ends_at > s
      )
    order by 1;
end $$;

create function _symptom_labels(p_codes text[]) returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(distinct label_zh), '{}') from symptom_options where code = any(p_codes)
$$;

create function _notify(p_practitioner uuid, p_appointment uuid, p_waitlist uuid, p_phone text, p_language text,
  p_template text, p_payload jsonb) returns void
language sql security definer set search_path = public as $$
  insert into notifications (practitioner_id, appointment_id, waitlist_id, to_phone, language, template, payload)
  values (p_practitioner, p_appointment, p_waitlist, p_phone, coalesce(p_language, 'zh'), p_template, coalesce(p_payload, '{}'))
$$;

create function _practitioner_for_key(p_key text) returns uuid
language plpgsql security definer set search_path = public, extensions as $$
declare k record;
begin
  if p_key is null or length(p_key) < 20 then perform _err('invalid_key', 'connector key 无效'); end if;
  select id, practitioner_id into k from connector_keys
  where key_hash = encode(extensions.digest(p_key, 'sha256'), 'hex') and revoked_at is null;
  if k.id is null then perform _err('invalid_key', 'connector key 无效'); end if;
  update connector_keys set last_used_at = now() where id = k.id;
  return k.practitioner_id;
end $$;

create function _idem_get(p_practitioner uuid, p_idem text) returns jsonb
language sql stable security definer set search_path = public as $$
  select result || '{"replayed": true}'::jsonb from connector_writes
  where practitioner_id = p_practitioner and idempotency_key = p_idem
$$;

create function _idem_put(p_practitioner uuid, p_idem text, p_tool text, p_result jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if p_idem is not null then
    insert into connector_writes (practitioner_id, idempotency_key, tool, result)
    values (p_practitioner, p_idem, p_tool, p_result) on conflict do nothing;
  end if;
  return p_result;
end $$;

create function _appointment_json(p_id uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'appointment_id', a.id,
    'starts_local', _local_text(a.practitioner_id, a.starts_at),
    'ends_local', _local_text(a.practitioner_id, a.ends_at),
    'kind', a.kind,
    'status', case when a.status = 'booked' and a.ends_at < now() then 'completed' else a.status::text end,
    'patient_name', pt.name,
    'patient_phone', pt.phone,
    'first_visit', a.first_visit,
    'symptoms', case when a.consent_share then to_jsonb(_symptom_labels(a.symptoms)) else '[]'::jsonb end,
    'description', case when a.consent_share then a.description end,
    'consent_share', a.consent_share,
    'source', a.source,
    'from_waitlist', a.from_waitlist
  )
  from appointments a join patients pt on pt.id = a.patient_id where a.id = p_id
$$;

-- 取消之后把空出来的位置推给候补：同项目、没指定日期或指定的就是这天，按排队先后取前 3 位。
-- 通知里带预约链接，谁先约上算谁的。
create function _offer_waitlist(p_practitioner uuid, p_kind service_kind, p_starts timestamptz) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  local_day date := (p_starts at time zone _tz(p_practitioner))::date;
  offered jsonb := '[]';
  w record;
begin
  for w in
    select * from waitlist
    where practitioner_id = p_practitioner and status = 'waiting'
      and (kind = p_kind or kind = 'both' or p_kind = 'both')
      and (preferred_date is null or preferred_date = local_day)
    order by created_at limit 3
  loop
    update waitlist set status = 'offered', offered_at = now() where id = w.id;
    perform _notify(p_practitioner, null, w.id, w.phone, w.language, 'waitlist_offer',
      jsonb_build_object('starts_local', _local_text(p_practitioner, p_starts), 'kind', p_kind));
    offered := offered || jsonb_build_object('waitlist_id', w.id, 'name', w.name, 'phone', w.phone);
  end loop;
  return offered;
end $$;

-- 取消一条预约（医生侧调用；病人侧走 change_requests）
create function _cancel(p_appointment uuid, p_reason text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a record; pt record; offered jsonb;
begin
  select * into a from appointments where id = p_appointment for update;
  if a.status <> 'booked' then perform _err('not_booked', '这条预约已经不是待就诊状态'); end if;
  update appointments set status = 'cancelled', cancel_reason = p_reason, updated_at = now() where id = a.id;
  update change_requests set status = 'withdrawn', decided_at = now() where appointment_id = a.id and status = 'pending';
  select * into pt from patients where id = a.patient_id;
  perform _notify(a.practitioner_id, a.id, null, pt.phone, pt.language, 'cancelled',
    jsonb_build_object('starts_local', _local_text(a.practitioner_id, a.starts_at), 'reason', p_reason));
  offered := case when a.starts_at > now() then _offer_waitlist(a.practitioner_id, a.kind, a.starts_at) else '[]'::jsonb end;
  return jsonb_build_object('cancelled', _appointment_json(a.id), 'waitlist_offered', offered);
end $$;

-- 改期（医生侧，或医生批准了病人的申请）
create function _move(p_appointment uuid, p_new_starts timestamptz) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a record; pt record; new_ends timestamptz; old_local text;
begin
  select * into a from appointments where id = p_appointment for update;
  if a.status <> 'booked' then perform _err('not_booked', '这条预约已经不是待就诊状态'); end if;
  perform pg_advisory_xact_lock(hashtext(a.practitioner_id::text));
  new_ends := p_new_starts + (a.ends_at - a.starts_at);
  if p_new_starts < now() then perform _err('in_past', '不能改到过去的时间'); end if;
  if not _slot_is_open(a.practitioner_id, p_new_starts, new_ends) then
    perform _err('not_open', '这个时间不在出诊时间内，或已被封');
  end if;
  if _remaining(a.practitioner_id, p_new_starts, new_ends, a.id) <= 0 then
    perform _err('slot_full', '这个时间床位已满');
  end if;
  old_local := _local_text(a.practitioner_id, a.starts_at);
  update appointments set starts_at = p_new_starts, ends_at = new_ends, updated_at = now() where id = a.id;
  update change_requests set status = 'withdrawn', decided_at = now() where appointment_id = a.id and status = 'pending';
  select * into pt from patients where id = a.patient_id;
  perform _notify(a.practitioner_id, a.id, null, pt.phone, pt.language, 'rescheduled',
    jsonb_build_object('from_local', old_local, 'to_local', _local_text(a.practitioner_id, p_new_starts)));
  -- 原来的位置空出来了，也推给候补
  return jsonb_build_object('moved', _appointment_json(a.id), 'from_local', old_local,
    'waitlist_offered', case when a.starts_at > now() then _offer_waitlist(a.practitioner_id, a.kind, a.starts_at) else '[]'::jsonb end);
end $$;

-- 新建一条预约（病人网站、医生经 Muse 帮人约、从候补约，都走这里）
create function _book(p_practitioner uuid, p_kind service_kind, p_starts timestamptz, p_name text, p_phone text,
  p_language text, p_symptoms text[], p_description text, p_consent boolean, p_source text, p_check_lead boolean)
returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  pr record;
  svc record;
  ends timestamptz;
  v_phone text := _phone(p_phone);
  pt_id uuid;
  appt_id uuid;
  token text := encode(extensions.gen_random_bytes(24), 'hex');
  allowed text[];
  is_first boolean;
  wl record;
begin
  select * into pr from practitioners where id = p_practitioner and active;
  if pr.id is null then perform _err('no_practitioner', '找不到这位医生'); end if;
  select * into svc from services where practitioner_id = p_practitioner and kind = p_kind and active;
  if svc.id is null then perform _err('no_service', '这位医生没有开这项服务'); end if;
  if p_name is null or length(trim(p_name)) = 0 or length(trim(p_name)) > 60 then
    perform _err('bad_name', '请填写姓名');
  end if;

  perform pg_advisory_xact_lock(hashtext(p_practitioner::text));

  ends := p_starts + make_interval(mins => svc.duration_minutes);
  if p_check_lead then
    if p_starts < now() + make_interval(mins => pr.min_lead_minutes) then
      perform _err('too_soon', '这个时间太近了，请选晚一点的时间或直接打电话');
    end if;
    if p_starts > now() + make_interval(days => pr.booking_horizon_days) then
      perform _err('too_far', '只能预约 ' || pr.booking_horizon_days || ' 天以内');
    end if;
    -- 网上只能约在时间格子上
    if not exists (select 1 from _day_slots(p_practitioner, p_kind, (p_starts at time zone _tz(p_practitioner))::date) s
                   where s.starts_at = p_starts) then
      perform _err('not_open', '这个时间不可预约');
    end if;
  elsif p_starts < now() then
    perform _err('in_past', '不能约在过去的时间');
  end if;
  if not _slot_is_open(p_practitioner, p_starts, ends) then perform _err('not_open', '这个时间不可预约'); end if;
  if _remaining(p_practitioner, p_starts, ends) <= 0 then perform _err('slot_full', '这个时间刚被约满了，请换一个'); end if;

  -- 症状只收清单里有的代码；不同意分享就一条都不存
  select array_agg(code) into allowed from symptom_options
  where kind = p_kind or (p_kind = 'both' and kind in ('acupuncture', 'herbal'));
  if not coalesce(p_consent, false) then
    p_symptoms := '{}'; p_description := null;
  else
    p_symptoms := array(select distinct x from unnest(coalesce(p_symptoms, '{}')) x where x = any(allowed));
    p_description := nullif(left(trim(coalesce(p_description, '')), 1000), '');
  end if;

  insert into patients (practitioner_id, name, phone, language)
  values (p_practitioner, trim(p_name), v_phone, coalesce(nullif(p_language, ''), 'zh'))
  on conflict (practitioner_id, phone) do update set name = excluded.name, language = excluded.language
  returning id into pt_id;

  if p_source = 'web' and (select count(*) from appointments
      where patient_id = pt_id and status = 'booked' and starts_at > now()) >= 2 then
    perform _err('too_many', '这个电话已经有 2 个未来的预约了，如需更多请联系诊所');
  end if;

  is_first := not exists (select 1 from appointments where patient_id = pt_id and status in ('booked', 'completed'));

  select * into wl from waitlist
  where practitioner_id = p_practitioner and waitlist.phone = v_phone and status in ('waiting', 'offered')
  order by created_at limit 1;

  insert into appointments (practitioner_id, patient_id, service_id, kind, starts_at, ends_at, consent_share,
    symptoms, description, first_visit, manage_token_hash, source, from_waitlist)
  values (p_practitioner, pt_id, svc.id, p_kind, p_starts, ends, coalesce(p_consent, false), p_symptoms, p_description,
    is_first, encode(extensions.digest(token, 'sha256'), 'hex'), p_source, wl.id is not null and wl.status = 'offered')
  returning id into appt_id;

  if wl.id is not null then update waitlist set status = 'booked' where id = wl.id; end if;

  perform _notify(p_practitioner, appt_id, null, v_phone, coalesce(nullif(p_language, ''), 'zh'), 'booking_confirmed',
    jsonb_build_object('starts_local', _local_text(p_practitioner, p_starts), 'kind', p_kind, 'manage_token', token));
  -- 前一天的提醒：先排进发件箱，接上发送服务后按 send_after 发
  perform _notify(p_practitioner, appt_id, null, v_phone, coalesce(nullif(p_language, ''), 'zh'), 'reminder',
    jsonb_build_object('starts_local', _local_text(p_practitioner, p_starts), 'kind', p_kind,
      'send_after', p_starts - interval '24 hours'));

  return _appointment_json(appt_id) || jsonb_build_object('manage_token', token);
end $$;

-- ── 病人端（匿名可执行）──────────────────────────────────────────────────

create function public_clinic(p_slug text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'clinic', jsonb_build_object('slug', c.slug, 'name_zh', c.name_zh, 'name_en', c.name_en,
      'phone', c.phone, 'address', c.address, 'timezone', c.timezone),
    'practitioners', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', p.id, 'name_zh', p.name_zh, 'name_en', p.name_en, 'horizon_days', p.booking_horizon_days,
        'services', coalesce((select jsonb_agg(jsonb_build_object('kind', s.kind, 'duration_minutes', s.duration_minutes)
                               order by s.kind) from services s where s.practitioner_id = p.id and s.active), '[]'),
        'weekdays', coalesce((select jsonb_agg(distinct wh.weekday) from working_hours wh where wh.practitioner_id = p.id), '[]')
      ) order by p.created_at)
      from practitioners p where p.clinic_id = c.id and p.active), '[]'),
    'symptoms', coalesce((select jsonb_agg(jsonb_build_object('kind', kind, 'code', code, 'zh', label_zh, 'en', label_en)
                          order by kind, sort) from symptom_options), '[]')
  )
  from clinics c where c.slug = p_slug
$$;

create function public_slots(p_practitioner uuid, p_kind service_kind, p_date date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare pr record;
begin
  select * into pr from practitioners where id = p_practitioner and active;
  if pr.id is null then return '[]'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('starts_at', s.starts_at, 'time', to_char(s.starts_at at time zone _tz(p_practitioner), 'HH24:MI'),
      'remaining', s.remaining) order by s.starts_at)
    from _day_slots(p_practitioner, p_kind, p_date) s
    where s.remaining > 0
      and s.starts_at >= now() + make_interval(mins => pr.min_lead_minutes)
      and s.starts_at <= now() + make_interval(days => pr.booking_horizon_days)
  ), '[]');
end $$;

create function public_book(p_practitioner uuid, p_kind service_kind, p_starts_at timestamptz, p_name text, p_phone text,
  p_language text, p_symptoms text[], p_description text, p_consent boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r jsonb;
begin
  r := _book(p_practitioner, p_kind, p_starts_at, p_name, p_phone, p_language, p_symptoms, p_description, p_consent, 'web', true);
  -- 病人端只回他自己需要的，不回电话
  return jsonb_build_object('appointment_id', r->'appointment_id', 'starts_local', r->'starts_local', 'kind', r->'kind',
    'manage_token', r->'manage_token');
end $$;

create function _appt_by_token(p_token text) returns uuid
language sql stable security definer set search_path = public, extensions as $$
  select id from appointments where manage_token_hash = encode(extensions.digest(coalesce(p_token, ''), 'sha256'), 'hex')
$$;

create function public_appointment(p_token text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_id uuid := _appt_by_token(p_token); a record; c record; pr record;
begin
  if v_id is null then perform _err('not_found', '找不到这个预约'); end if;
  select * into a from appointments where appointments.id = v_id;
  select * into pr from practitioners where practitioners.id = a.practitioner_id;
  select * into c from clinics where clinics.id = pr.clinic_id;
  return jsonb_build_object(
    'starts_local', _local_text(a.practitioner_id, a.starts_at),
    'kind', a.kind,
    'status', a.status,
    'practitioner', jsonb_build_object('id', pr.id, 'name_zh', pr.name_zh, 'name_en', pr.name_en, 'horizon_days', pr.booking_horizon_days,
      'weekdays', coalesce((select jsonb_agg(distinct wh.weekday) from working_hours wh where wh.practitioner_id = pr.id), '[]')),
    'clinic', jsonb_build_object('slug', c.slug, 'name_zh', c.name_zh, 'name_en', c.name_en, 'phone', c.phone, 'address', c.address, 'timezone', c.timezone),
    'pending_request', (select jsonb_build_object('kind', cr.kind, 'new_starts_local', _local_text(a.practitioner_id, cr.new_starts_at))
                        from change_requests cr where cr.appointment_id = a.id and cr.status = 'pending'),
    'last_decision', (select jsonb_build_object('kind', cr.kind, 'status', cr.status) from change_requests cr
                      where cr.appointment_id = a.id and cr.status in ('approved', 'declined') order by cr.decided_at desc limit 1)
  );
end $$;

create function public_request_change(p_token text, p_kind text, p_new_starts_at timestamptz) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_id uuid := _appt_by_token(p_token); a record;
begin
  if v_id is null then perform _err('not_found', '找不到这个预约'); end if;
  select * into a from appointments where appointments.id = v_id;
  if a.status <> 'booked' or a.starts_at < now() then perform _err('not_booked', '这个预约已经不能修改'); end if;
  if p_kind not in ('cancel', 'reschedule') then perform _err('bad_kind', '只能申请取消或改期'); end if;
  if p_kind = 'reschedule' then
    if p_new_starts_at is null or p_new_starts_at < now() then perform _err('bad_time', '请选择新的时间'); end if;
    if not exists (select 1 from _day_slots(a.practitioner_id, a.kind, (p_new_starts_at at time zone _tz(a.practitioner_id))::date) s
                   where s.starts_at = p_new_starts_at and s.remaining > 0) then
      perform _err('slot_full', '这个时间不可预约，请换一个');
    end if;
  end if;
  update change_requests set status = 'withdrawn', decided_at = now() where appointment_id = a.id and status = 'pending';
  insert into change_requests (appointment_id, kind, new_starts_at)
  values (a.id, p_kind, case when p_kind = 'reschedule' then p_new_starts_at end);
  return public_appointment(p_token);
end $$;

create function public_join_waitlist(p_practitioner uuid, p_kind service_kind, p_name text, p_phone text,
  p_language text, p_preferred_date date, p_note text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_phone text := _phone(p_phone); wid uuid;
begin
  if not exists (select 1 from practitioners where id = p_practitioner and active) then
    perform _err('no_practitioner', '找不到这位医生');
  end if;
  if p_name is null or length(trim(p_name)) = 0 then perform _err('bad_name', '请填写姓名'); end if;
  if (select count(*) from waitlist where practitioner_id = p_practitioner and waitlist.phone = v_phone and status = 'waiting') >= 2 then
    perform _err('too_many', '这个电话已经在候补名单里了');
  end if;
  insert into waitlist (practitioner_id, kind, name, phone, language, preferred_date, note)
  values (p_practitioner, p_kind, left(trim(p_name), 60), v_phone, coalesce(nullif(p_language, ''), 'zh'), p_preferred_date,
    nullif(left(trim(coalesce(p_note, '')), 300), ''))
  returning id into wid;
  return jsonb_build_object('waitlist_id', wid, 'position',
    (select count(*) from waitlist where practitioner_id = p_practitioner and status = 'waiting'));
end $$;

-- ── 医生侧：Muse / 网页版今日名单（匿名可执行，但第一个参数必须是有效 key）──────────

create function mcp_whoami(p_key text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _practitioner_for_key(p_key); pr record; c record;
begin
  select * into pr from practitioners where id = pid;
  select * into c from clinics where id = pr.clinic_id;
  return jsonb_build_object(
    'practitioner', pr.name_zh, 'clinic', c.name_zh, 'timezone', c.timezone,
    'now_local', _local_text(pid, now()), 'today', _today(pid), 'weekday_today', extract(dow from _today(pid)),
    'capacity_per_slot', pr.capacity, 'slot_minutes', pr.slot_minutes,
    'services', (select jsonb_agg(jsonb_build_object('kind', kind, 'duration_minutes', duration_minutes)) from services where practitioner_id = pid and active),
    'booking_link_slug', c.slug
  );
end $$;

create function mcp_schedule(p_key text, p_date date default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  pid uuid := _practitioner_for_key(p_key);
  d date := coalesce(p_date, _today(pid));
  tz text := _tz(pid);
  day_start timestamptz := d::timestamp at time zone tz;
  day_end timestamptz := (d + 1)::timestamp at time zone tz;
begin
  return jsonb_build_object(
    'date', d,
    'now_local', _local_text(pid, now()),
    'appointments', coalesce((
      select jsonb_agg(_appointment_json(a.id) order by a.starts_at)
      from appointments a where a.practitioner_id = pid and a.starts_at >= day_start and a.starts_at < day_end
        and a.status <> 'cancelled'), '[]'),
    'booked_count', (select count(*) from appointments a where a.practitioner_id = pid
        and a.starts_at >= day_start and a.starts_at < day_end and a.status <> 'cancelled'),
    'cancelled_today', (select count(*) from appointments a where a.practitioner_id = pid
        and a.starts_at >= day_start and a.starts_at < day_end and a.status = 'cancelled'),
    'blocked', coalesce((select jsonb_agg(jsonb_build_object('block_id', b.id, 'from_local', _local_text(pid, b.starts_at),
        'to_local', _local_text(pid, b.ends_at), 'reason', b.reason) order by b.starts_at)
        from time_blocks b where b.practitioner_id = pid and b.starts_at < day_end and b.ends_at > day_start), '[]'),
    'open_acupuncture_slots', coalesce((select jsonb_agg(to_char(s.starts_at at time zone tz, 'HH24:MI') order by s.starts_at)
        from _day_slots(pid, 'acupuncture', d) s where s.remaining > 0 and s.starts_at > now()
        and exists (select 1 from services where practitioner_id = pid and kind = 'acupuncture' and active)), '[]'),
    'waitlist_waiting', (select count(*) from waitlist w where w.practitioner_id = pid and w.status = 'waiting'
        and (w.preferred_date is null or w.preferred_date = d)),
    'pending_change_requests', (select count(*) from change_requests cr join appointments a on a.id = cr.appointment_id
        where a.practitioner_id = pid and cr.status = 'pending')
  );
end $$;

create function mcp_find_appointments(p_key text, p_query text, p_from date default null, p_to date default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  pid uuid := _practitioner_for_key(p_key);
  tz text := _tz(pid);
  f date := coalesce(p_from, _today(pid));
  t date := coalesce(p_to, coalesce(p_from, _today(pid)) + 30);
  q text := trim(coalesce(p_query, ''));
  digits text := regexp_replace(q, '[^0-9]', '', 'g');
begin
  if length(q) = 0 then perform _err('bad_query', '请给出病人姓名、姓氏或电话'); end if;
  return coalesce((
    select jsonb_agg(_appointment_json(a.id) order by a.starts_at)
    from appointments a join patients pt on pt.id = a.patient_id
    where a.practitioner_id = pid and a.status = 'booked'
      and a.starts_at >= f::timestamp at time zone tz and a.starts_at < (t + 1)::timestamp at time zone tz
      and (pt.name ilike '%' || q || '%' or (length(digits) >= 4 and pt.phone like '%' || digits || '%')
           -- "王阿姨" 找 "王..."：取查询的第一个字当姓
           or pt.name like left(q, 1) || '%' and q ~ '(阿姨|叔叔|先生|太太|女士|小姐|伯伯|奶奶|爷爷|老师)$')
  ), '[]');
end $$;

create function mcp_open_slots(p_key text, p_kind service_kind, p_date date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _practitioner_for_key(p_key);
begin
  return coalesce((select jsonb_agg(jsonb_build_object('starts_local', _local_text(pid, s.starts_at), 'remaining', s.remaining) order by s.starts_at)
    from _day_slots(pid, p_kind, p_date) s where s.remaining > 0 and s.starts_at > now()), '[]');
end $$;

create function mcp_block_time(p_key text, p_from_local text, p_to_local text, p_reason text, p_idempotency_key text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  pid uuid := _practitioner_for_key(p_key);
  prior jsonb := _idem_get(pid, p_idempotency_key);
  f timestamptz; t timestamptz; bid uuid;
begin
  if prior is not null then return prior; end if;
  f := _local_to_ts(pid, p_from_local);
  -- 没给结束时间 = 封到当天结束
  t := case when p_to_local is null or p_to_local = '' then
         (((f at time zone _tz(pid))::date + 1)::timestamp at time zone _tz(pid))
       else _local_to_ts(pid, p_to_local) end;
  if t <= f then perform _err('bad_time', '结束时间要晚于开始时间'); end if;
  insert into time_blocks (practitioner_id, starts_at, ends_at, reason, created_via)
  values (pid, f, t, nullif(left(coalesce(p_reason, ''), 200), ''), 'muse') returning id into bid;
  return _idem_put(pid, p_idempotency_key, 'block_time', jsonb_build_object(
    'block_id', bid, 'from_local', _local_text(pid, f), 'to_local', _local_text(pid, t),
    -- 封时间不会自动取消已有预约，把受影响的列出来让医生决定
    'existing_appointments_in_window', coalesce((select jsonb_agg(_appointment_json(a.id) order by a.starts_at)
      from appointments a where a.practitioner_id = pid and a.status = 'booked' and a.starts_at < t and a.ends_at > f), '[]')
  ));
end $$;

create function mcp_unblock_time(p_key text, p_block_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _practitioner_for_key(p_key); n int;
begin
  delete from time_blocks where id = p_block_id and practitioner_id = pid;
  get diagnostics n = row_count;
  if n = 0 then perform _err('not_found', '找不到这段封掉的时间'); end if;
  return jsonb_build_object('unblocked', p_block_id);
end $$;

create function _own_appointment(p_practitioner uuid, p_appointment uuid) returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if not exists (select 1 from appointments where id = p_appointment and practitioner_id = p_practitioner) then
    perform _err('not_found', '找不到这条预约');
  end if;
end $$;

create function mcp_reschedule(p_key text, p_appointment_id uuid, p_new_starts_local text, p_idempotency_key text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _practitioner_for_key(p_key); prior jsonb := _idem_get(pid, p_idempotency_key);
begin
  if prior is not null then return prior; end if;
  perform _own_appointment(pid, p_appointment_id);
  return _idem_put(pid, p_idempotency_key, 'reschedule', _move(p_appointment_id, _local_to_ts(pid, p_new_starts_local)));
end $$;

create function mcp_cancel(p_key text, p_appointment_id uuid, p_reason text, p_idempotency_key text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _practitioner_for_key(p_key); prior jsonb := _idem_get(pid, p_idempotency_key);
begin
  if prior is not null then return prior; end if;
  perform _own_appointment(pid, p_appointment_id);
  return _idem_put(pid, p_idempotency_key, 'cancel', _cancel(p_appointment_id, nullif(left(coalesce(p_reason, ''), 200), '')));
end $$;

create function mcp_book(p_key text, p_kind service_kind, p_starts_local text, p_name text, p_phone text,
  p_note text, p_idempotency_key text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _practitioner_for_key(p_key); prior jsonb := _idem_get(pid, p_idempotency_key); r jsonb;
begin
  if prior is not null then return prior; end if;
  r := _book(pid, p_kind, _local_to_ts(pid, p_starts_local), p_name, p_phone, 'zh', '{}', null, false, 'muse', false);
  if nullif(trim(coalesce(p_note, '')), '') is not null then
    -- 医生自己记的备注，不算病人自述，直接可见
    update appointments set description = left(trim(p_note), 1000), consent_share = true where id = (r->>'appointment_id')::uuid;
    r := _appointment_json((r->>'appointment_id')::uuid);
  end if;
  return _idem_put(pid, p_idempotency_key, 'book', r - 'manage_token');
end $$;

create function mcp_change_requests(p_key text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _practitioner_for_key(p_key);
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object('request_id', cr.id, 'kind', cr.kind,
      'new_starts_local', _local_text(pid, cr.new_starts_at), 'requested_at_local', _local_text(pid, cr.requested_at),
      'appointment', _appointment_json(a.id)) order by cr.requested_at)
    from change_requests cr join appointments a on a.id = cr.appointment_id
    where a.practitioner_id = pid and cr.status = 'pending'), '[]');
end $$;

create function mcp_decide_change(p_key text, p_request_id uuid, p_approve boolean, p_idempotency_key text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  pid uuid := _practitioner_for_key(p_key);
  prior jsonb := _idem_get(pid, p_idempotency_key);
  cr record; a record; pt record; result jsonb;
begin
  if prior is not null then return prior; end if;
  select c.* into cr from change_requests c join appointments ap on ap.id = c.appointment_id
  where c.id = p_request_id and ap.practitioner_id = pid for update of c;
  if cr.id is null then perform _err('not_found', '找不到这条申请'); end if;
  if cr.status <> 'pending' then perform _err('already_decided', '这条申请已经处理过了'); end if;
  if p_approve then
    result := case cr.kind when 'cancel' then _cancel(cr.appointment_id, '病人申请取消')
                           else _move(cr.appointment_id, cr.new_starts_at) end;
    -- _cancel / _move 会把 pending 置成 withdrawn，这里改成 approved
    update change_requests set status = 'approved', decided_at = now() where id = cr.id;
  else
    update change_requests set status = 'declined', decided_at = now() where id = cr.id;
    select * into a from appointments where id = cr.appointment_id;
    select * into pt from patients where id = a.patient_id;
    perform _notify(pid, a.id, null, pt.phone, pt.language, 'change_declined',
      jsonb_build_object('kind', cr.kind, 'starts_local', _local_text(pid, a.starts_at)));
    result := jsonb_build_object('declined', true, 'appointment', _appointment_json(a.id));
  end if;
  return _idem_put(pid, p_idempotency_key, 'decide_change', result);
end $$;

create function mcp_waitlist(p_key text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _practitioner_for_key(p_key);
begin
  return coalesce((select jsonb_agg(jsonb_build_object('waitlist_id', w.id, 'name', w.name, 'phone', w.phone, 'kind', w.kind,
      'preferred_date', w.preferred_date, 'note', w.note, 'status', w.status, 'joined_local', _local_text(pid, w.created_at))
      order by w.created_at)
    from waitlist w where w.practitioner_id = pid and w.status in ('waiting', 'offered')), '[]');
end $$;

create function mcp_remove_from_waitlist(p_key text, p_waitlist_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _practitioner_for_key(p_key); n int;
begin
  update waitlist set status = 'removed' where id = p_waitlist_id and practitioner_id = pid and status in ('waiting', 'offered');
  get diagnostics n = row_count;
  if n = 0 then perform _err('not_found', '候补名单里没有这一位'); end if;
  return jsonb_build_object('removed', p_waitlist_id);
end $$;

-- 到诊默认算完成：已过结束时间、仍是 booked 的，统计和计费都按"已到诊"算。
-- 医生只需要在病人没来时标一下 no_show（或纠正回 completed）。
create function mcp_mark_attendance(p_key text, p_appointment_id uuid, p_status text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _practitioner_for_key(p_key); a record;
begin
  perform _own_appointment(pid, p_appointment_id);
  if p_status not in ('completed', 'no_show') then perform _err('bad_status', '只能标记 completed 或 no_show'); end if;
  select * into a from appointments where id = p_appointment_id;
  if a.status = 'cancelled' then perform _err('not_booked', '已取消的预约不能标到诊'); end if;
  if a.starts_at > now() then perform _err('not_yet', '预约时间还没到'); end if;
  update appointments set status = p_status::appointment_status, updated_at = now() where id = a.id;
  return _appointment_json(a.id);
end $$;

-- 统计与抽成账单。默认本周（周一到今天）。
create function mcp_summary(p_key text, p_from date default null, p_to date default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  pid uuid := _practitioner_for_key(p_key);
  tz text := _tz(pid);
  today date := _today(pid);
  f date := coalesce(p_from, today - ((extract(isodow from today)::int) - 1));
  t date := coalesce(p_to, f + 6);
  fee numeric := 5;
  s record;
begin
  select
    count(*) filter (where status <> 'cancelled') as booked,
    count(*) filter (where status = 'completed' or (status = 'booked' and ends_at < now())) as attended,
    count(*) filter (where status = 'booked' and ends_at >= now()) as upcoming,
    count(*) filter (where status = 'no_show') as no_show,
    count(*) filter (where status = 'cancelled') as cancelled,
    count(*) filter (where status <> 'cancelled' and source = 'web') as online,
    count(*) filter (where status <> 'cancelled' and from_waitlist) as waitlist_fills,
    count(*) filter (where status <> 'cancelled' and first_visit) as first_visits
  into s
  from appointments
  where practitioner_id = pid and starts_at >= f::timestamp at time zone tz and starts_at < (t + 1)::timestamp at time zone tz;
  return jsonb_build_object(
    'from', f, 'to', t,
    'booked', s.booked, 'attended', s.attended, 'upcoming', s.upcoming, 'no_show', s.no_show, 'cancelled', s.cancelled,
    'online_bookings', s.online, 'online_share', case when s.booked > 0 then round(s.online::numeric / s.booked, 2) end,
    'waitlist_fills', s.waitlist_fills, 'first_visits', s.first_visits,
    'fee_per_attended_cad', fee, 'fee_total_cad', s.attended * fee,
    'fee_note', '只对已到诊的预约收费；取消和 no-show 不收。月封顶金额待定，暂未计入。'
  );
end $$;

-- ── 我们自己用（上门开通时在 SQL 里跑）──────────────────────────────────

create function admin_mint_key(p_practitioner uuid, p_label text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare k text := 'zy_' || encode(extensions.gen_random_bytes(24), 'hex');
begin
  insert into connector_keys (practitioner_id, label, key_hash, key_prefix)
  values (p_practitioner, p_label, encode(extensions.digest(k, 'sha256'), 'hex'), left(k, 10));
  return k;
end $$;

-- ── 执行权限 ────────────────────────────────────────────────────────────
-- Supabase 默认把 public 里新函数的 EXECUTE 授给 anon，所以先收回，再按名单放开。
-- 只动本项目的函数（_ / public_ / mcp_ / admin_ 开头）：这个库里还有别的项目的函数，不碰。
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.prokind = 'f' and p.proname ~ '^(_|public_|mcp_|admin_)'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
  end loop;
  for f in select p.oid::regprocedure as sig, p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.prokind = 'f' and (p.proname like 'public\_%' or p.proname like 'mcp\_%')
  loop
    execute format('grant execute on function %s to anon, authenticated', f.sig);
  end loop;
end $$;

-- ── 默认症状清单（按针灸 / 中药分开；请医生过目后再改）────────────────────

insert into symptom_options (kind, code, label_zh, label_en, sort) values
  ('acupuncture', 'pain',      '疼痛',      'Pain',                 1),
  ('acupuncture', 'insomnia',  '失眠',      'Insomnia',             2),
  ('acupuncture', 'fatigue',   '疲劳',      'Fatigue',              3),
  ('acupuncture', 'dizziness', '头晕',      'Dizziness',            4),
  ('acupuncture', 'stress',    '情绪/压力', 'Mood / stress',        5),
  ('acupuncture', 'other',     '其他',      'Other',                9),
  ('herbal',      'digestion', '消化不良',  'Indigestion',          1),
  ('herbal',      'insomnia',  '失眠',      'Insomnia',             2),
  ('herbal',      'fatigue',   '疲劳',      'Fatigue',              3),
  ('herbal',      'dizziness', '头晕',      'Dizziness',            4),
  ('herbal',      'stress',    '情绪/压力', 'Mood / stress',        5),
  ('herbal',      'other',     '其他',      'Other',                9);
