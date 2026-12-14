-- _close_month：_statement_json 是 stable，和 _lock_statement 写在同一个表达式里时用的是语句开始时的快照，
-- 看不到刚插进去的那张账单，结果全是 null。拆成两条语句，第二条拿新快照。
create or replace function _close_month(p_month date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare pr record; sid uuid; out jsonb := '[]';
begin
  for pr in select p.id from practitioners p join clinics c on c.id = p.clinic_id
            where not c.is_demo and p.plan in ('active', 'pilot') loop
    sid := _lock_statement(pr.id, p_month);
    out := out || jsonb_build_array(_statement_json(sid));
  end loop;
  return out;
end $$;

-- 申请时勾了针灸和中药 = 两样都做，"针灸＋中药"也应该开着
create or replace function adm_approve(p_admin_key text, p_application_id uuid, p_slug text, p_pilot_days int default 28) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a record; r jsonb; pid uuid; acu boolean; herb boolean;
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
  acu := 'acupuncture' = any(a.services); herb := 'herbal' = any(a.services);
  if acu or herb then
    update services set active = case kind when 'acupuncture' then acu when 'herbal' then herb else acu and herb end
    where practitioner_id = pid;
  end if;
  update applications set status = 'approved', decided_at = now(), practitioner_id = pid where id = a.id;
  return r;
end $$;

revoke all on function _close_month(date) from public, anon, authenticated;
revoke all on function adm_approve(text, uuid, text, int) from public, anon, authenticated;
grant execute on function adm_approve(text, uuid, text, int) to anon, authenticated;
