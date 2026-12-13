-- 演示诊所的公开 key（只能操作 slug = demo 的示范诊所）。已在生产库执行过。
update clinics set is_demo = true where slug = 'demo';
insert into connector_keys (practitioner_id, label, key_hash, key_prefix)
select p.id, '演示（公开）', encode(extensions.digest('zy_demo_renhe_showcase_2026_public', 'sha256'), 'hex'), 'zy_demo_re'
from practitioners p join clinics c on c.id = p.clinic_id where c.slug = 'demo';
select public_demo_reset();
