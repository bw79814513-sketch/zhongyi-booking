-- 医生工作台 + 演示
--   mcp_settings / mcp_update_settings：医生自己改床位、出诊时间、服务时长
--   mcp_keys / mcp_mint_key / mcp_revoke_key：医生自己生成、吊销 Muse key
--   mcp_week：一周视图
--   mcp_notifications：发件箱（渠道接上之前，这里就是"本来会发给病人的消息"）
--   public_demo_reset：只对 is_demo 的诊所生效，把演示数据恢复成一套固定的"像样的一天"

alter table clinics add column if not exists is_demo boolean not null default false;

-- 预约成功页"加到手机日历"要用 UTC 时间
create or replace function public_book(p_practitioner uuid, p_kind service_kind, p_starts_at timestamptz, p_name text, p_phone text,
  p_language text, p_symptoms text[], p_description text, p_consent boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r jsonb;
begin
  r := _book(p_practitioner, p_kind, p_starts_at, p_name, p_phone, p_language, p_symptoms, p_description, p_consent, 'web', true);
  return jsonb_build_object('appointment_id', r->'appointment_id', 'starts_local', r->'starts_local', 'kind', r->'kind',
    'manage_token', r->'manage_token',
    'starts_at', (select starts_at from appointments where id = (r->>'appointment_id')::uuid),
    'ends_at', (select ends_at from appointments where id = (r->>'appointment_id')::uuid));
end $$;

create function mcp_settings(p_key text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _practitioner_for_key(p_key); pr record; c record;
begin
  select * into pr from practitioners where id = pid;
  select * into c from clinics where id = pr.clinic_id;
  return jsonb_build_object(
    'clinic', jsonb_build_object('slug', c.slug, 'name_zh', c.name_zh, 'name_en', c.name_en, 'phone', c.phone,
      'address', c.address, 'is_demo', c.is_demo),
    'practitioner', jsonb_build_object('name_zh', pr.name_zh, 'name_en', pr.name_en, 'capacity', pr.capacity,
      'slot_minutes', pr.slot_minutes, 'min_lead_minutes', pr.min_lead_minutes, 'booking_horizon_days', pr.booking_horizon_days),
    'services', coalesce((select jsonb_agg(jsonb_build_object('kind', kind, 'duration_minutes', duration_minutes, 'active', active)
      order by kind) from services where practitioner_id = pid), '[]'),
    'hours', coalesce((select jsonb_agg(jsonb_build_object('weekday', weekday, 'start', to_char(start_time, 'HH24:MI'),
      'end', to_char(end_time, 'HH24:MI')) order by weekday, start_time) from working_hours where practitioner_id = pid), '[]')
  );
end $$;

-- p_services: [{"kind":"acupuncture","duration_minutes":45,"active":true}, …]
-- p_hours:    [{"weekday":1,"start":"09:00","end":"12:00"}, …]  整组替换
create function mcp_update_settings(p_key text, p_capacity int, p_services jsonb, p_hours jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _practitioner_for_key(p_key); s jsonb; h jsonb;
begin
  if p_capacity is not null then
    if p_capacity < 1 or p_capacity > 20 then perform _err('bad_capacity', '床位数要在 1 到 20 之间'); end if;
    update practitioners set capacity = p_capacity where id = pid;
  end if;
  if p_services is not null then
    for s in select * from jsonb_array_elements(p_services) loop
      if (s->>'duration_minutes')::int not between 10 and 240 then perform _err('bad_duration', '服务时长要在 10 到 240 分钟之间'); end if;
      insert into services (practitioner_id, kind, duration_minutes, active)
      values (pid, (s->>'kind')::service_kind, (s->>'duration_minutes')::int, coalesce((s->>'active')::boolean, true))
      on conflict (practitioner_id, kind) do update set duration_minutes = excluded.duration_minutes, active = excluded.active;
    end loop;
    if not exists (select 1 from services where practitioner_id = pid and active) then
      perform _err('no_service', '至少要开一项服务');
    end if;
  end if;
  if p_hours is not null then
    delete from working_hours where practitioner_id = pid;
    for h in select * from jsonb_array_elements(p_hours) loop
      if (h->>'end')::time <= (h->>'start')::time then perform _err('bad_hours', '结束时间要晚于开始时间'); end if;
      insert into working_hours (practitioner_id, weekday, start_time, end_time)
      values (pid, (h->>'weekday')::smallint, (h->>'start')::time, (h->>'end')::time);
    end loop;
  end if;
  return mcp_settings(p_key);
end $$;

create function mcp_keys(p_key text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare pid uuid := _practitioner_for_key(p_key);
  current_hash text := encode(extensions.digest(p_key, 'sha256'), 'hex');
begin
  return coalesce((select jsonb_agg(jsonb_build_object('prefix', key_prefix, 'label', label,
      'created_local', _local_text(pid, created_at), 'last_used_local', _local_text(pid, last_used_at),
      'is_current', key_hash = current_hash) order by created_at)
    from connector_keys where practitioner_id = pid and revoked_at is null), '[]');
end $$;

-- 医生用已有的 key 再生成一把（比如给 Muse 一把、给前台电脑一把）。明文只返回这一次。
create function mcp_mint_key(p_key text, p_label text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare pid uuid := _practitioner_for_key(p_key); k text := 'zy_' || encode(extensions.gen_random_bytes(24), 'hex');
begin
  if (select count(*) from connector_keys where practitioner_id = pid and revoked_at is null) >= 10 then
    perform _err('too_many', '有效的 key 已经有 10 把了，先吊销不用的');
  end if;
  insert into connector_keys (practitioner_id, label, key_hash, key_prefix)
  values (pid, coalesce(nullif(left(trim(coalesce(p_label, '')), 60), ''), 'Muse'),
    encode(extensions.digest(k, 'sha256'), 'hex'), left(k, 10));
  return jsonb_build_object('key', k, 'prefix', left(k, 10));
end $$;

create function mcp_revoke_key(p_key text, p_prefix text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare pid uuid := _practitioner_for_key(p_key); n int;
begin
  if left(p_key, 10) = p_prefix then perform _err('is_current', '不能吊销正在使用的这一把'); end if;
  update connector_keys set revoked_at = now()
  where practitioner_id = pid and key_prefix = p_prefix and revoked_at is null;
  get diagnostics n = row_count;
  if n = 0 then perform _err('not_found', '找不到这把 key'); end if;
  return jsonb_build_object('revoked', p_prefix);
end $$;

create function mcp_week(p_key text, p_from date default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  pid uuid := _practitioner_for_key(p_key);
  tz text := _tz(pid);
  f date := coalesce(p_from, _today(pid));
begin
  return jsonb_build_object('from', f, 'days', (
    select jsonb_agg(jsonb_build_object(
      'date', d::date,
      'weekday', extract(dow from d),
      'appointments', coalesce((select jsonb_agg(_appointment_json(a.id) order by a.starts_at)
        from appointments a where a.practitioner_id = pid and a.status <> 'cancelled'
          and a.starts_at >= d::timestamp at time zone tz and a.starts_at < (d + interval '1 day')::timestamp at time zone tz), '[]'),
      'blocked', coalesce((select jsonb_agg(jsonb_build_object('from_local', _local_text(pid, b.starts_at),
          'to_local', _local_text(pid, b.ends_at), 'reason', b.reason))
        from time_blocks b where b.practitioner_id = pid
          and b.starts_at < (d + interval '1 day')::timestamp at time zone tz and b.ends_at > d::timestamp at time zone tz), '[]')
    ) order by d)
    from generate_series(f, f + 6, interval '1 day') d));
end $$;

create function mcp_notifications(p_key text, p_limit int default 30) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _practitioner_for_key(p_key);
begin
  return coalesce((select jsonb_agg(x order by x->>'created_local' desc) from (
    select jsonb_build_object('template', n.template, 'payload', n.payload - 'manage_token', 'status', n.status,
      'to_phone', n.to_phone, 'language', n.language, 'created_local', _local_text(pid, n.created_at),
      'patient_name', coalesce(pt.name, w.name)) as x
    from notifications n
    left join appointments a on a.id = n.appointment_id
    left join patients pt on pt.id = a.patient_id
    left join waitlist w on w.id = n.waitlist_id
    where n.practitioner_id = pid and n.template <> 'reminder'
    order by n.created_at desc limit least(greatest(coalesce(p_limit, 30), 1), 100)) t), '[]');
end $$;

-- ── 演示 ────────────────────────────────────────────────────────────────

create function public_demo_reset() returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  cid uuid; pid uuid; tz text; d date;
begin
  select c.id, p.id into cid, pid from clinics c join practitioners p on p.clinic_id = c.id
  where c.slug = 'demo' and c.is_demo order by p.created_at limit 1;
  if pid is null then perform _err('no_demo', '没有演示诊所'); end if;

  delete from notifications where practitioner_id = pid;
  delete from appointments where practitioner_id = pid;
  delete from patients where practitioner_id = pid;
  delete from waitlist where practitioner_id = pid;
  delete from time_blocks where practitioner_id = pid;
  delete from connector_writes where practitioner_id = pid;

  update clinics set name_zh = '仁和中医诊所（示范）', name_en = 'Renhe TCM Clinic (Demo)', phone = '604-555-0188',
    address = 'Richmond, BC' where id = cid;
  update practitioners set name_zh = '李医生', name_en = 'Dr. Li', capacity = 2, slot_minutes = 30,
    min_lead_minutes = 60, booking_horizon_days = 30, active = true where id = pid;
  delete from services where practitioner_id = pid;
  insert into services (practitioner_id, kind, duration_minutes) values
    (pid, 'acupuncture', 45), (pid, 'herbal', 30), (pid, 'both', 60);
  -- 演示诊所天天开门，哪天演示都有东西看
  delete from working_hours where practitioner_id = pid;
  insert into working_hours (practitioner_id, weekday, start_time, end_time)
  select pid, wd, t.s, t.e from generate_series(0, 6) wd,
    (values ('09:00'::time, '12:00'::time), ('14:00'::time, '18:00'::time)) t(s, e);

  tz := _tz(pid);
  d := _today(pid);

  insert into patients (practitioner_id, name, phone, language) values
    (pid, '王建国', '6045550111', 'zh'), (pid, '陈美玲', '6045550112', 'zh'), (pid, 'Linda Wong', '6045550113', 'en'),
    (pid, '赵阿姨', '6045550114', 'zh'), (pid, '刘先生', '6045550115', 'zh'), (pid, '周小姐', '6045550116', 'zh'),
    (pid, '孙伯伯', '6045550117', 'zh'), (pid, 'Kevin Chen', '6045550118', 'en'), (pid, '吴女士', '6045550119', 'zh'),
    (pid, '王阿姨', '6045550120', 'zh'), (pid, '郑先生', '6045550121', 'zh'), (pid, '何女士', '6045550122', 'zh'),
    (pid, 'Michael Lau', '6045550123', 'en'), (pid, '马奶奶', '6045550124', 'zh'), (pid, '谢先生', '6045550125', 'zh'),
    (pid, '高小姐', '6045550126', 'zh');

  -- off = 相对今天的天数；status 只写过去的（今天及以后一律 booked，过了时间自动算已到诊）
  insert into appointments (practitioner_id, patient_id, service_id, kind, starts_at, ends_at, status, consent_share,
    symptoms, description, first_visit, source, from_waitlist)
  select pid, pt.id, s.id, s.kind,
    ((d + v.off) + v.t::time) at time zone tz,
    ((d + v.off) + v.t::time) at time zone tz + make_interval(mins => s.duration_minutes),
    v.status::appointment_status, v.consent, v.symptoms::text[], v.descr, v.first, v.source, v.wl
  from (values
    -- 今天：9 位
    ('王建国', 'acupuncture', 0, '09:00', 'booked', true, '{pain}', '腰痛两周，久坐后加重', false, 'web', false),
    ('陈美玲', 'herbal', 0, '09:00', 'booked', true, '{digestion,fatigue}', '饭后胃胀，容易累', false, 'web', false),
    ('Linda Wong', 'both', 0, '09:30', 'booked', true, '{insomnia,stress}', 'Trouble sleeping for a month, work stress', true, 'web', false),
    ('赵阿姨', 'acupuncture', 0, '10:00', 'booked', true, '{pain,dizziness}', '颈椎不舒服，早上起来头晕', false, 'muse', false),
    ('刘先生', 'herbal', 0, '10:30', 'booked', false, '{}', null, false, 'web', false),
    ('周小姐', 'acupuncture', 0, '11:00', 'booked', true, '{stress,insomnia}', '最近压力大，入睡困难', true, 'web', false),
    ('孙伯伯', 'acupuncture', 0, '14:00', 'booked', true, '{pain}', '右膝关节痛，上下楼梯明显', false, 'web', true),
    ('Kevin Chen', 'both', 0, '14:30', 'booked', true, '{fatigue,digestion}', 'Low energy, bloating after meals', false, 'web', false),
    ('吴女士', 'herbal', 0, '15:30', 'booked', true, '{insomnia}', '更年期睡眠不好，夜里易醒', false, 'web', false),
    -- 明天：王阿姨就是图里那位
    ('王阿姨', 'both', 1, '15:00', 'booked', true, '{pain,insomnia}', '右肩痛三周，夜间明显，影响睡眠；未服止痛药', true, 'web', false),
    ('郑先生', 'acupuncture', 1, '09:00', 'booked', true, '{pain}', '网球肘', false, 'web', false),
    ('何女士', 'herbal', 1, '10:00', 'booked', true, '{digestion}', '胃口差', false, 'web', false),
    ('Michael Lau', 'acupuncture', 1, '14:00', 'booked', true, '{pain,stress}', 'Lower back pain', true, 'web', false),
    -- 之后几天
    ('马奶奶', 'acupuncture', 2, '09:30', 'booked', true, '{pain}', '腿脚麻木', false, 'muse', false),
    ('谢先生', 'herbal', 2, '14:00', 'booked', true, '{fatigue}', '容易疲劳', false, 'web', false),
    ('高小姐', 'acupuncture', 3, '10:00', 'booked', true, '{stress}', '偏头痛', true, 'web', false),
    ('王建国', 'acupuncture', 4, '09:00', 'booked', true, '{pain}', '复诊', false, 'web', false),
    ('陈美玲', 'herbal', 5, '11:00', 'booked', true, '{digestion}', '复诊开药', false, 'web', false),
    -- 过去几天（周报和账单用）
    ('王建国', 'acupuncture', -1, '09:00', 'completed', true, '{pain}', null, false, 'web', false),
    ('赵阿姨', 'acupuncture', -1, '10:00', 'completed', true, '{pain}', null, false, 'web', false),
    ('Kevin Chen', 'both', -1, '14:00', 'no_show', true, '{fatigue}', null, true, 'web', false),
    ('吴女士', 'herbal', -1, '15:00', 'completed', true, '{insomnia}', null, true, 'web', false),
    ('马奶奶', 'acupuncture', -2, '09:30', 'completed', true, '{pain}', null, true, 'muse', false),
    ('郑先生', 'acupuncture', -2, '11:00', 'cancelled', true, '{pain}', null, true, 'web', false),
    ('何女士', 'herbal', -2, '14:00', 'completed', true, '{digestion}', null, true, 'web', true),
    ('陈美玲', 'herbal', -3, '10:00', 'completed', true, '{digestion}', null, true, 'web', false),
    ('孙伯伯', 'acupuncture', -3, '14:30', 'completed', true, '{pain}', null, true, 'muse', false),
    ('刘先生', 'herbal', -4, '09:00', 'completed', false, '{}', null, true, 'web', false),
    ('王建国', 'acupuncture', -5, '09:00', 'completed', true, '{pain}', null, true, 'muse', false),
    ('赵阿姨', 'acupuncture', -6, '10:00', 'completed', true, '{pain}', null, true, 'web', false)
  ) v(name, kind, off, t, status, consent, symptoms, descr, first, source, wl)
  join patients pt on pt.practitioner_id = pid and pt.name = v.name
  join services s on s.practitioner_id = pid and s.kind = v.kind::service_kind;

  -- 两条等医生确认的申请
  insert into change_requests (appointment_id, kind, new_starts_at)
  select a.id, 'reschedule', ((d + 3) + '14:00'::time) at time zone tz
  from appointments a join patients pt on pt.id = a.patient_id
  where a.practitioner_id = pid and pt.name = '谢先生' and a.status = 'booked';
  insert into change_requests (appointment_id, kind)
  select a.id, 'cancel' from appointments a join patients pt on pt.id = a.patient_id
  where a.practitioner_id = pid and pt.name = '高小姐' and a.status = 'booked';

  insert into waitlist (practitioner_id, kind, name, phone, language, preferred_date, note) values
    (pid, 'acupuncture', '黄先生', '6045550131', 'zh', d, '今天任何时间都可以'),
    (pid, 'herbal', '林女士', '6045550132', 'zh', null, '下午最好');

  return jsonb_build_object('reset', true, 'today', d,
    'appointments_today', (select count(*) from appointments where practitioner_id = pid and status <> 'cancelled'
      and starts_at >= d::timestamp at time zone tz and starts_at < (d + 1)::timestamp at time zone tz));
end $$;

-- 新函数的执行权限：同 0001 的规则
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
