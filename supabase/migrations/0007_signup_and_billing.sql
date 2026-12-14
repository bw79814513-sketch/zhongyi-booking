-- 注册和收费
--
-- 医生申请开通：public_apply → applications 表（status = new）→ 我们在 /admin 审核 → adm_approve 调 admin_onboard 开通。
-- 收费：每月按医生出一张月结单（statements + statement_lines 快照），Stripe 自动扣卡。
--
-- 三种调用者，三种凭证：
--   adm_*  /admin 后台用，第一个参数是管理员 key（admin_keys 表，只存哈希；明文由你们自己在 SQL 编辑器里生成）
--   svc_*  Vercel 上的 /api/* 用，第一个参数是服务密钥（只有 Vercel 环境变量和这里的哈希知道）
--   mcp_*  医生自己（connector key），只看得到自己的账单

create table applications (
  id uuid primary key default gen_random_uuid(),
  clinic_name text not null check (length(clinic_name) between 1 and 80),
  doctor_name text not null check (length(doctor_name) between 1 and 60),
  phone text not null check (phone ~ '^[0-9]{10}$'),
  email text not null check (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' and length(email) <= 120),
  city text check (city is null or length(city) <= 60),
  beds int check (beds is null or beds between 1 and 20),
  services text[] not null default '{}',
  note text check (note is null or length(note) <= 500),
  language text not null default 'zh',
  status text not null default 'new' check (status in ('new', 'approved', 'rejected')),
  practitioner_id uuid references practitioners(id) on delete set null,
  created_at timestamptz not null default now(),
  decided_at timestamptz
);

create table admin_keys (
  id uuid primary key default gen_random_uuid(),
  label text not null,
  key_hash text not null unique,
  created_at timestamptz not null default now(),
  revoked_at timestamptz
);

create table service_secrets (
  name text primary key,
  secret_hash text not null,
  created_at timestamptz not null default now()
);

alter table practitioners
  add column if not exists billing_email text,
  add column if not exists stripe_customer_id text unique,
  add column if not exists card_brand text,
  add column if not exists card_last4 text;

create table statements (
  id uuid primary key default gen_random_uuid(),
  practitioner_id uuid not null references practitioners(id) on delete cascade,
  month date not null check (extract(day from month) = 1),
  attended int not null,
  billable int not null,
  fee_per_visit_cad numeric(8, 2) not null,
  monthly_cap_cad numeric(10, 2),
  amount_cad numeric(10, 2) not null,
  status text not null default 'locked' check (status in ('locked', 'invoiced', 'paid', 'failed', 'waived')),
  stripe_invoice_id text unique,
  locked_at timestamptz not null default now(),
  paid_at timestamptz,
  note text,
  unique (practitioner_id, month)
);

create table statement_lines (
  statement_id uuid not null references statements(id) on delete cascade,
  appointment_id uuid,
  starts_at timestamptz not null,
  kind service_kind not null,
  patient_label text not null,
  billable boolean not null,
  amount_cad numeric(8, 2) not null
);
create index statement_lines_by_statement on statement_lines (statement_id);

do $$
declare t text;
begin
  foreach t in array array['applications','admin_keys','service_secrets','statements','statement_lines'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke all on table %I from anon, authenticated', t);
  end loop;
end $$;

-- ── 凭证 ────────────────────────────────────────────────────────────────

create function _admin(p_admin_key text) returns uuid
language plpgsql security definer set search_path = public, extensions as $$
declare aid uuid;
begin
  select id into aid from admin_keys
  where key_hash = encode(extensions.digest(coalesce(p_admin_key, ''), 'sha256'), 'hex') and revoked_at is null;
  if aid is null then perform _err('not_admin', '管理员 key 无效'); end if;
  return aid;
end $$;

create function _svc(p_secret text) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  if not exists (select 1 from service_secrets
                 where secret_hash = encode(extensions.digest(coalesce(p_secret, ''), 'sha256'), 'hex')) then
    perform _err('not_service', '服务密钥无效');
  end if;
end $$;

-- 你们自己在 Supabase SQL 编辑器里跑：select admin_mint_admin_key('我');  明文只显示这一次。
create function admin_mint_admin_key(p_label text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare k text := 'adm_' || encode(extensions.gen_random_bytes(24), 'hex');
begin
  insert into admin_keys (label, key_hash) values (coalesce(p_label, 'admin'), encode(extensions.digest(k, 'sha256'), 'hex'));
  return k;
end $$;

create function admin_set_service_secret(p_name text, p_secret text) returns void
language sql security definer set search_path = public, extensions as $$
  insert into service_secrets (name, secret_hash) values (p_name, encode(extensions.digest(p_secret, 'sha256'), 'hex'))
  on conflict (name) do update set secret_hash = excluded.secret_hash, created_at = now()
$$;

-- ── 医生申请开通 ─────────────────────────────────────────────────────────

create function public_apply(p_clinic text, p_doctor text, p_phone text, p_email text, p_city text,
  p_beds int, p_services text[], p_note text, p_language text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_phone text := _phone(p_phone); aid uuid;
begin
  if coalesce(trim(p_clinic), '') = '' then perform _err('bad_clinic', '请填写诊所名称'); end if;
  if coalesce(trim(p_doctor), '') = '' then perform _err('bad_name', '请填写医生姓名'); end if;
  if coalesce(trim(p_email), '') !~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' then perform _err('bad_email', '请填写正确的邮箱'); end if;
  if (select count(*) from applications where phone = v_phone and created_at > now() - interval '1 day') >= 3 then
    perform _err('too_many', '今天已经提交过了，我们会尽快联系您');
  end if;
  insert into applications (clinic_name, doctor_name, phone, email, city, beds, services, note, language)
  values (left(trim(p_clinic), 80), left(trim(p_doctor), 60), v_phone, lower(trim(p_email)),
    nullif(left(trim(coalesce(p_city, '')), 60), ''), p_beds,
    array(select x from unnest(coalesce(p_services, '{}')) x where x in ('acupuncture', 'herbal', 'both')),
    nullif(left(trim(coalesce(p_note, '')), 500), ''), coalesce(nullif(p_language, ''), 'zh'))
  returning id into aid;
  return jsonb_build_object('application_id', aid);
end $$;

-- ── 月结单计算 ──────────────────────────────────────────────────────────
-- 一个预约计费的条件：已到诊（completed，或 booked 且已过结束时间）、医生在 active 方案、
-- 预约日期在试点结束日之后。试点期内的到诊照样列出来，金额为 0，医生能看到"本来要收多少"。

create function _statement_lines(p_practitioner uuid, p_month date)
returns table (appointment_id uuid, starts_at timestamptz, kind service_kind, patient_label text, billable boolean, amount_cad numeric)
language sql stable security definer set search_path = public as $$
  select a.id, a.starts_at, a.kind,
    left(pt.name, 1) || repeat('*', greatest(char_length(pt.name) - 1, 1)),
    (pr.plan = 'active' and (pr.pilot_ends_on is null or (a.starts_at at time zone c.timezone)::date > pr.pilot_ends_on)),
    case when pr.plan = 'active' and (pr.pilot_ends_on is null or (a.starts_at at time zone c.timezone)::date > pr.pilot_ends_on)
         then pr.fee_per_visit_cad else 0 end
  from appointments a
  join patients pt on pt.id = a.patient_id
  join practitioners pr on pr.id = a.practitioner_id
  join clinics c on c.id = pr.clinic_id
  where a.practitioner_id = p_practitioner
    and a.starts_at >= p_month::timestamp at time zone c.timezone
    and a.starts_at < (p_month + interval '1 month')::timestamp at time zone c.timezone
    and (a.status = 'completed' or (a.status = 'booked' and a.ends_at < now()))
  order by a.starts_at
$$;

create function _statement_preview(p_practitioner uuid, p_month date) returns jsonb
language sql stable security definer set search_path = public as $$
  with l as (select * from _statement_lines(p_practitioner, p_month)),
  pr as (select * from practitioners where id = p_practitioner)
  select jsonb_build_object(
    'month', p_month, 'status', 'open',
    'attended', (select count(*) from l),
    'billable', (select count(*) from l where billable),
    'fee_per_visit_cad', pr.fee_per_visit_cad, 'monthly_cap_cad', pr.monthly_cap_cad,
    'amount_cad', case when pr.monthly_cap_cad is null then coalesce((select sum(amount_cad) from l), 0)
                       else least(coalesce((select sum(amount_cad) from l), 0), pr.monthly_cap_cad) end,
    'lines', coalesce((select jsonb_agg(jsonb_build_object('appointment_id', appointment_id,
        'starts_local', _local_text(p_practitioner, starts_at), 'kind', kind, 'patient', patient_label,
        'billable', billable, 'amount_cad', amount_cad) order by starts_at) from l), '[]'))
  from pr
$$;

create function _statement_json(p_statement uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('statement_id', s.id, 'month', s.month, 'status', s.status,
    'attended', s.attended, 'billable', s.billable, 'fee_per_visit_cad', s.fee_per_visit_cad,
    'monthly_cap_cad', s.monthly_cap_cad, 'amount_cad', s.amount_cad, 'stripe_invoice_id', s.stripe_invoice_id,
    'locked_at', s.locked_at, 'paid_at', s.paid_at, 'note', s.note,
    'lines', coalesce((select jsonb_agg(jsonb_build_object('appointment_id', l.appointment_id,
        'starts_local', _local_text(s.practitioner_id, l.starts_at), 'kind', l.kind, 'patient', l.patient_label,
        'billable', l.billable, 'amount_cad', l.amount_cad) order by l.starts_at)
      from statement_lines l where l.statement_id = s.id), '[]'))
  from statements s where s.id = p_statement
$$;

-- 锁定一位医生某月的账单（已开票或已收的不再动）
create function _lock_statement(p_practitioner uuid, p_month date) returns uuid
language plpgsql security definer set search_path = public as $$
declare prev jsonb := _statement_preview(p_practitioner, p_month); sid uuid; st text;
begin
  select id, status into sid, st from statements where practitioner_id = p_practitioner and month = p_month;
  if st in ('invoiced', 'paid', 'waived', 'failed') then return sid; end if;
  if sid is not null then delete from statements where id = sid; end if;
  insert into statements (practitioner_id, month, attended, billable, fee_per_visit_cad, monthly_cap_cad, amount_cad)
  values (p_practitioner, p_month, (prev->>'attended')::int, (prev->>'billable')::int,
    (prev->>'fee_per_visit_cad')::numeric, (prev->>'monthly_cap_cad')::numeric, (prev->>'amount_cad')::numeric)
  returning id into sid;
  insert into statement_lines (statement_id, appointment_id, starts_at, kind, patient_label, billable, amount_cad)
  select sid, appointment_id, starts_at, kind, patient_label, billable, amount_cad from _statement_lines(p_practitioner, p_month);
  return sid;
end $$;

create function _close_month(p_month date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pr record; out jsonb := '[]';
begin
  for pr in select p.id from practitioners p join clinics c on c.id = p.clinic_id
            where not c.is_demo and p.plan in ('active', 'pilot') loop
    out := out || jsonb_build_array(_statement_json(_lock_statement(pr.id, p_month)));
  end loop;
  return out;
end $$;

-- ── 医生看自己的账单 ─────────────────────────────────────────────────────

create function mcp_statement(p_key text, p_month date default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  pid uuid := _practitioner_for_key(p_key);
  m date := coalesce(date_trunc('month', p_month)::date, date_trunc('month', _today(pid))::date);
  sid uuid; pr record;
begin
  select * into pr from practitioners where id = pid;
  select id into sid from statements where practitioner_id = pid and month = m;
  return (case when sid is null then _statement_preview(pid, m) else _statement_json(sid) end)
    || jsonb_build_object(
      'plan', pr.plan, 'pilot_ends_on', pr.pilot_ends_on,
      'card', case when pr.card_last4 is null then null else jsonb_build_object('brand', pr.card_brand, 'last4', pr.card_last4) end,
      'history', coalesce((select jsonb_agg(jsonb_build_object('month', month, 'amount_cad', amount_cad, 'status', status) order by month desc)
        from statements where practitioner_id = pid), '[]'));
end $$;

create function mcp_billing_context(p_key text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pid uuid := _practitioner_for_key(p_key); pr record; c record;
begin
  select * into pr from practitioners where id = pid;
  select * into c from clinics where id = pr.clinic_id;
  return jsonb_build_object('practitioner_id', pr.id, 'doctor', pr.name_zh, 'clinic', c.name_zh, 'is_demo', c.is_demo,
    'email', coalesce(pr.billing_email, pr.contact_email), 'stripe_customer_id', pr.stripe_customer_id);
end $$;

-- ── 管理后台（管理员 key）───────────────────────────────────────────────

create function adm_whoami(p_admin_key text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare aid uuid := _admin(p_admin_key);
begin
  return jsonb_build_object('label', (select label from admin_keys where id = aid),
    'new_applications', (select count(*) from applications where status = 'new'));
end $$;

create function adm_applications(p_admin_key text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform _admin(p_admin_key);
  return coalesce((select jsonb_agg(to_jsonb(a) order by (a.status = 'new') desc, a.created_at desc)
    from applications a), '[]');
end $$;

create function adm_approve(p_admin_key text, p_application_id uuid, p_slug text, p_pilot_days int default 28) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a record; r jsonb; pid uuid;
begin
  perform _admin(p_admin_key);
  select * into a from applications where id = p_application_id for update;
  if a.id is null then perform _err('not_found', '找不到这条申请'); end if;
  if a.status <> 'new' then perform _err('already_decided', '这条申请已经处理过了'); end if;
  if p_slug !~ '^[a-z0-9-]{2,40}$' then perform _err('bad_slug', '链接名只能用小写字母、数字和横线，2–40 个字符'); end if;
  r := admin_onboard(p_slug, a.clinic_name, a.clinic_name, a.doctor_name, a.doctor_name, a.phone, a.city,
    coalesce(a.beds, 2), coalesce(p_pilot_days, 28), a.phone, a.email);
  pid := (r->>'practitioner_id')::uuid;
  update practitioners set billing_email = a.email where id = pid;
  if array_length(a.services, 1) > 0 then
    update services set active = (kind::text = any(a.services)) where practitioner_id = pid;
  end if;
  update applications set status = 'approved', decided_at = now(), practitioner_id = pid where id = a.id;
  return r;
end $$;

create function adm_reject(p_admin_key text, p_application_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform _admin(p_admin_key);
  update applications set status = 'rejected', decided_at = now() where id = p_application_id and status = 'new';
  return jsonb_build_object('rejected', p_application_id);
end $$;

create function adm_customers(p_admin_key text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform _admin(p_admin_key);
  return coalesce((select jsonb_agg(x order by x->>'created_at') from (
    select jsonb_build_object(
      'practitioner_id', p.id, 'doctor', p.name_zh, 'clinic', c.name_zh, 'slug', c.slug,
      'plan', p.plan, 'pilot_ends_on', p.pilot_ends_on, 'fee_per_visit_cad', p.fee_per_visit_cad, 'monthly_cap_cad', p.monthly_cap_cad,
      'contact_phone', p.contact_phone, 'email', coalesce(p.billing_email, p.contact_email),
      'card', case when p.card_last4 is null then null else p.card_brand || ' ···' || p.card_last4 end,
      'this_month', _statement_preview(p.id, date_trunc('month', _today(p.id))::date) - 'lines',
      'muse_last_used', (select max(k.last_used_at) from connector_keys k where k.practitioner_id = p.id and k.revoked_at is null),
      'created_at', p.created_at) as x
    from practitioners p join clinics c on c.id = p.clinic_id where not c.is_demo) t), '[]');
end $$;

create function adm_update_customer(p_admin_key text, p_practitioner uuid, p_plan text, p_pilot_ends_on date,
  p_fee numeric, p_cap numeric) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform _admin(p_admin_key);
  if p_plan not in ('pilot', 'active', 'paused') then perform _err('bad_plan', '方案只能是 pilot / active / paused'); end if;
  update practitioners set plan = p_plan, pilot_ends_on = p_pilot_ends_on,
    fee_per_visit_cad = coalesce(p_fee, fee_per_visit_cad), monthly_cap_cad = p_cap
  where id = p_practitioner;
  return adm_customers(p_admin_key);
end $$;

create function adm_statements(p_admin_key text, p_month date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare m date := date_trunc('month', p_month)::date;
begin
  perform _admin(p_admin_key);
  return coalesce((select jsonb_agg(jsonb_build_object('doctor', p.name_zh, 'clinic', c.name_zh, 'practitioner_id', p.id,
      'card', case when p.card_last4 is null then null else p.card_brand || ' ···' || p.card_last4 end,
      'statement', case when s.id is null then _statement_preview(p.id, m) - 'lines' else _statement_json(s.id) - 'lines' end)
      order by c.name_zh, p.name_zh)
    from practitioners p join clinics c on c.id = p.clinic_id
    left join statements s on s.practitioner_id = p.id and s.month = m
    where not c.is_demo), '[]');
end $$;

create function adm_close_month(p_admin_key text, p_month date) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform _admin(p_admin_key);
  if date_trunc('month', p_month) >= date_trunc('month', now() at time zone 'America/Vancouver') then
    perform _err('month_open', '这个月还没结束，不能出账');
  end if;
  return _close_month(date_trunc('month', p_month)::date);
end $$;

create function adm_mark_statement(p_admin_key text, p_statement uuid, p_status text, p_note text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform _admin(p_admin_key);
  if p_status not in ('paid', 'waived', 'locked') then perform _err('bad_status', '只能标记 paid / waived / locked'); end if;
  update statements set status = p_status, note = nullif(trim(coalesce(p_note, '')), ''),
    paid_at = case when p_status = 'paid' then now() else paid_at end
  where id = p_statement;
  return _statement_json(p_statement);
end $$;

-- ── Vercel 服务端（服务密钥）─────────────────────────────────────────────

create function svc_set_customer(p_secret text, p_practitioner uuid, p_customer text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _svc(p_secret);
  update practitioners set stripe_customer_id = p_customer where id = p_practitioner;
end $$;

create function svc_set_card(p_secret text, p_customer text, p_brand text, p_last4 text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _svc(p_secret);
  update practitioners set card_brand = p_brand, card_last4 = p_last4 where stripe_customer_id = p_customer;
end $$;

create function svc_close_month(p_secret text, p_month date) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform _svc(p_secret);
  return _close_month(date_trunc('month', p_month)::date);
end $$;

-- 要去 Stripe 开票的：已锁定、金额 > 0、绑了卡、还没开过票
create function svc_statements_to_invoice(p_secret text, p_month date) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform _svc(p_secret);
  return coalesce((select jsonb_agg(jsonb_build_object('statement_id', s.id, 'month', s.month, 'amount_cad', s.amount_cad,
      'billable', s.billable, 'fee_per_visit_cad', s.fee_per_visit_cad, 'customer', p.stripe_customer_id,
      'doctor', p.name_zh, 'clinic', c.name_zh))
    from statements s join practitioners p on p.id = s.practitioner_id join clinics c on c.id = p.clinic_id
    where s.month = date_trunc('month', p_month)::date and s.status = 'locked' and s.amount_cad > 0
      and p.stripe_customer_id is not null and s.stripe_invoice_id is null), '[]');
end $$;

create function svc_mark_invoiced(p_secret text, p_statement uuid, p_invoice text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _svc(p_secret);
  update statements set status = 'invoiced', stripe_invoice_id = p_invoice where id = p_statement and status = 'locked';
end $$;

create function svc_invoice_status(p_secret text, p_invoice text, p_status text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _svc(p_secret);
  if p_status not in ('paid', 'failed') then perform _err('bad_status', 'paid / failed'); end if;
  update statements set status = p_status, paid_at = case when p_status = 'paid' then now() else paid_at end
  where stripe_invoice_id = p_invoice;
end $$;

-- ── 权限：public_ / mcp_ / adm_ / svc_ 给 anon（各自有凭证把关），其余收回 ────

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig, p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.prokind = 'f' and p.proname ~ '^(_|public_|mcp_|admin_|adm_|svc_)'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    if f.proname ~ '^(public_|mcp_|adm_|svc_)' then
      execute format('grant execute on function %s to anon, authenticated', f.sig);
    end if;
  end loop;
end $$;
