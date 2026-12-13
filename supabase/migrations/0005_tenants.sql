-- 每位医生是一个 B 端客户（租户）。
--
-- 数据隔离早就是按医生做的：病人、预约、候补、key 都挂 practitioner_id，所有 mcp_* 函数从 key 解析医生后只查这一位。
-- 这里补的是"做生意"那一层，按医生单独配置、不写死在代码里：
--   plan            pilot（免费试点）/ active（收费）/ paused（暂停：预约页关掉，数据保留）
--   pilot_ends_on   试点到哪天
--   fee_per_visit_cad  每个已到诊预约的费用，默认 $5
--   monthly_cap_cad    月封顶，null = 不封顶（金额待 partner 定）
-- 以及我们自己用的：一条命令开通新客户（admin_onboard），一张所有客户的总览（admin_overview）。

alter table practitioners
  add column if not exists plan text not null default 'pilot' check (plan in ('pilot', 'active', 'paused')),
  add column if not exists pilot_ends_on date,
  add column if not exists fee_per_visit_cad numeric(8, 2) not null default 5 check (fee_per_visit_cad >= 0),
  add column if not exists monthly_cap_cad numeric(10, 2) check (monthly_cap_cad is null or monthly_cap_cad >= 0),
  add column if not exists contact_phone text,
  add column if not exists contact_email text,
  add column if not exists notes text;

-- 已经存在的示范医生：按收费客户展示，账单里才有数字
update practitioners p set plan = 'active' from clinics c where c.id = p.clinic_id and c.is_demo;

-- 暂停的客户：预约页不再列出（数据都还在）
create or replace function public_clinic(p_slug text) returns jsonb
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
      from practitioners p where p.clinic_id = c.id and p.active and p.plan <> 'paused'), '[]'),
    'symptoms', coalesce((select jsonb_agg(jsonb_build_object('kind', kind, 'code', code, 'zh', label_zh, 'en', label_en)
                          order by kind, sort) from symptom_options), '[]')
  )
  from clinics c where c.slug = p_slug
$$;

