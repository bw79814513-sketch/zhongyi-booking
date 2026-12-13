-- 示范诊所（slug = demo）。真实医生上门开通时照这个改名字、床位数、出诊时间和服务时长。
-- 最后一列会返回 connector key 明文，只显示这一次：抄给医生、填进 Muse，别存进任何文件。
with c as (
  insert into clinics (slug, name_zh, name_en, phone, address)
  values ('demo', '示范中医诊所', 'Demo TCM Clinic', '604-000-0000', 'Vancouver, BC') returning id
), p as (
  insert into practitioners (clinic_id, name_zh, name_en, capacity)
  select id, '示范医生', 'Demo Practitioner', 2 from c returning id
), s as (
  insert into services (practitioner_id, kind, duration_minutes)
  select p.id, k.kind::service_kind, k.d from p, (values ('acupuncture', 45), ('herbal', 30), ('both', 60)) k(kind, d)
), w as (
  insert into working_hours (practitioner_id, weekday, start_time, end_time)
  select p.id, wd, t.s, t.e from p, generate_series(1, 6) wd,
    (values ('09:00'::time, '12:00'::time), ('14:00'::time, '18:00'::time)) t(s, e)
)
select p.id as practitioner_id, admin_mint_key(p.id, 'muse') as connector_key from p;
