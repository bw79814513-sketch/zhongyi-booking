-- 账单上的病人名：只留第一个字 + 两个星号。英文名原来按长度打星，"L*********" 既难看又泄露名字长度。
create or replace function _statement_lines(p_practitioner uuid, p_month date)
returns table (appointment_id uuid, starts_at timestamptz, kind service_kind, patient_label text, billable boolean, amount_cad numeric)
language sql stable security definer set search_path = public as $$
  select a.id, a.starts_at, a.kind,
    left(pt.name, 1) || '**',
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
revoke all on function _statement_lines(uuid, date) from public, anon, authenticated;