-- 账单按这位医生自己的价格和封顶算；试点期显示 0
create or replace function mcp_summary(p_key text, p_from date default null, p_to date default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  pid uuid := _practitioner_for_key(p_key);
  pr record;
  tz text := _tz(pid);
  today date := _today(pid);
  f date := coalesce(p_from, today - ((extract(isodow from today)::int) - 1));
  t date := coalesce(p_to, f + 6);
  month_start date := date_trunc('month', today)::date;
  s record;
  mtd int;
  fee numeric;
  mtd_fee numeric;
  in_pilot boolean;
begin
  select * into pr from practitioners where id = pid;
  in_pilot := pr.plan = 'pilot';
  fee := case when in_pilot then 0 else pr.fee_per_visit_cad end;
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
  select count(*) into mtd from appointments
  where practitioner_id = pid and starts_at >= month_start::timestamp at time zone tz and starts_at < now()
    and (status = 'completed' or (status = 'booked' and ends_at < now()));
  mtd_fee := mtd * fee;
  if pr.monthly_cap_cad is not null then mtd_fee := least(mtd_fee, pr.monthly_cap_cad); end if;
  return jsonb_build_object(
    'from', f, 'to', t,
    'booked', s.booked, 'attended', s.attended, 'upcoming', s.upcoming, 'no_show', s.no_show, 'cancelled', s.cancelled,
    'online_bookings', s.online, 'online_share', case when s.booked > 0 then round(s.online::numeric / s.booked, 2) end,
    'waitlist_fills', s.waitlist_fills, 'first_visits', s.first_visits,
    'plan', pr.plan, 'pilot_ends_on', pr.pilot_ends_on,
    'fee_per_attended_cad', fee, 'fee_total_cad', s.attended * fee,
    'monthly_cap_cad', pr.monthly_cap_cad,
    'month_to_date', jsonb_build_object('from', month_start, 'attended', mtd, 'fee_cad', mtd_fee),
    'fee_note', case
      when in_pilot then '试点期免费' || coalesce('（到 ' || to_char(pr.pilot_ends_on, 'YYYY-MM-DD') || '）', '') || '，这里的数字只用来看效果。'
      else '只对已到诊的预约收费，每个 $' || trim(to_char(pr.fee_per_visit_cad, 'FM999990.00')) || '；取消和没来的不收。'
        || case when pr.monthly_cap_cad is null then '月封顶未设。' else '每月最多收 $' || trim(to_char(pr.monthly_cap_cad, 'FM999990')) || '。' end
    end
  );
end $$;

-- 设置页给医生看自己的收费方案（只读，改要找我们）
create or replace function mcp_settings(p_key text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _practitioner_for_key(p_key); pr record; c record;
begin
  select * into pr from practitioners where id = pid;
  select * into c from clinics where id = pr.clinic_id;
  return jsonb_build_object(
    'clinic', jsonb_build_object('slug', c.slug, 'name_zh', c.name_zh, 'name_en', c.name_en, 'phone', c.phone,
      'address', c.address, 'is_demo', c.is_demo,
      'practitioner_count', (select count(*) from practitioners where clinic_id = c.id and active)),
    'practitioner', jsonb_build_object('id', pr.id, 'name_zh', pr.name_zh, 'name_en', pr.name_en, 'capacity', pr.capacity,
      'slot_minutes', pr.slot_minutes, 'min_lead_minutes', pr.min_lead_minutes, 'booking_horizon_days', pr.booking_horizon_days),
    'billing', jsonb_build_object('plan', pr.plan, 'pilot_ends_on', pr.pilot_ends_on,
      'fee_per_visit_cad', pr.fee_per_visit_cad, 'monthly_cap_cad', pr.monthly_cap_cad),
    'services', coalesce((select jsonb_agg(jsonb_build_object('kind', kind, 'duration_minutes', duration_minutes, 'active', active)
      order by kind) from services where practitioner_id = pid), '[]'),
    'hours', coalesce((select jsonb_agg(jsonb_build_object('weekday', weekday, 'start', to_char(start_time, 'HH24:MI'),
      'end', to_char(end_time, 'HH24:MI')) order by weekday, start_time) from working_hours where practitioner_id = pid), '[]')
  );
end $$;

-- 开通一位新医生（新客户）。诊所 slug 已存在就把医生加进这家诊所（一家诊所多位医生），
-- 否则先建诊所。默认：针灸 45 / 开中药 30 / 两个一起 60 分钟，周一到周六 9–12、14–18，2 张床，免费试点 N 天。
-- 返回预约链接和 connector key 明文（只这一次）。只在 Supabase SQL 编辑器里由我们执行。
create function admin_onboard(
  p_clinic_slug text, p_clinic_name_zh text, p_clinic_name_en text,
  p_doctor_name_zh text, p_doctor_name_en text,
  p_clinic_phone text default null, p_clinic_address text default null,
  p_capacity int default 2, p_pilot_days int default 28,
  p_contact_phone text default null, p_contact_email text default null
) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare cid uuid; pid uuid; k text;
begin
  select id into cid from clinics where slug = p_clinic_slug;
  if cid is null then
    insert into clinics (slug, name_zh, name_en, phone, address)
    values (p_clinic_slug, p_clinic_name_zh, p_clinic_name_en, p_clinic_phone, p_clinic_address) returning id into cid;
  end if;
  insert into practitioners (clinic_id, name_zh, name_en, capacity, plan, pilot_ends_on, contact_phone, contact_email)
  values (cid, p_doctor_name_zh, p_doctor_name_en, p_capacity, 'pilot', current_date + p_pilot_days, p_contact_phone, p_contact_email)
  returning id into pid;
  insert into services (practitioner_id, kind, duration_minutes) values
    (pid, 'acupuncture', 45), (pid, 'herbal', 30), (pid, 'both', 60);
  insert into working_hours (practitioner_id, weekday, start_time, end_time)
  select pid, wd, t.s, t.e from generate_series(1, 6) wd,
    (values ('09:00'::time, '12:00'::time), ('14:00'::time, '18:00'::time)) t(s, e);
  k := admin_mint_key(pid, 'Muse');
  return jsonb_build_object('practitioner_id', pid, 'clinic_id', cid,
    'booking_link', 'https://zhongyi-booking.vercel.app/b/' || p_clinic_slug,
    'doctor_workbench', 'https://zhongyi-booking.vercel.app/doctor',
    'connector_key', k, 'note', 'key 只显示这一次：抄给医生、填进 Muse 和工作台，别存进任何文件。');
end $$;

-- 所有客户一览（我们自己看）：试点到哪天、最近 30 天到诊数和应收、线上占比、Muse 最近一次被用是什么时候
create function admin_overview() returns table (
  clinic text, doctor text, plan text, pilot_ends_on date,
  attended_30d bigint, no_show_30d bigint, online_share_30d numeric, fee_30d_cad numeric,
  muse_last_used timestamptz, created_at timestamptz
)
language sql stable security definer set search_path = public as $$
  select c.name_zh, p.name_zh, p.plan, p.pilot_ends_on,
    count(a.*) filter (where a.status = 'completed' or (a.status = 'booked' and a.ends_at < now())),
    count(a.*) filter (where a.status = 'no_show'),
    round(count(a.*) filter (where a.source = 'web' and a.status <> 'cancelled')::numeric
      / nullif(count(a.*) filter (where a.status <> 'cancelled'), 0), 2),
    case when p.plan = 'active' then
      count(a.*) filter (where a.status = 'completed' or (a.status = 'booked' and a.ends_at < now())) * p.fee_per_visit_cad
    else 0 end,
    (select max(k.last_used_at) from connector_keys k where k.practitioner_id = p.id and k.revoked_at is null),
    p.created_at
  from practitioners p join clinics c on c.id = p.clinic_id
  left join appointments a on a.practitioner_id = p.id and a.starts_at >= now() - interval '30 days' and a.starts_at < now()
  where not c.is_demo
  group by c.name_zh, p.id
  order by p.created_at
$$;

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig, p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.prokind = 'f' and p.proname ~ '^(_|public_|mcp_|admin_)'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    if f.proname like 'public\_%' or f.proname like 'mcp\_%' then
      execute format('grant execute on function %s to anon, authenticated', f.sig);
    end if;
  end loop;
end $$;
