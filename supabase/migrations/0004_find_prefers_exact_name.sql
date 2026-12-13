-- "王阿姨" 要先按名字直接找；只有直接找不到时才用"称呼 → 姓"的宽松规则。
-- 之前两条规则并列，演示数据里有"王阿姨"也有"王建国"，结果两个都被找出来。另外过了的预约不再出现。
create or replace function mcp_find_appointments(p_key text, p_query text, p_from date default null, p_to date default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  pid uuid := _practitioner_for_key(p_key);
  tz text := _tz(pid);
  f date := coalesce(p_from, _today(pid));
  t date := coalesce(p_to, coalesce(p_from, _today(pid)) + 30);
  q text := trim(coalesce(p_query, ''));
  digits text := regexp_replace(q, '[^0-9]', '', 'g');
  direct jsonb;
begin
  if length(q) = 0 then perform _err('bad_query', '请给出病人姓名、姓氏或电话'); end if;
  select jsonb_agg(_appointment_json(a.id) order by a.starts_at) into direct
  from appointments a join patients pt on pt.id = a.patient_id
  where a.practitioner_id = pid and a.status = 'booked' and a.ends_at > now()
    and a.starts_at >= f::timestamp at time zone tz and a.starts_at < (t + 1)::timestamp at time zone tz
    and (pt.name ilike '%' || q || '%' or (length(digits) >= 4 and pt.phone like '%' || digits || '%'));
  if direct is not null then return direct; end if;
  if q !~ '(阿姨|叔叔|先生|太太|女士|小姐|伯伯|奶奶|爷爷|老师)$' then return '[]'; end if;
  return coalesce((
    select jsonb_agg(_appointment_json(a.id) order by a.starts_at)
    from appointments a join patients pt on pt.id = a.patient_id
    where a.practitioner_id = pid and a.status = 'booked' and a.ends_at > now()
      and a.starts_at >= f::timestamp at time zone tz and a.starts_at < (t + 1)::timestamp at time zone tz
      and pt.name like left(q, 1) || '%'), '[]');
end $$;
revoke all on function mcp_find_appointments(text, text, date, date) from public;
grant execute on function mcp_find_appointments(text, text, date, date) to anon, authenticated;
