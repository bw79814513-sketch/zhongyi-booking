-- 候补推送只推真的空位。
-- 演示时发现：先"明天下午 3 点以后不接诊"，再把王阿姨从明天 15:00 改走，
-- 系统把明天 15:00 推给了候补的林女士——可那个时间已经封掉了，她点链接也约不上。
create or replace function _offer_waitlist(p_practitioner uuid, p_kind service_kind, p_starts timestamptz) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  local_day date := (p_starts at time zone _tz(p_practitioner))::date;
  offered jsonb := '[]';
  w record;
  dur interval;
begin
  select make_interval(mins => duration_minutes) into dur from services
  where practitioner_id = p_practitioner and kind = p_kind;
  if dur is null or not _slot_is_open(p_practitioner, p_starts, p_starts + dur) then return '[]'; end if;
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
revoke all on function _offer_waitlist(uuid, service_kind, timestamptz) from public, anon, authenticated;
