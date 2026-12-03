-- =====================================================================
--  WL Substitution System (ระบบจัดการสอนแทน บ้านวังลึก (ย.น.)) — รอบ 1
--  รันใน SQL Editor ของ "โปรเจกต์เดียวกับ WL Admin" (ต้องมี public.profiles และ public.is_admin() อยู่แล้ว)
--  รันซ้ำได้ ไม่แตะตารางของ WL Admin  ทุกตารางขึ้นต้นด้วย sub_ และเปิด RLS
-- =====================================================================

-- 1) สิทธิ์ผู้ใช้ของระบบสอนแทน
create table if not exists public.sub_users (
  user_id      uuid primary key references auth.users(id) on delete cascade,
  role         text not null check (role in ('admin','academic','requester')),
  teacher_name text not null default '',
  updated_at   timestamptz not null default now()
);
comment on column public.sub_users.role is 'admin = ผู้ดูแลระบบ, academic = ฝ่ายวิชาการ, requester = ผู้ขอลา';

alter table public.sub_users add column if not exists staff_id uuid;   -- ผูกกับตาราง staff กลาง (WL Academic) แบบอ่อน ไม่มี FK

-- 2) ตารางสอนที่นำเข้าจาก WL Scheduler (เก็บทั้งชุดเป็น jsonb)
create table if not exists public.sub_timetables (
  id            uuid primary key default gen_random_uuid(),
  academic_year int  not null,
  term          int  not null check (term in (1,2,3)),
  name          text not null default '',
  source        text not null default 'json',
  data          jsonb not null,
  is_active     boolean not null default false,
  imported_by   uuid default auth.uid(),
  imported_at   timestamptz not null default now()
);
create unique index if not exists sub_timetables_one_active on public.sub_timetables (is_active) where is_active;

-- 3) คำขอลา/ขอสอนแทน จากผู้ขอลา
create table if not exists public.sub_requests (
  id            uuid primary key default gen_random_uuid(),
  teacher_name  text not null,
  date_from     date not null,
  date_to       date not null,
  periods       int[] not null default '{}',      -- ว่าง = ทั้งวัน
  leave_type    text not null default 'ไม่ระบุ',
  reason        text not null default '',
  status        text not null default 'pending' check (status in ('pending','approved','rejected','cancelled')),
  requested_by  uuid default auth.uid() references auth.users(id) on delete set null,
  decided_by    uuid references auth.users(id) on delete set null,
  decided_at    timestamptz,
  decision_note text not null default '',
  created_at    timestamptz not null default now(),
  check (date_to >= date_from)
);

-- 4) รายการสอนแทน (1 แถว = 1 คาบ)
create table if not exists public.sub_records (
  id                 uuid primary key default gen_random_uuid(),
  request_id         uuid references public.sub_requests(id) on delete cascade,
  sub_date           date not null,
  academic_year      int  not null,
  term               int  not null,
  period             int  not null check (period between 1 and 12),
  absent_teacher     text not null,
  leave_type         text not null default 'ไม่ระบุ',
  grade              text not null default '',
  subject            text not null default '',
  substitute_teacher text not null default '',     -- ว่าง = ไม่ต้องสอนแทน
  status             text not null default 'confirmed' check (status in ('proposed','confirmed')),
  source             text not null default 'manual' check (source in ('assist','manual','request')),
  note               text not null default '',
  created_by         uuid default auth.uid() references auth.users(id) on delete set null,
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now()
);
create index if not exists sub_records_date on public.sub_records (sub_date);
create index if not exists sub_records_req  on public.sub_records (request_id);
-- ครูสอนแทนซ้อนคาบ: ตรวจด้วย trigger sub_records_check_double (รอบ 11) — เดิมเป็น unique index ซึ่งสร้างซ้ำไม่ได้เมื่อมีข้อมูลคาบคู่แล้ว

-- 5) ข้อมูลครูสำหรับแบบพิมพ์ (กรอกเองที่หน้า "ข้อมูลของฉัน")
alter table public.sub_users add column if not exists full_name      text not null default '';  -- มีคำนำหน้า เช่น นายวรากร ตรงต่อกิจ
alter table public.sub_users add column if not exists position       text not null default '';  -- ใช้ในใบลา เช่น ครูชำนาญการ
alter table public.sub_users add column if not exists position_short text not null default '';  -- ใช้ในบันทึกการสอนแทน เช่น ครู คศ.2
alter table public.sub_users add column if not exists phone          text not null default '';
alter table public.sub_requests add column if not exists contact     text not null default '';  -- ระหว่างลาติดต่อได้ที่

-- 6) ตั้งค่าแบบพิมพ์ (มีแถวเดียว)
create table if not exists public.sub_settings (
  id                 int primary key default 1 check (id = 1),
  district           text not null default '',
  area_office        text not null default '',
  personnel_name     text not null default '',
  personnel_position text not null default 'หัวหน้าฝ่ายบริหารงานบุคคล',
  academic_name      text not null default '',
  academic_position  text not null default 'งานพัฒนากระบวนการเรียนรู้',
  director_name      text not null default '',
  director_position  text not null default 'ผู้อำนวยการโรงเรียนบ้านวังลึก(ยุวนาฏชนูทิศ)',
  updated_at         timestamptz not null default now()
);
insert into public.sub_settings (id) values (1) on conflict (id) do nothing;

-- ---------------------------------------------------------------------
-- ฟังก์ชันสิทธิ์
-- ---------------------------------------------------------------------
-- ผู้ดูแลของ WL Admin (profiles.role = 'admin') เป็นผู้ดูแลระบบสอนแทนโดยอัตโนมัติ ถ้ายังไม่ได้กำหนดสิทธิ์ไว้
create or replace function public.sub_role() returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select role from public.sub_users where user_id = auth.uid()),
                  case when public.is_admin() then 'admin' end)
$$;
create or replace function public.sub_is_admin() returns boolean
language sql stable security definer set search_path = public as $$ select coalesce(public.sub_role() = 'admin', false) $$;
create or replace function public.sub_is_staff() returns boolean
language sql stable security definer set search_path = public as $$ select coalesce(public.sub_role() in ('admin','academic'), false) $$;
create or replace function public.sub_is_member() returns boolean
language sql stable security definer set search_path = public as $$ select public.sub_role() is not null $$;
create or replace function public.sub_my_teacher() returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select teacher_name from public.sub_users where user_id = auth.uid()), '')
$$;

-- บันทึกข้อมูลครูของตัวเอง (แก้สิทธิ์/ชื่อครูในตารางสอนไม่ได้)
create or replace function public.sub_save_profile(p_full_name text, p_position text, p_position_short text, p_phone text)
returns void language plpgsql security definer set search_path = public as $$
declare r text := public.sub_role();
begin
  if r is null then raise exception 'ไม่มีสิทธิ์ทำรายการนี้'; end if;
  insert into public.sub_users (user_id, role, full_name, position, position_short, phone)
  values (auth.uid(), r, coalesce(p_full_name,''), coalesce(p_position,''), coalesce(p_position_short,''), coalesce(p_phone,''))
  on conflict (user_id) do update set full_name = excluded.full_name, position = excluded.position,
    position_short = excluded.position_short, phone = excluded.phone;
end $$;

-- ข้อมูลสำหรับจัดอันดับครูสอนแทน (ไม่ส่งประเภทการลา/เหตุผลของคนอื่น)
create or replace function public.sub_rank_data() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not public.sub_is_member() then null else jsonb_build_object(
    'records', coalesce((select jsonb_agg(jsonb_build_object(
        'd', sub_date, 'p', period, 'a', absent_teacher, 's', substitute_teacher, 'st', status, 'r', request_id))
      from public.sub_records), '[]'::jsonb),
    'requests', coalesce((select jsonb_agg(jsonb_build_object(
        'id', id, 't', teacher_name, 'from', date_from, 'to', date_to, 'periods', periods))
      from public.sub_requests where status in ('pending','approved')), '[]'::jsonb)
  ) end
$$;

-- รายชื่อบัญชีทั้งหมด (จาก WL Admin) + สิทธิ์ในระบบสอนแทน — เฉพาะผู้ดูแลระบบ (ถูกแทนด้วยรุ่นใหม่ในส่วนรอบ 2 ด้านล่าง)
drop function if exists public.sub_list_users();
create function public.sub_list_users()
returns table (user_id uuid, email text, full_name text, role text, teacher_name text)
language sql stable security definer set search_path = public as $$
  select p.id, p.email, p.full_name, s.role, s.teacher_name
  from public.profiles p left join public.sub_users s on s.user_id = p.id
  where public.sub_is_admin()
  order by p.full_name, p.email
$$;

-- ---------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------
alter table public.sub_users      enable row level security;
alter table public.sub_timetables enable row level security;
alter table public.sub_requests   enable row level security;
alter table public.sub_records    enable row level security;
alter table public.sub_settings   enable row level security;

do $$ declare r record; begin
  for r in select policyname, tablename from pg_policies
           where schemaname = 'public' and tablename in ('sub_users','sub_timetables','sub_requests','sub_records','sub_settings') loop
    execute format('drop policy %I on public.%I', r.policyname, r.tablename);
  end loop;
end $$;

-- sub_users
create policy sub_users_read  on public.sub_users for select using (user_id = auth.uid() or public.sub_is_admin());
create policy sub_users_admin on public.sub_users for all    using (public.sub_is_admin()) with check (public.sub_is_admin());

-- sub_settings
create policy sub_set_read  on public.sub_settings for select using (public.sub_is_member());
create policy sub_set_admin on public.sub_settings for update using (public.sub_is_admin()) with check (public.sub_is_admin());

-- sub_timetables
create policy sub_tt_read  on public.sub_timetables for select using (public.sub_is_member());
create policy sub_tt_staff on public.sub_timetables for all    using (public.sub_is_staff()) with check (public.sub_is_staff());

-- sub_requests
create policy sub_req_read on public.sub_requests for select
  using (public.sub_is_staff() or requested_by = auth.uid());
create policy sub_req_insert on public.sub_requests for insert
  with check (public.sub_is_member() and requested_by = auth.uid() and status in ('pending','approved')
              and (public.sub_is_staff() or teacher_name = public.sub_my_teacher()));
create policy sub_req_staff on public.sub_requests for update
  using (public.sub_is_staff()) with check (public.sub_is_staff());
create policy sub_req_cancel on public.sub_requests for update
  using (requested_by = auth.uid() and status in ('pending','approved'))
  with check (requested_by = auth.uid() and status in ('pending','cancelled') and teacher_name = public.sub_my_teacher());
create policy sub_req_delete on public.sub_requests for delete using (public.sub_is_staff());

-- sub_records
create policy sub_rec_read on public.sub_records for select using (
  public.sub_is_staff()
  or exists (select 1 from public.sub_requests q where q.id = request_id and q.requested_by = auth.uid()));
create policy sub_rec_staff_ins on public.sub_records for insert with check (public.sub_is_staff());
create policy sub_rec_staff_upd on public.sub_records for update using (public.sub_is_staff()) with check (public.sub_is_staff());
-- ลบ: ผู้ดูแลระบบลบได้ทุกรายการ · ฝ่ายวิชาการลบได้เฉพาะรายการของคำขอ (ตอนไม่อนุมัติคำขอ)
create policy sub_rec_del on public.sub_records for delete using (
  public.sub_is_admin() or (public.sub_is_staff() and request_id is not null));
-- ผู้ขอลา: เลือกครูสอนแทนเองมีผลทันที (เฉพาะคำขอของตัวเอง)
create policy sub_rec_req_ins on public.sub_records for insert with check (
  source = 'request' and status in ('proposed','confirmed') and created_by = auth.uid()
  and absent_teacher = public.sub_my_teacher()
  and exists (select 1 from public.sub_requests q
              where q.id = request_id and q.requested_by = auth.uid() and q.status in ('pending','approved')));
-- ผู้ขอลายกเลิกคำขอของตัวเอง -> ลบรายการของคำขอนั้น
create policy sub_rec_req_del on public.sub_records for delete using (
  source = 'request' and created_by = auth.uid()
  and exists (select 1 from public.sub_requests q
              where q.id = request_id and q.requested_by = auth.uid() and q.status in ('pending','approved')));

-- updated_at
create or replace function public.sub_touch() returns trigger language plpgsql as $$
begin new.updated_at = now(); return new; end $$;
drop trigger if exists sub_records_touch on public.sub_records;
create trigger sub_records_touch before update on public.sub_records for each row execute function public.sub_touch();
drop trigger if exists sub_users_touch on public.sub_users;
create trigger sub_users_touch before update on public.sub_users for each row execute function public.sub_touch();

grant execute on function public.sub_role(), public.sub_is_admin(), public.sub_is_staff(), public.sub_is_member(),
  public.sub_my_teacher(), public.sub_rank_data(), public.sub_list_users(),
  public.sub_save_profile(text, text, text, text) to authenticated;

-- =====================================================================
--  รอบ 2 ส่วนที่ 3: Audit log (บันทึกการใช้งาน) + ข้อมูลผู้ใช้เพิ่มเติม
-- =====================================================================
create table if not exists public.sub_audit (
  id       bigint generated always as identity primary key,
  at       timestamptz not null default now(),
  user_id  uuid,
  email    text not null default '',
  tbl      text not null,
  op       text not null check (op in ('INSERT','UPDATE','DELETE')),
  row_id   text not null default '',
  old_data jsonb,
  new_data jsonb
);
create index if not exists sub_audit_at on public.sub_audit (at desc);
alter table public.sub_audit enable row level security;
drop policy if exists sub_audit_read on public.sub_audit;
-- ผู้ดูแลระบบอ่านได้อย่างเดียว (ไม่มี policy เพิ่ม/แก้/ลบ — trigger เป็นผู้เขียนเท่านั้น)
create policy sub_audit_read on public.sub_audit for select using (public.sub_is_admin());
revoke insert, update, delete, truncate on public.sub_audit from anon, authenticated;

create or replace function public.sub_audit_trg() returns trigger
language plpgsql security definer set search_path = public as $$
declare o jsonb; n jsonb; j jsonb;
begin
  if tg_op <> 'INSERT' then o := to_jsonb(old); end if;
  if tg_op <> 'DELETE' then n := to_jsonb(new); end if;
  if tg_table_name = 'sub_timetables' then o := o - 'data'; n := n - 'data'; end if;  -- ไม่เก็บก้อนตารางสอน
  if tg_op = 'UPDATE' and (o - 'updated_at') = (n - 'updated_at') then return null; end if;  -- ไม่มีอะไรเปลี่ยน
  j := coalesce(n, o);
  insert into public.sub_audit (user_id, email, tbl, op, row_id, old_data, new_data)
  values (auth.uid(), coalesce(auth.jwt() ->> 'email', ''), tg_table_name, tg_op,
          coalesce(j ->> 'id', j ->> 'user_id', ''), o, n);
  return null;
end $$;

do $$ declare t text; begin
  foreach t in array array['sub_records','sub_requests','sub_users','sub_settings','sub_timetables'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.sub_audit_trg()', t || '_audit', t);
  end loop;
end $$;

-- รายชื่อผู้ใช้: เพิ่มข้อมูลแบบพิมพ์ (ชื่อ-สกุล ตำแหน่ง เบอร์โทร) เพื่อดูว่าใครยังไม่กรอก
drop function if exists public.sub_list_users();
create function public.sub_list_users()
returns table (user_id uuid, email text, full_name text, role text, teacher_name text,
               print_name text, "position" text, position_short text, phone text, staff_id uuid)
language sql stable security definer set search_path = public as $$
  select p.id, p.email, p.full_name, s.role, s.teacher_name, s.full_name, s.position, s.position_short, s.phone, s.staff_id
  from public.profiles p left join public.sub_users s on s.user_id = p.id
  where public.sub_is_admin()
  order by p.full_name, p.email
$$;
grant execute on function public.sub_list_users() to authenticated;

-- =====================================================================
--  รอบ 2 ส่วนที่ 2: รายงาน — ฝ่ายวิชาการ/ผู้ดูแลพิมพ์บันทึกการสอนแทนแทนครู (ต้องใช้ชื่อ-ตำแหน่งของครูที่ลา)
-- =====================================================================
create or replace function public.sub_teacher_profiles()
returns table (teacher_name text, full_name text, position_short text)
language sql stable security definer set search_path = public as $$
  select teacher_name, full_name, position_short from public.sub_users
  where public.sub_is_staff() and teacher_name <> ''
$$;
grant execute on function public.sub_teacher_profiles() to authenticated;

-- =====================================================================
--  รอบ 3 ส่วนที่ 1: ทะเบียนการลาของครู (sub_leaves) + ประเภท/โควตา + วันหยุด
--  รันซ้ำได้ · ไม่แก้/ลบข้อมูลเดิม · คำขอลาเดิมถูกนำเข้าทะเบียนอัตโนมัติ
-- =====================================================================

-- ผูกบัญชีกับตาราง staff กลาง (WL Academic) — ผูกแบบอ่อน ไม่มี FK เพื่อให้ใช้ได้แม้ยังไม่ได้ติดตั้ง WL Academic
alter table public.sub_users add column if not exists staff_id uuid;

-- ประเภทการลา + โควตาต่อปีงบประมาณ (ว่าง = ไม่จำกัด/ไม่ตรวจ) · ผู้ดูแลระบบแก้ได้ที่เมนู "ตั้งค่า"
create table if not exists public.sub_leave_types (
  leave_type    text primary key,
  quota_days    numeric(6,1),
  calendar_days boolean not null default false,   -- true = นับวันปฏิทิน (รวมเสาร์-อาทิตย์/วันหยุด) เช่น ลาคลอด
  sort_order    int not null default 0,
  active        boolean not null default true
);
insert into public.sub_leave_types (leave_type, quota_days, calendar_days, sort_order) values
  ('ลาป่วย', null, false, 1), ('ลากิจ', null, false, 2), ('ลาพักผ่อน', 10, false, 3), ('ไปราชการ', null, false, 4),
  ('ลาคลอด', 90, true, 5), ('ลาไปช่วยเหลือภริยาที่คลอดบุตร', 15, false, 6), ('ลาอุปสมบท/ลาไปประกอบพิธีฮัจย์', 120, true, 7),
  ('ไม่ระบุ', null, false, 9)
on conflict (leave_type) do nothing;

-- วันหยุดราชการ/วันหยุดของโรงเรียน (ไม่นับเป็นวันลา ยกเว้นประเภทที่นับวันปฏิทิน)
create table if not exists public.sub_holidays (
  day  date primary key,
  name text not null default ''
);

-- จำนวนวันลา (วันทำการ จ.-ศ. หักวันหยุด · ครึ่งวัน = 0.5 · ประเภทนับวันปฏิทินนับทุกวัน)
create or replace function public.sub_leave_days(p_from date, p_to date, p_type text, p_half text)
returns numeric language sql stable set search_path = public as $$
  select case
    when p_to < p_from then 0
    when coalesce(p_half, '') <> '' then 0.5
    else coalesce((select count(*) from generate_series(p_from, p_to, interval '1 day') g(d)
      where coalesce((select calendar_days from public.sub_leave_types where leave_type = p_type), false)
         or (extract(isodow from g.d) < 6 and not exists (select 1 from public.sub_holidays h where h.day = g.d::date))), 0)
  end
$$;

-- ทะเบียนการลา (1 แถว = การลา 1 ครั้ง) · ไม่จำเป็นต้องมีการสอนแทน
create table if not exists public.sub_leaves (
  id           uuid primary key default gen_random_uuid(),
  teacher_name text not null,
  leave_type   text not null default 'ไม่ระบุ',
  date_from    date not null,
  date_to      date not null,
  half         text not null default '' check (half in ('', 'am', 'pm')),   -- ครึ่งวันเช้า/บ่าย (ต้องลาวันเดียว)
  days         numeric(6,1) not null default 0,                              -- คำนวณโดย trigger
  reason       text not null default '',
  contact      text not null default '',
  has_cert     boolean not null default false,                               -- มีใบรับรองแพทย์
  note         text not null default '',
  status       text not null default 'approved' check (status in ('pending','approved','rejected','cancelled')),
  request_id   uuid references public.sub_requests(id) on delete set null,
  created_by   uuid default auth.uid() references auth.users(id) on delete set null,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  check (date_to >= date_from),
  check (half = '' or date_to = date_from)
);
create index if not exists sub_leaves_teacher on public.sub_leaves (teacher_name, date_from);
create index if not exists sub_leaves_from    on public.sub_leaves (date_from);
create unique index if not exists sub_leaves_request on public.sub_leaves (request_id) where request_id is not null;

create or replace function public.sub_leaves_before() returns trigger language plpgsql as $$
begin
  new.days := public.sub_leave_days(new.date_from, new.date_to, new.leave_type, new.half);
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists sub_leaves_before on public.sub_leaves;
create trigger sub_leaves_before before insert or update on public.sub_leaves for each row execute function public.sub_leaves_before();

-- คำขอลา/ขอสอนแทน -> ลงทะเบียนการลาอัตโนมัติ และตามสถานะของคำขอ (แก้ไขรายการในทะเบียนเองได้ ไม่ถูกเขียนทับ ยกเว้นสถานะ)
create or replace function public.sub_leave_sync() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    insert into public.sub_leaves (teacher_name, leave_type, date_from, date_to, reason, contact, status, request_id, created_by)
    values (new.teacher_name, new.leave_type, new.date_from, new.date_to, new.reason, new.contact, new.status, new.id, new.requested_by)
    on conflict (request_id) where request_id is not null do nothing;
  else
    update public.sub_leaves set status = new.status where request_id = new.id and status <> new.status;
  end if;
  return null;
end $$;
drop trigger if exists sub_requests_leave_sync on public.sub_requests;
create trigger sub_requests_leave_sync after insert or update on public.sub_requests for each row execute function public.sub_leave_sync();

-- นำเข้าคำขอเดิมที่ยังไม่อยู่ในทะเบียน (รันซ้ำได้)
insert into public.sub_leaves (teacher_name, leave_type, date_from, date_to, reason, contact, status, request_id, created_by, created_at)
select r.teacher_name, r.leave_type, r.date_from, r.date_to, r.reason, r.contact, r.status, r.id, r.requested_by, r.created_at
from public.sub_requests r
where not exists (select 1 from public.sub_leaves l where l.request_id = r.id);

-- RLS
alter table public.sub_leave_types enable row level security;
alter table public.sub_holidays    enable row level security;
alter table public.sub_leaves      enable row level security;
do $$ declare r record; begin
  for r in select policyname, tablename from pg_policies
           where schemaname = 'public' and tablename in ('sub_leave_types','sub_holidays','sub_leaves') loop
    execute format('drop policy %I on public.%I', r.policyname, r.tablename);
  end loop;
end $$;
create policy sub_lt_read  on public.sub_leave_types for select using (public.sub_is_member());
create policy sub_lt_admin on public.sub_leave_types for all    using (public.sub_is_admin()) with check (public.sub_is_admin());
create policy sub_hd_read  on public.sub_holidays    for select using (public.sub_is_member());
create policy sub_hd_admin on public.sub_holidays    for all    using (public.sub_is_admin()) with check (public.sub_is_admin());
-- ทะเบียนการลา: ฝ่ายวิชาการ/ผู้ดูแลเห็น/เพิ่ม/แก้ได้ทุกคน (ลบได้เฉพาะผู้ดูแลระบบ) · ครูเห็น/บันทึกได้เฉพาะของตัวเอง (บันทึกเองต้องรอตรวจ = pending)
create policy sub_lv_read on public.sub_leaves for select
  using (public.sub_is_staff() or teacher_name = public.sub_my_teacher() or created_by = auth.uid());
create policy sub_lv_staff_ins on public.sub_leaves for insert with check (public.sub_is_staff());
create policy sub_lv_staff_upd on public.sub_leaves for update using (public.sub_is_staff()) with check (public.sub_is_staff());
create policy sub_lv_ins on public.sub_leaves for insert
  with check (public.sub_is_member() and created_by = auth.uid() and status = 'pending' and request_id is null
              and teacher_name = public.sub_my_teacher());
create policy sub_lv_upd on public.sub_leaves for update
  using (created_by = auth.uid() and status = 'pending' and request_id is null)
  with check (created_by = auth.uid() and status = 'pending' and request_id is null and teacher_name = public.sub_my_teacher());
create policy sub_lv_del on public.sub_leaves for delete
  using (public.sub_is_admin() or (created_by = auth.uid() and status = 'pending' and request_id is null));

-- audit: เพิ่มตารางใหม่ (และรองรับตารางที่ไม่มี id)
create or replace function public.sub_audit_trg() returns trigger
language plpgsql security definer set search_path = public as $$
declare o jsonb; n jsonb; j jsonb;
begin
  if tg_op <> 'INSERT' then o := to_jsonb(old); end if;
  if tg_op <> 'DELETE' then n := to_jsonb(new); end if;
  if tg_table_name = 'sub_timetables' then o := o - 'data'; n := n - 'data'; end if;
  if tg_op = 'UPDATE' and (o - 'updated_at') = (n - 'updated_at') then return null; end if;
  j := coalesce(n, o);
  insert into public.sub_audit (user_id, email, tbl, op, row_id, old_data, new_data)
  values (auth.uid(), coalesce(auth.jwt() ->> 'email', ''), tg_table_name, tg_op,
          coalesce(j ->> 'id', j ->> 'user_id', j ->> 'day', j ->> 'leave_type', ''), o, n);
  return null;
end $$;
do $$ declare t text; begin
  foreach t in array array['sub_leaves','sub_leave_types','sub_holidays'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.sub_audit_trg()', t || '_audit', t);
  end loop;
end $$;

grant execute on function public.sub_leave_days(date, date, text, text) to authenticated;

-- =====================================================================
--  รอบ 4: แยก 2 ระบบ (งานบุคคล: ลา / งานวิชาการ: สอนแทน) · สิทธิ์หลายหน้าที่ · การอนุญาตใบลา 2 แบบ · แจ้งเตือนในแอป
--  รันซ้ำได้
-- =====================================================================

-- 1) หน้าที่ (duties): ทุกคนที่มีแถวใน sub_users เป็น "ครู" · หน้าที่เสริมเลือกได้หลายอย่าง
--    admin = ผู้ดูแลระบบ (ทุกอย่าง) · academic = ฝ่ายวิชาการ · hr = งานบุคคล · director = ผู้อำนวยการ
alter table public.sub_users add column if not exists duties text[] not null default '{}';
alter table public.sub_users alter column role set default 'requester';
update public.sub_users set duties = array[role] where role in ('admin','academic') and cardinality(duties) = 0;

-- role (เดิม) คำนวณจาก duties เพื่อให้นโยบายเดิมใช้ต่อได้ · ถ้า duties ว่างแต่ role เป็น admin/academic (ข้อมูลเก่า) ให้เติม duties
create or replace function public.sub_users_roles() returns trigger language plpgsql as $$
begin
  if cardinality(new.duties) = 0 and new.role in ('admin','academic') then new.duties := array[new.role]; end if;
  new.role := case when 'admin' = any(new.duties) then 'admin' when 'academic' = any(new.duties) then 'academic' else 'requester' end;
  return new;
end $$;
drop trigger if exists sub_users_roles on public.sub_users;
create trigger sub_users_roles before insert or update on public.sub_users for each row execute function public.sub_users_roles();

create or replace function public.sub_duties() returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce((select duties from public.sub_users where user_id = auth.uid()),
                  case when public.is_admin() then array['admin'] else '{}'::text[] end)
$$;
-- มีหน้าที่นี้ (ผู้ดูแลระบบมีทุกหน้าที่)
create or replace function public.sub_has(d text) returns boolean
language sql stable security definer set search_path = public as $$
  select d = any(public.sub_duties()) or 'admin' = any(public.sub_duties())
$$;
create or replace function public.sub_is_hr() returns boolean language sql stable as $$ select public.sub_has('hr') $$;
create or replace function public.sub_is_director() returns boolean language sql stable as $$ select public.sub_has('director') $$;
grant execute on function public.sub_duties(), public.sub_has(text), public.sub_is_hr(), public.sub_is_director() to authenticated;

-- 2) การอนุญาตใบลา: global (ตั้งต้น = มีผลทันที) + กำหนดรายประเภทได้
alter table public.sub_settings add column if not exists leave_approval text not null default 'immediate' check (leave_approval in ('immediate','director'));
alter table public.sub_leave_types add column if not exists approval text check (approval in ('immediate','director'));  -- ว่าง = ใช้ค่ากลาง

create or replace function public.sub_leave_mode(p_type text) returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select approval from public.sub_leave_types where leave_type = p_type),
                  (select leave_approval from public.sub_settings where id = 1), 'immediate')
$$;

do $$ begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'sub_leaves' and column_name = 'signed_at') then
    alter table public.sub_leaves add column signed_at timestamptz;        -- เซ็นเอกสารกระดาษแล้ว
    alter table public.sub_leaves add column checked_by uuid references auth.users(id) on delete set null;   -- งานบุคคลตรวจแล้ว
    alter table public.sub_leaves add column checked_at timestamptz;
    alter table public.sub_leaves add column decided_by uuid references auth.users(id) on delete set null;  -- ผอ. อนุญาต/ไม่อนุญาตในระบบ
    alter table public.sub_leaves add column decided_at timestamptz;
    alter table public.sub_leaves add column decision_note text not null default '';
    -- ครั้งเดียว: สถานะเดิม "pending" ของใบลาที่มาจากคำขอ หมายถึงยังจัดครูสอนแทนไม่ครบ ไม่ใช่รออนุญาต -> ถือว่ามีผลแล้ว
    update public.sub_leaves set status = 'approved' where status = 'pending' and request_id is not null;
  end if;
end $$;

-- ตั้งสถานะตามโหมด: ผู้ที่ไม่ใช่งานบุคคล/ผอ. (คือครูบันทึกเอง) -> โหมด director = รออนุญาต · โหมด immediate = มีผลทันที
create or replace function public.sub_leaves_before() returns trigger language plpgsql as $$
begin
  new.days := public.sub_leave_days(new.date_from, new.date_to, new.leave_type, new.half);
  new.updated_at := now();
  if auth.uid() is not null and not (public.sub_is_hr() or public.sub_is_director()) and new.status <> 'cancelled' then
    new.status := case when public.sub_leave_mode(new.leave_type) = 'director' then 'pending' else 'approved' end;
    if tg_op = 'UPDATE' then new.signed_at := old.signed_at; new.checked_at := old.checked_at; new.checked_by := old.checked_by;
      new.decided_at := old.decided_at; new.decided_by := old.decided_by; new.decision_note := old.decision_note; end if;
  end if;
  return new;
end $$;

-- คำขอ -> ทะเบียน: สถานะการลาไม่ผูกกับการจัดสอนแทนอีกต่อไป (ยกเว้นยกเลิก)
create or replace function public.sub_leave_sync() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    insert into public.sub_leaves (teacher_name, leave_type, date_from, date_to, reason, contact, status, request_id, created_by)
    values (new.teacher_name, new.leave_type, new.date_from, new.date_to, new.reason, new.contact, 'approved', new.id, new.requested_by)
    on conflict (request_id) where request_id is not null do nothing;
  elsif new.status = 'cancelled' and old.status <> 'cancelled' then
    update public.sub_leaves set status = 'cancelled' where request_id = new.id and status <> 'cancelled';
  end if;
  return null;
end $$;

-- 3) ซ่อนเหตุผล/ที่ติดต่อของคำขอจากทุกคนผ่าน API (ฝ่ายวิชาการไม่เห็น) — เหตุผลอยู่ในทะเบียนการลา (sub_leaves) ซึ่งเห็นได้เฉพาะงานบุคคล/ผอ./เจ้าตัว
--    หมายเหตุ: ถ้าเพิ่มคอลัมน์ใหม่ใน sub_requests ต้อง grant select (คอลัมน์) ให้ authenticated ด้วย
revoke select on public.sub_requests from anon, authenticated;
grant select (id, teacher_name, date_from, date_to, periods, leave_type, status, requested_by, decided_by, decided_at, decision_note, created_at)
  on public.sub_requests to authenticated;

-- 4) นโยบายใหม่ของทะเบียนการลา/ประเภท/วันหยุด (งานบุคคลจัดการ · ฝ่ายวิชาการไม่อ่านตารางนี้โดยตรง)
do $$ declare r record; begin
  for r in select policyname, tablename from pg_policies
           where schemaname = 'public' and tablename in ('sub_leave_types','sub_holidays','sub_leaves') loop
    execute format('drop policy %I on public.%I', r.policyname, r.tablename);
  end loop;
end $$;
create policy sub_lt_read  on public.sub_leave_types for select using (public.sub_is_member());
create policy sub_lt_hr    on public.sub_leave_types for all    using (public.sub_is_hr()) with check (public.sub_is_hr());
create policy sub_hd_read  on public.sub_holidays    for select using (public.sub_is_member());
create policy sub_hd_hr    on public.sub_holidays    for all    using (public.sub_is_hr()) with check (public.sub_is_hr());
create policy sub_lv_read on public.sub_leaves for select
  using (public.sub_is_hr() or public.sub_is_director() or teacher_name = public.sub_my_teacher() or created_by = auth.uid());
create policy sub_lv_hr_ins on public.sub_leaves for insert with check (public.sub_is_hr());
create policy sub_lv_hr_upd on public.sub_leaves for update using (public.sub_is_hr()) with check (public.sub_is_hr());
create policy sub_lv_ins on public.sub_leaves for insert
  with check (public.sub_is_member() and created_by = auth.uid() and request_id is null and teacher_name = public.sub_my_teacher());
create policy sub_lv_upd on public.sub_leaves for update
  using (created_by = auth.uid() and request_id is null and status in ('pending','approved'))
  with check (created_by = auth.uid() and request_id is null and teacher_name = public.sub_my_teacher());
create policy sub_lv_del on public.sub_leaves for delete
  using (public.sub_is_admin() or (created_by = auth.uid() and status = 'pending' and request_id is null));

-- 5) ผู้ดูแลการลา (RPC: สิทธิ์ตรวจในฟังก์ชัน)
create or replace function public.sub_leave_decide(p_id uuid, p_status text, p_note text default '') returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.sub_is_director() then raise exception 'ไม่มีสิทธิ์ทำรายการนี้'; end if;
  if p_status not in ('approved','rejected') then raise exception 'สถานะไม่ถูกต้อง'; end if;
  update public.sub_leaves set status = p_status, decided_by = auth.uid(), decided_at = now(), decision_note = coalesce(p_note, '')
  where id = p_id and status <> 'cancelled';
end $$;
create or replace function public.sub_leave_check(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.sub_is_hr() then raise exception 'ไม่มีสิทธิ์ทำรายการนี้'; end if;
  update public.sub_leaves set checked_by = auth.uid(), checked_at = now() where id = p_id;
end $$;
create or replace function public.sub_leave_sign(p_id uuid, p_signed boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.sub_is_hr() then raise exception 'ไม่มีสิทธิ์ทำรายการนี้'; end if;
  update public.sub_leaves set signed_at = case when p_signed then now() end where id = p_id;
end $$;
-- ข้อมูลการลาแบบไม่มีเหตุผล/ที่ติดต่อ/ใบรับรองแพทย์ สำหรับฝ่ายวิชาการ (ครูทั่วไปได้เฉพาะของตัวเอง)
create or replace function public.sub_leave_public(p_from date, p_to date)
returns table (id uuid, teacher_name text, leave_type text, date_from date, date_to date, half text, days numeric, status text, request_id uuid)
language sql stable security definer set search_path = public as $$
  select l.id, l.teacher_name, l.leave_type, l.date_from, l.date_to, l.half, l.days, l.status, l.request_id
  from public.sub_leaves l
  where public.sub_is_member() and l.date_from between p_from and p_to
    and (public.sub_has('academic') or public.sub_has('hr') or public.sub_has('director') or l.teacher_name = public.sub_my_teacher())
  order by l.date_from
$$;
grant execute on function public.sub_leave_decide(uuid, text, text), public.sub_leave_check(uuid), public.sub_leave_sign(uuid, boolean),
  public.sub_leave_public(date, date), public.sub_leave_mode(text) to authenticated;

-- 6) รายชื่อผู้ใช้: เพิ่มคอลัมน์ duties
drop function if exists public.sub_list_users();
create function public.sub_list_users()
returns table (user_id uuid, email text, full_name text, role text, teacher_name text,
               print_name text, "position" text, position_short text, phone text, staff_id uuid, duties text[], has_account boolean)
language sql stable security definer set search_path = public as $$
  select p.id, p.email, p.full_name, s.role, s.teacher_name, s.full_name, s.position, s.position_short, s.phone, s.staff_id, s.duties,
         exists (select 1 from auth.users a where a.id = p.id)
  from public.profiles p left join public.sub_users s on s.user_id = p.id
  where public.sub_is_admin()
  order by p.full_name, p.email
$$;
grant execute on function public.sub_list_users() to authenticated;

-- 7) แจ้งเตือนในแอป
create table if not exists public.sub_notifications (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references auth.users(id) on delete cascade,
  kind       text not null,
  title      text not null,
  body       text not null default '',
  link       text not null default '',          -- hash ของหน้าในแอป เช่น approvals
  dedupe_key text,
  read_at    timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists sub_notif_user on public.sub_notifications (user_id, created_at desc);
create unique index if not exists sub_notif_dedupe on public.sub_notifications (user_id, dedupe_key) where dedupe_key is not null;
alter table public.sub_notifications enable row level security;
drop policy if exists sub_notif_read on public.sub_notifications;
create policy sub_notif_read on public.sub_notifications for select using (user_id = auth.uid());
revoke insert, update, delete, truncate on public.sub_notifications from anon, authenticated;
do $$ begin alter publication supabase_realtime add table public.sub_notifications; exception when others then null; end $$;

create or replace function public.sub_notif_read(p_ids bigint[] default null) returns void
language sql security definer set search_path = public as $$
  update public.sub_notifications set read_at = now()
  where user_id = auth.uid() and read_at is null and (p_ids is null or id = any(p_ids))
$$;
grant execute on function public.sub_notif_read(bigint[]) to authenticated;

-- ส่งถึงผู้มีหน้าที่นั้น (ถ้าไม่มีใครมีหน้าที่นั้นเลย ส่งถึงผู้ดูแลระบบ) · ไม่ส่งถึงผู้ที่ทำรายการเอง
create or replace function public.sub_notify_duty(p_duty text, p_kind text, p_title text, p_body text, p_link text, p_key text default null) returns void
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  insert into public.sub_notifications (user_id, kind, title, body, link, dedupe_key)
  select user_id, p_kind, p_title, p_body, p_link, p_key from public.sub_users
  where p_duty = any(duties) and user_id is distinct from auth.uid()
  on conflict do nothing;
  get diagnostics n = row_count;
  if n = 0 and not exists (select 1 from public.sub_users where p_duty = any(duties)) then
    insert into public.sub_notifications (user_id, kind, title, body, link, dedupe_key)
    select user_id, p_kind, p_title, p_body, p_link, p_key from public.sub_users
    where 'admin' = any(duties) and user_id is distinct from auth.uid()
    on conflict do nothing;
  end if;
end $$;
create or replace function public.sub_notify_teacher(p_teacher text, p_kind text, p_title text, p_body text, p_link text, p_key text default null) returns void
language sql security definer set search_path = public as $$
  insert into public.sub_notifications (user_id, kind, title, body, link, dedupe_key)
  select user_id, p_kind, p_title, p_body, p_link, p_key from public.sub_users
  where teacher_name = p_teacher and teacher_name <> '' and user_id is distinct from auth.uid()
  on conflict do nothing
$$;

-- ข้อความแจ้งเตือนมีแค่ใคร/เมื่อไร/ประเภท — ไม่ใส่เหตุผลการลา
create or replace function public.sub_th_date(d date) returns text language sql immutable as $$
  select extract(day from d)::int || ' ' || (array['ม.ค.','ก.พ.','มี.ค.','เม.ย.','พ.ค.','มิ.ย.','ก.ค.','ส.ค.','ก.ย.','ต.ค.','พ.ย.','ธ.ค.'])[extract(month from d)::int] || ' ' || ((extract(year from d)::int + 543) % 100)
$$;
create or replace function public.sub_th_range(a date, b date) returns text language sql immutable as $$
  select case when a = b then public.sub_th_date(a) else public.sub_th_date(a) || ' – ' || public.sub_th_date(b) end
$$;

create or replace function public.sub_notify_leaves() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    if new.status = 'pending' then
      perform public.sub_notify_duty('director', 'leave_wait', 'ใบลารออนุญาต', new.teacher_name || ' · ' || new.leave_type || ' · ' || public.sub_th_range(new.date_from, new.date_to), 'approvals', 'lw:' || new.id);
    end if;
    perform public.sub_notify_duty('hr', 'leave_new', 'มีการลาใหม่', new.teacher_name || ' · ' || new.leave_type || ' · ' || public.sub_th_range(new.date_from, new.date_to), 'leaves', 'ln:' || new.id);
    if new.request_id is null and new.date_to >= current_date then
      perform public.sub_notify_duty('academic', 'leave_noplan', 'ครูลา (ยังไม่มีคำขอสอนแทน)', new.teacher_name || ' · ' || public.sub_th_range(new.date_from, new.date_to) || ' — ตรวจว่าต้องจัดสอนแทนหรือไม่', 'assist', 'lp:' || new.id);
    end if;
  elsif new.status is distinct from old.status and new.status in ('approved','rejected') and (new.decided_at is distinct from old.decided_at) then
    perform public.sub_notify_teacher(new.teacher_name, 'leave_decided',
      case when new.status = 'approved' then 'ใบลาได้รับอนุญาต' else 'ใบลาไม่ได้รับอนุญาต' end,
      new.leave_type || ' · ' || public.sub_th_range(new.date_from, new.date_to) || case when new.decision_note <> '' then ' · ' || new.decision_note else '' end,
      'leaves', 'ld:' || new.id || ':' || new.status);
  end if;
  return null;
end $$;
drop trigger if exists sub_leaves_notify on public.sub_leaves;
create trigger sub_leaves_notify after insert or update on public.sub_leaves for each row execute function public.sub_notify_leaves();

create or replace function public.sub_notify_requests() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'pending' then
    perform public.sub_notify_duty('academic', 'req_new', 'มีคาบรอจัดครูสอนแทน', new.teacher_name || ' · ' || public.sub_th_range(new.date_from, new.date_to), 'requests', 'rq:' || new.id);
  end if;
  return null;
end $$;
drop trigger if exists sub_requests_notify on public.sub_requests;
create trigger sub_requests_notify after insert on public.sub_requests for each row execute function public.sub_notify_requests();

-- ถูกจัดให้สอนแทน -> แจ้งครูผู้สอนแทน (รวมเป็น 1 ข้อความต่อวัน ต่อครูที่ลา กันแจ้งรัว)
create or replace function public.sub_notify_records() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'confirmed' and new.substitute_teacher <> '' and (tg_op = 'INSERT' or new.substitute_teacher is distinct from old.substitute_teacher) then
    perform public.sub_notify_teacher(new.substitute_teacher, 'sub_assigned', 'คุณได้รับมอบหมายให้สอนแทน',
      'แทน ' || new.absent_teacher || ' · ' || public.sub_th_date(new.sub_date) || ' (ดูคาบที่ "สอนแทนของฉัน")', 'mysubs',
      'sa:' || new.sub_date || ':' || new.absent_teacher);
  end if;
  return null;
end $$;
drop trigger if exists sub_records_notify on public.sub_records;
create trigger sub_records_notify after insert or update on public.sub_records for each row execute function public.sub_notify_records();

-- audit: ตารางใหม่
do $$ declare t text; begin
  foreach t in array array['sub_leaves'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.sub_audit_trg()', t || '_audit', t);
  end loop;
end $$;

-- งานบุคคล/ผอ. อ่านรายการสอนแทนได้ (ใช้ในรายงาน) — รายการสอนแทนไม่มีเหตุผลการลา
drop policy if exists sub_rec_hr_read on public.sub_records;
create policy sub_rec_hr_read on public.sub_records for select using (public.sub_is_hr() or public.sub_is_director());
create or replace function public.sub_teacher_profiles()
returns table (teacher_name text, full_name text, position_short text)
language sql stable security definer set search_path = public as $$
  select teacher_name, full_name, position_short from public.sub_users
  where (public.sub_is_staff() or public.sub_is_hr() or public.sub_is_director()) and teacher_name <> ''
$$;
grant execute on function public.sub_teacher_profiles() to authenticated;

-- =====================================================================
--  รอบ 5: ครูสอนแทนกด "รับทราบ" คาบที่ได้รับมอบหมาย (รันซ้ำได้)
-- =====================================================================
alter table public.sub_records add column if not exists ack_at timestamptz;

-- ack_at เปลี่ยนได้เฉพาะผ่านฟังก์ชัน sub_ack (ตั้งค่า sub.ack ชั่วคราว) · เปลี่ยนตัวครูสอนแทน = ต้องรับทราบใหม่
create or replace function public.sub_records_ack_guard() returns trigger
language plpgsql as $$
begin
  if tg_op = 'INSERT' then new.ack_at := null; return new; end if;
  if new.substitute_teacher is distinct from old.substitute_teacher or new.status is distinct from old.status then
    new.ack_at := null;
  elsif new.ack_at is distinct from old.ack_at and coalesce(current_setting('sub.ack', true), '') <> 'on' then
    new.ack_at := old.ack_at;
  end if;
  return new;
end $$;
drop trigger if exists sub_records_ack_guard on public.sub_records;
create trigger sub_records_ack_guard before insert or update on public.sub_records for each row execute function public.sub_records_ack_guard();

-- ครูกดรับทราบ (เฉพาะคาบของตัวเอง) — คืนจำนวนที่บันทึก
create or replace function public.sub_ack(p_ids uuid[]) returns int
language plpgsql security definer set search_path = public as $$
declare me text := public.sub_my_teacher(); n int;
begin
  if me = '' then raise exception 'บัญชีนี้ยังไม่ผูกกับชื่อครู'; end if;
  perform set_config('sub.ack', 'on', true);
  update public.sub_records set ack_at = now()
   where id = any(p_ids) and substitute_teacher = me and status = 'confirmed' and ack_at is null;
  get diagnostics n = row_count;
  return n;
end $$;
grant execute on function public.sub_ack(uuid[]) to authenticated;

-- ข้อมูลจัดอันดับ: เพิ่ม id ('i') และเวลารับทราบ ('k') ให้ครูเห็นของตัวเองและฝ่ายวิชาการตามดูได้
create or replace function public.sub_rank_data() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not public.sub_is_member() then null else jsonb_build_object(
    'records', coalesce((select jsonb_agg(jsonb_build_object(
        'i', id, 'd', sub_date, 'p', period, 'a', absent_teacher, 's', substitute_teacher, 'st', status, 'r', request_id, 'k', ack_at))
      from public.sub_records), '[]'::jsonb),
    'requests', coalesce((select jsonb_agg(jsonb_build_object(
        'id', id, 't', teacher_name, 'from', date_from, 'to', date_to, 'periods', periods))
      from public.sub_requests where status in ('pending','approved')), '[]'::jsonb)
  ) end
$$;

-- =====================================================================
--  รอบ 6: แยก "ไปราชการ" ออกจากการลา (ไม่นับเป็นวันลาในสถิติ/โควตา แต่ยังหาครูสอนแทนได้) (รันซ้ำได้)
-- =====================================================================
alter table public.sub_leave_types add column if not exists is_leave boolean not null default true;
update public.sub_leave_types set is_leave = false where leave_type = 'ไปราชการ';

-- =====================================================================
--  รอบ 7: แจ้งเตือนการสอนแทนตามเวลาที่กำหนด · ตัวเลขงานค้างบนเมนู · ตัวเลือกแบบพิมพ์ (รันซ้ำได้)
--  เวลาใช้เขตเวลาไทย (Asia/Bangkok) · ค่าว่าง (null) = ไม่เตือนช่วงนั้น
-- =====================================================================
alter table public.sub_settings add column if not exists remind_on      boolean not null default true;
alter table public.sub_settings add column if not exists remind_eve     time default '16:00';   -- เย็นวันก่อนสอนแทน
alter table public.sub_settings add column if not exists remind_morning time default '07:00';   -- เช้าวันที่สอนแทน
alter table public.sub_settings add column if not exists remind_before  int  default 10;        -- นาทีก่อนเริ่มคาบ (ต้องตั้ง period_times)
alter table public.sub_settings add column if not exists period_times   jsonb not null default '[]'::jsonb;   -- ["08:30","09:30",…] ลำดับ = คาบ 1,2,…
alter table public.sub_settings add column if not exists thai_digits    boolean not null default false;       -- แบบพิมพ์ใช้เลขไทย
alter table public.sub_settings add column if not exists print_footer   boolean not null default true;        -- บรรทัดอ้างอิงท้ายกระดาษ

-- เวลาเริ่มของคาบ p (null = ยังไม่ได้ตั้ง/รูปแบบไม่ถูก)
create or replace function public.sub_period_start(p_times jsonb, p int) returns time
language sql immutable as $$
  select case when (p_times ->> (p - 1)) ~ '^([01]?[0-9]|2[0-3]):[0-5][0-9]$' then (p_times ->> (p - 1))::time end
$$;

-- สร้างรายการเตือนที่ "ถึงเวลาแล้ว" ลงกระดิ่งของครูสอนแทน — เรียกซ้ำกี่ครั้งก็ได้ (dedupe_key กันส่งซ้ำ)
-- เรียกโดย pg_cron ทุก 5 นาที และโดยแอปที่เปิดอยู่ (สำรองเมื่อยังไม่เปิด pg_cron) · คืนจำนวนรายการที่สร้างใหม่
create or replace function public.sub_remind_run() returns int
language plpgsql security definer set search_path = public as $$
declare
  s     public.sub_settings%rowtype;
  d     date := (now() at time zone 'Asia/Bangkok')::date;
  t     time := (now() at time zone 'Asia/Bangkok')::time;
  n     int := 0;
  c     int;
begin
  if auth.uid() is not null and not public.sub_is_member() then return 0; end if;
  select * into s from public.sub_settings where id = 1;
  if not found or not s.remind_on then return 0; end if;

  -- 1) เย็นวันก่อน: "พรุ่งนี้คุณมีสอนแทน N คาบ" (1 ข้อความต่อคนต่อวัน)
  if s.remind_eve is not null and t >= s.remind_eve then
    insert into public.sub_notifications (user_id, kind, title, body, link, dedupe_key)
    select u.user_id, 'sub_remind_eve', 'พรุ่งนี้คุณมีสอนแทน ' || count(*) || ' คาบ',
           public.sub_th_date(d + 1) || ' · ' || string_agg('คาบ ' || r.period
             || coalesce(' (' || to_char(public.sub_period_start(s.period_times, r.period), 'HH24:MI') || ' น.)', '')
             || ' แทน ' || r.absent_teacher, ' · ' order by r.period),
           'mysubs', 're:' || (d + 1)
    from public.sub_records r
    join public.sub_users u on u.teacher_name = r.substitute_teacher
    where r.sub_date = d + 1 and r.status = 'confirmed' and r.substitute_teacher <> ''
    group by u.user_id
    on conflict do nothing;
    get diagnostics c = row_count; n := n + c;
  end if;

  -- 2) เช้าวันที่สอนแทน (ภายใน 3 ชั่วโมงหลังเวลาที่ตั้ง): "วันนี้คุณมีสอนแทน N คาบ" + สรุปให้ฝ่ายวิชาการ
  if s.remind_morning is not null and t >= s.remind_morning and (t - s.remind_morning) <= interval '3 hours' then
    insert into public.sub_notifications (user_id, kind, title, body, link, dedupe_key)
    select u.user_id, 'sub_remind_morning', 'วันนี้คุณมีสอนแทน ' || count(*) || ' คาบ',
           string_agg('คาบ ' || r.period
             || coalesce(' (' || to_char(public.sub_period_start(s.period_times, r.period), 'HH24:MI') || ' น.)', '')
             || ' แทน ' || r.absent_teacher, ' · ' order by r.period),
           'mysubs', 'rm:' || d
    from public.sub_records r
    join public.sub_users u on u.teacher_name = r.substitute_teacher
    where r.sub_date = d and r.status = 'confirmed' and r.substitute_teacher <> ''
    group by u.user_id
    on conflict do nothing;
    get diagnostics c = row_count; n := n + c;

    insert into public.sub_notifications (user_id, kind, title, body, link, dedupe_key)
    select u.user_id, 'sub_remind_staff', 'วันนี้มีสอนแทน ' || x.total || ' คาบ',
           case when x.wait > 0 then 'ครูสอนแทนยังไม่กดรับทราบ ' || x.wait || ' คาบ' else 'ครูสอนแทนรับทราบครบแล้ว' end,
           'records', 'ra:' || d
    from (select count(*) as total, count(*) filter (where ack_at is null) as wait
            from public.sub_records where sub_date = d and status = 'confirmed' and substitute_teacher <> '') x
    join public.sub_users u on 'academic' = any(u.duties)
    where x.total > 0
    on conflict do nothing;
    get diagnostics c = row_count; n := n + c;
  end if;

  -- 3) ก่อนเริ่มคาบ: "อีกไม่เกิน N นาที สอนแทนคาบ p" (เฉพาะคาบที่ตั้งเวลาเริ่มไว้ และยังไม่เริ่ม)
  if s.remind_before is not null and s.remind_before > 0 then
    insert into public.sub_notifications (user_id, kind, title, body, link, dedupe_key)
    select u.user_id, 'sub_remind_soon', 'อีกไม่เกิน ' || s.remind_before || ' นาที สอนแทนคาบ ' || r.period,
           'เริ่ม ' || to_char(ps.st, 'HH24:MI') || ' น. · แทน ' || r.absent_teacher
             || case when btrim(r.grade || ' ' || r.subject) <> '' then ' · ' || btrim(r.grade || ' ' || r.subject) else '' end,
           'mysubs', 'rp:' || d || ':' || r.period
    from public.sub_records r
    join public.sub_users u on u.teacher_name = r.substitute_teacher
    cross join lateral (select public.sub_period_start(s.period_times, r.period) as st) ps
    where r.sub_date = d and r.status = 'confirmed' and r.substitute_teacher <> ''
      and ps.st is not null and ps.st > t and (ps.st - t) <= make_interval(mins => s.remind_before)
    on conflict do nothing;
    get diagnostics c = row_count; n := n + c;
  end if;
  return n;
end $$;
revoke execute on function public.sub_remind_run() from public, anon;
grant execute on function public.sub_remind_run() to authenticated;

-- บันทึกเวลาแจ้งเตือน (ฝ่ายวิชาการ/ผู้ดูแลระบบ)
create or replace function public.sub_remind_save(p_on boolean, p_eve text, p_morning text, p_before int, p_times jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare x text;
begin
  if not public.sub_has('academic') then raise exception 'ไม่มีสิทธิ์ทำรายการนี้'; end if;
  if jsonb_typeof(coalesce(p_times, '[]'::jsonb)) <> 'array' then raise exception 'รูปแบบเวลาเริ่มคาบไม่ถูกต้อง'; end if;
  for x in select jsonb_array_elements_text(coalesce(p_times, '[]'::jsonb)) loop
    if x <> '' and x !~ '^([01]?[0-9]|2[0-3]):[0-5][0-9]$' then raise exception 'เวลาเริ่มคาบไม่ถูกต้อง: %', x; end if;
  end loop;
  if p_before is not null and p_before not between 1 and 120 then raise exception 'นาทีก่อนเริ่มคาบต้องอยู่ระหว่าง 1–120'; end if;
  update public.sub_settings set remind_on = coalesce(p_on, true),
    remind_eve = nullif(btrim(coalesce(p_eve, '')), '')::time, remind_morning = nullif(btrim(coalesce(p_morning, '')), '')::time,
    remind_before = p_before, period_times = coalesce(p_times, '[]'::jsonb), updated_at = now()
  where id = 1;
end $$;
grant execute on function public.sub_remind_save(boolean, text, text, int, jsonb) to authenticated;

-- สถานะตัวตั้งเวลาอัตโนมัติ (pg_cron) — ให้หน้า "เวลาแจ้งเตือน" แสดงว่าทำงานอยู่หรือยัง
create or replace function public.sub_remind_status() returns jsonb
language plpgsql security definer set search_path = public as $$
declare ok boolean := false;
begin
  if not public.sub_is_member() then return null; end if;
  begin
    execute 'select exists (select 1 from cron.job where jobname = ''sub-remind'' and active)' into ok;
  exception when others then ok := false;
  end;
  return jsonb_build_object('cron', coalesce(ok, false), 'now', to_char(now() at time zone 'Asia/Bangkok', 'HH24:MI'));
end $$;
grant execute on function public.sub_remind_status() to authenticated;

-- จำนวนคาบสอนแทนของฉัน (วันนี้เป็นต้นไป) ที่ยังไม่กดรับทราบ — ใช้ทำตัวเลขบนเมนู
create or replace function public.sub_my_unack() returns int
language sql stable security definer set search_path = public as $$
  select count(*)::int from public.sub_records
  where public.sub_my_teacher() <> '' and substitute_teacher = public.sub_my_teacher() and status = 'confirmed'
    and ack_at is null and sub_date >= (now() at time zone 'Asia/Bangkok')::date
$$;
grant execute on function public.sub_my_unack() to authenticated;

-- ตั้งเวลาอัตโนมัติทุก 5 นาที (ถ้าโปรเจกต์เปิด pg_cron ได้) — ถ้าไม่ได้ ระบบยังเตือนเมื่อมีผู้ใช้เปิดแอปอยู่
do $$ begin
  create extension if not exists pg_cron;
  perform cron.schedule('sub-remind', '*/5 * * * *', 'select public.sub_remind_run()');
exception when others then
  raise notice 'ยังตั้งเวลาอัตโนมัติไม่ได้ (%) — เปิด pg_cron ที่ Database → Extensions แล้วรันไฟล์นี้ซ้ำ', sqlerrm;
end $$;

-- =====================================================================
--  รอบ 8: Web Push — แจ้งเตือนถึงอุปกรณ์แม้ปิดแอปอยู่ (รันซ้ำได้)
--  รายการใหม่ในกระดิ่ง (sub_notifications) → ทริกเกอร์เรียก Edge Function "sub-push" ผ่าน pg_net → ส่งถึงอุปกรณ์ที่ผู้ใช้กดเปิดแจ้งเตือนไว้
--  หลังรันไฟล์นี้ ให้ตั้งปลายทาง 1 ครั้ง (ใน SQL Editor):
--    select public.sub_push_setup('https://<project-ref>.supabase.co/functions/v1/sub-push', '<SUB_PUSH_SECRET ค่าเดียวกับใน Edge Function>');
-- =====================================================================
-- อุปกรณ์ที่รับแจ้งเตือน (1 แถว = 1 เบราว์เซอร์/แอปที่ติดตั้ง) — เข้าถึงผ่านฟังก์ชันเท่านั้น
create table if not exists public.sub_push_subs (
  endpoint   text primary key,
  user_id    uuid not null references auth.users(id) on delete cascade,
  p256dh     text not null,
  auth       text not null,
  ua         text not null default '',
  created_at timestamptz not null default now()
);
create index if not exists sub_push_subs_user on public.sub_push_subs (user_id);
alter table public.sub_push_subs enable row level security;
revoke all on public.sub_push_subs from anon, authenticated;

-- ปลายทางของ Edge Function + รหัสลับร่วม (ไม่มีใครอ่านได้ผ่าน API)
create table if not exists public.sub_push_config (
  id     int primary key default 1 check (id = 1),
  fn_url text not null default '',
  secret text not null default ''
);
insert into public.sub_push_config (id) values (1) on conflict (id) do nothing;
alter table public.sub_push_config enable row level security;
revoke all on public.sub_push_config from anon, authenticated;

-- ผู้ใช้ลงทะเบียน/ยกเลิกอุปกรณ์ของตัวเอง (อุปกรณ์เดียวกันเปลี่ยนคนเข้าใช้ = ย้ายเจ้าของ)
create or replace function public.sub_push_save(p_endpoint text, p_p256dh text, p_auth text, p_ua text default '') returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.sub_is_member() then raise exception 'ไม่มีสิทธิ์ทำรายการนี้'; end if;
  if coalesce(p_endpoint, '') !~ '^https://' or coalesce(p_p256dh, '') = '' or coalesce(p_auth, '') = '' then raise exception 'ข้อมูลอุปกรณ์ไม่ถูกต้อง'; end if;
  insert into public.sub_push_subs (endpoint, user_id, p256dh, auth, ua)
  values (p_endpoint, auth.uid(), p_p256dh, p_auth, left(coalesce(p_ua, ''), 200))
  on conflict (endpoint) do update set user_id = excluded.user_id, p256dh = excluded.p256dh, auth = excluded.auth, ua = excluded.ua;
end $$;
create or replace function public.sub_push_remove(p_endpoint text) returns void
language sql security definer set search_path = public as $$
  delete from public.sub_push_subs where endpoint = p_endpoint and user_id = auth.uid()
$$;
grant execute on function public.sub_push_save(text, text, text, text), public.sub_push_remove(text) to authenticated;

-- ตั้งปลายทาง (ผู้ดูแลระบบ หรือรันจาก SQL Editor)
create or replace function public.sub_push_setup(p_url text, p_secret text) returns text
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not public.sub_is_admin() then raise exception 'ไม่มีสิทธิ์ทำรายการนี้'; end if;
  if coalesce(p_url, '') <> '' and (p_url !~ '^https://' or length(coalesce(p_secret, '')) < 16) then
    raise exception 'ต้องใส่ URL ที่ขึ้นต้นด้วย https:// และรหัสลับอย่างน้อย 16 ตัวอักษร';
  end if;
  update public.sub_push_config set fn_url = coalesce(p_url, ''), secret = coalesce(p_secret, '') where id = 1;
  return case when coalesce(p_url, '') = '' then 'ปิด Web Push แล้ว' else 'ตั้งปลายทาง Web Push แล้ว' end;
end $$;
revoke execute on function public.sub_push_setup(text, text) from public, anon;
grant execute on function public.sub_push_setup(text, text) to authenticated;

-- สถานะ (ให้หน้า "เวลาแจ้งเตือน" แสดง): ตั้งปลายทางแล้วหรือยัง · มี pg_net หรือยัง · อุปกรณ์ของฉันกี่เครื่อง
create or replace function public.sub_push_status() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.sub_is_member() then return null; end if;
  return jsonb_build_object(
    'configured', exists (select 1 from public.sub_push_config where id = 1 and fn_url <> ''),
    'net', to_regproc('net.http_post') is not null,
    'mine', (select count(*) from public.sub_push_subs where user_id = auth.uid()));
end $$;
grant execute on function public.sub_push_status() to authenticated;

-- รายการใหม่ในกระดิ่ง → เรียก Edge Function (ไม่รอผล · ผิดพลาดไม่กระทบการบันทึกรายการ)
create or replace function public.sub_push_send() returns trigger
language plpgsql security definer set search_path = public as $$
declare c public.sub_push_config%rowtype;
begin
  select * into c from public.sub_push_config where id = 1;
  if not found or c.fn_url = '' then return null; end if;
  if not exists (select 1 from public.sub_push_subs where user_id = new.user_id) then return null; end if;
  begin
    perform net.http_post(
      url := c.fn_url,
      body := jsonb_build_object('id', new.id, 'user_id', new.user_id, 'title', new.title, 'body', new.body, 'link', new.link),
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-sub-secret', c.secret));
  exception when others then null;   -- ยังไม่เปิด pg_net / เครือข่ายขัดข้อง
  end;
  return null;
end $$;
drop trigger if exists sub_notifications_push on public.sub_notifications;
create trigger sub_notifications_push after insert on public.sub_notifications for each row execute function public.sub_push_send();

do $$ begin
  create extension if not exists pg_net;
exception when others then
  raise notice 'ยังเปิด pg_net ไม่ได้ (%) — เปิดที่ Database → Extensions → pg_net', sqlerrm;
end $$;

-- =====================================================================
--  รอบ 9: ฝ่ายวิชาการลบรายการสอนแทนที่จัดแล้วได้ทุกรายการ (เดิมลบได้เฉพาะรายการของคำขอ) (รันซ้ำได้)
-- =====================================================================
drop policy if exists sub_rec_del on public.sub_records;
create policy sub_rec_del on public.sub_records for delete using (public.sub_is_staff());

-- =====================================================================
--  รอบ 10: บันทึกครบหรือไม่บันทึกเลย · แจ้งยกเลิกการสอนแทน · ข้อมูลจัดอันดับเฉพาะช่วงที่ใช้
--          · กติกาคาบคู่ตั้งค่าได้ · เตือนรับทราบซ้ำ (รันซ้ำได้)
-- =====================================================================

-- 10.1 แจ้งเตือนครูสอนแทน: ได้รับมอบหมาย / ถูกยกเลิกหรือเปลี่ยนตัว (เฉพาะคาบที่ยังไม่ผ่านไป)
--      รวมเป็น 1 ข้อความต่อครู ต่อวันสอนแทน ต่อครูที่ลา ต่อการบันทึก 1 ครั้ง (txid) กันแจ้งรัว
create or replace function public.sub_notify_records() returns trigger
language plpgsql security definer set search_path = public as $$
declare today date := (now() at time zone 'Asia/Bangkok')::date;
begin
  if tg_op in ('UPDATE', 'DELETE') and old.status = 'confirmed' and old.substitute_teacher <> '' and old.sub_date >= today
     and (tg_op = 'DELETE' or new.status <> 'confirmed' or new.substitute_teacher is distinct from old.substitute_teacher
          or new.sub_date <> old.sub_date or new.period <> old.period) then
    perform public.sub_notify_teacher(old.substitute_teacher, 'sub_cancelled', 'ยกเลิกการสอนแทน',
      'ไม่ต้องสอนแทน ' || old.absent_teacher || ' · ' || public.sub_th_date(old.sub_date) || ' (ดูคาบที่เหลือที่ "สอนแทนของฉัน")', 'mysubs',
      'sc:' || old.sub_date || ':' || old.absent_teacher || ':' || old.substitute_teacher || ':' || txid_current());
  end if;
  if tg_op in ('INSERT', 'UPDATE') and new.status = 'confirmed' and new.substitute_teacher <> ''
     and (tg_op = 'INSERT' or old.status <> 'confirmed' or new.substitute_teacher is distinct from old.substitute_teacher
          or new.sub_date <> old.sub_date or new.period <> old.period) then
    perform public.sub_notify_teacher(new.substitute_teacher, 'sub_assigned',
      case when new.leave_type = 'แลกคาบ' then 'มีการแลกคาบสอน' else 'คุณได้รับมอบหมายให้สอนแทน' end,
      'แทน ' || new.absent_teacher || ' · ' || public.sub_th_date(new.sub_date) || ' (ดูคาบที่ "สอนแทนของฉัน")', 'mysubs',
      'sa:' || new.sub_date || ':' || new.absent_teacher || ':' || new.substitute_teacher || ':' || txid_current());
  end if;
  return null;
end $$;
drop trigger if exists sub_records_notify on public.sub_records;
create trigger sub_records_notify after insert or update or delete on public.sub_records for each row execute function public.sub_notify_records();

-- 10.2 ยื่นคำขอ / พิจารณา / ยกเลิก ในคำสั่งเดียว (ถ้าขั้นใดผิดพลาด ย้อนกลับทั้งหมด)
--      ทำงานด้วยสิทธิ์ของผู้เรียก (RLS เดิมยังบังคับใช้ทุกขั้น)
create or replace function public.sub_rows(p_rows jsonb)
returns table (sub_date date, academic_year int, term int, period int, absent_teacher text, leave_type text,
               grade text, subject text, substitute_teacher text, note text, status text, source text)
language sql immutable as $$
  select x.sub_date, x.academic_year, x.term, x.period, x.absent_teacher, coalesce(x.leave_type, 'ไม่ระบุ'),
         coalesce(x.grade, ''), coalesce(x.subject, ''), coalesce(x.substitute_teacher, ''), coalesce(x.note, ''),
         coalesce(x.status, 'confirmed'), coalesce(x.source, 'request')
  from jsonb_to_recordset(coalesce(p_rows, '[]'::jsonb)) as x(sub_date date, academic_year int, term int, period int,
       absent_teacher text, leave_type text, grade text, subject text, substitute_teacher text, note text, status text, source text)
$$;

-- คืนเฉพาะคอลัมน์ที่ผู้ใช้อ่านได้ (sub_requests ปิดอ่าน reason/contact ระดับคอลัมน์ — ห้าม returning *)
create or replace function public.sub_submit_request(p_req jsonb, p_rows jsonb) returns jsonb
language plpgsql set search_path = public as $$
declare v_id uuid; v_by uuid; v_at timestamptz; v_periods int[];
begin
  v_periods := coalesce((select array_agg(v::int) from jsonb_array_elements_text(p_req->'periods') v), '{}');
  insert into public.sub_requests (teacher_name, date_from, date_to, periods, leave_type, reason, contact, status, decision_note)
  values (p_req->>'teacher_name', (p_req->>'date_from')::date, (p_req->>'date_to')::date, v_periods,
          coalesce(p_req->>'leave_type', 'ไม่ระบุ'), coalesce(p_req->>'reason', ''), coalesce(p_req->>'contact', ''),
          coalesce(p_req->>'status', 'pending'), coalesce(p_req->>'decision_note', ''))
  returning id, requested_by, created_at into v_id, v_by, v_at;
  insert into public.sub_records (request_id, sub_date, academic_year, term, period, absent_teacher, leave_type, grade, subject,
                                  substitute_teacher, note, status, source)
  select v_id, x.sub_date, x.academic_year, x.term, x.period, x.absent_teacher, x.leave_type, x.grade, x.subject,
         x.substitute_teacher, x.note, x.status, 'request'
  from public.sub_rows(p_rows) x;
  return jsonb_build_object('id', v_id, 'teacher_name', p_req->>'teacher_name', 'date_from', p_req->>'date_from', 'date_to', p_req->>'date_to',
    'periods', to_jsonb(v_periods), 'leave_type', coalesce(p_req->>'leave_type', 'ไม่ระบุ'), 'status', coalesce(p_req->>'status', 'pending'),
    'requested_by', v_by, 'decided_by', null, 'decided_at', null, 'decision_note', coalesce(p_req->>'decision_note', ''), 'created_at', v_at);
end $$;
grant execute on function public.sub_submit_request(jsonb, jsonb) to authenticated;

-- อนุมัติ: ปรับรายการเดิมทีละคาบ (คาบที่ครูสอนแทนคนเดิม = การรับทราบยังอยู่ ไม่แจ้งซ้ำ) · ไม่อนุมัติ: ลบรายการของคำขอ
create or replace function public.sub_decide_request(p_id uuid, p_status text, p_note text, p_rows jsonb) returns void
language plpgsql set search_path = public as $$
begin
  if not public.sub_is_staff() then raise exception 'permission denied'; end if;
  if p_status not in ('approved', 'rejected') then raise exception 'สถานะไม่ถูกต้อง'; end if;
  if p_status = 'approved' then
    delete from public.sub_records s where s.request_id = p_id
      and not exists (select 1 from public.sub_rows(p_rows) x where x.sub_date = s.sub_date and x.period = s.period);
    -- ปล่อยครูที่ถูกเปลี่ยนออกก่อน กันชนกับดัชนี "ครูหนึ่งคนสอนแทนคาบละห้องเดียว" ระหว่างสลับตัว
    update public.sub_records s set substitute_teacher = '' from public.sub_rows(p_rows) x
      where s.request_id = p_id and s.sub_date = x.sub_date and s.period = x.period and s.substitute_teacher <> x.substitute_teacher;
    update public.sub_records s set substitute_teacher = x.substitute_teacher, note = x.note, grade = x.grade, subject = x.subject,
           leave_type = x.leave_type, academic_year = x.academic_year, term = x.term, status = 'confirmed'
      from public.sub_rows(p_rows) x
      where s.request_id = p_id and s.sub_date = x.sub_date and s.period = x.period;
    insert into public.sub_records (request_id, sub_date, academic_year, term, period, absent_teacher, leave_type, grade, subject,
                                    substitute_teacher, note, status, source)
    select p_id, x.sub_date, x.academic_year, x.term, x.period, x.absent_teacher, x.leave_type, x.grade, x.subject,
           x.substitute_teacher, x.note, 'confirmed', 'request'
    from public.sub_rows(p_rows) x
    where not exists (select 1 from public.sub_records s where s.request_id = p_id and s.sub_date = x.sub_date and s.period = x.period);
  else
    delete from public.sub_records where request_id = p_id;
  end if;
  update public.sub_requests set status = p_status, decision_note = coalesce(p_note, ''), decided_by = auth.uid(), decided_at = now()
   where id = p_id;
  if not found then raise exception 'ไม่พบคำขอนี้'; end if;
end $$;
grant execute on function public.sub_decide_request(uuid, text, text, jsonb) to authenticated;

-- ยกเลิก: ผู้ขอลา (คำขอของตัวเอง) หรือฝ่ายวิชาการ · ลบรายการสอนแทนของคำขอทั้งหมด รวมที่ฝ่ายวิชาการจัดเพิ่มให้
create or replace function public.sub_cancel_request(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.sub_requests q where q.id = p_id and q.status in ('pending', 'approved')
                 and (public.sub_is_staff() or (q.requested_by = auth.uid() and q.teacher_name = public.sub_my_teacher()))) then
    raise exception 'ยกเลิกคำขอนี้ไม่ได้ (ไม่มีสิทธิ์ หรือคำขอถูกพิจารณา/ยกเลิกไปแล้ว)';
  end if;
  delete from public.sub_records where request_id = p_id;
  update public.sub_requests set status = 'cancelled' where id = p_id;
end $$;
grant execute on function public.sub_cancel_request(uuid) to authenticated;

-- 10.3 ข้อมูลจัดอันดับ: เฉพาะตั้งแต่ p_from (ค่าตั้งต้น 400 วันย้อนหลัง) · ไม่ส่งรหัสรายการ/การรับทราบของคนอื่นให้ครูทั่วไป
--      เพิ่ม 'lt' (ประเภท เช่น แลกคาบ) · 'du' (เป็นคาบคู่) · 'n' หมายเหตุ/งานที่มอบหมาย (เฉพาะของตัวเองและฝ่ายวิชาการ)
drop function if exists public.sub_rank_data();
create or replace function public.sub_rank_data(p_from date default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare lo date := coalesce(p_from, (now() at time zone 'Asia/Bangkok')::date - 400);
        staff boolean := public.sub_is_staff() or public.sub_is_hr() or public.sub_is_director();
        me text := public.sub_my_teacher();
begin
  if not public.sub_is_member() then return null; end if;
  return jsonb_build_object(
    'records', coalesce((select jsonb_agg(jsonb_build_object(
        'd', sub_date, 'p', period, 'a', absent_teacher, 's', substitute_teacher, 'st', status, 'lt', leave_type,
        'du', note like 'คาบคู่%')
        || case when staff or (me <> '' and (substitute_teacher = me or absent_teacher = me))
                then jsonb_build_object('i', id, 'r', request_id, 'k', ack_at, 'n', note) else '{}'::jsonb end)
      from public.sub_records where sub_date >= lo), '[]'::jsonb),
    'requests', coalesce((select jsonb_agg(jsonb_build_object(
        'id', id, 't', teacher_name, 'from', date_from, 'to', date_to, 'periods', periods))
      from public.sub_requests where status in ('pending', 'approved') and date_to >= lo), '[]'::jsonb),
    -- ทะเบียนการลา (รวมที่บันทึกโดยไม่มีคำขอ) — ใคร/ช่วงวัน/ครึ่งวัน เท่านั้น ไม่มีประเภท/เหตุผล
    'leaves', coalesce((select jsonb_agg(jsonb_build_object('t', teacher_name, 'from', date_from, 'to', date_to, 'h', half))
      from public.sub_leaves where status in ('pending', 'approved') and date_to >= lo), '[]'::jsonb));
end $$;
grant execute on function public.sub_rank_data(date) to authenticated;

-- 10.4 กติกาคาบคู่ (ฝ่ายวิชาการตั้งเองได้)
alter table public.sub_settings add column if not exists dual_grades     text not null default 'ป1,ป2,ป3,ป4,ม2,ม3';  -- ชั้นที่นักเรียนน้อย
alter table public.sub_settings add column if not exists dual_both_small boolean not null default true;            -- ห้องที่ครูสอนอยู่ต้องเป็นห้องเล็กด้วย
alter table public.sub_settings add column if not exists dual_max_dist   int;                                       -- ห่างกันได้ไม่เกินกี่ตึก (null = ไม่จำกัด)
alter table public.sub_settings add column if not exists dual_max_day    int default 2;                             -- ต่อครูต่อวัน (null = ไม่จำกัด)

create or replace function public.sub_dual_save(p_grades text, p_both boolean, p_dist int, p_day int) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.sub_is_staff() then raise exception 'permission denied'; end if;
  update public.sub_settings set dual_grades = coalesce(p_grades, ''), dual_both_small = coalesce(p_both, true),
         dual_max_dist = p_dist, dual_max_day = p_day, updated_at = now() where id = 1;
end $$;
grant execute on function public.sub_dual_save(text, boolean, int, int) to authenticated;

-- 10.5 ฝ่ายวิชาการกดเตือนครูที่ยังไม่รับทราบซ้ำ — คืนจำนวนครูที่ได้รับแจ้ง
create or replace function public.sub_renotify(p_ids uuid[]) returns int
language plpgsql security definer set search_path = public as $$
declare r record; n int := 0;
begin
  if not public.sub_is_staff() then raise exception 'permission denied'; end if;
  for r in select substitute_teacher t, min(sub_date) d, count(*) c from public.sub_records
            where id = any(p_ids) and status = 'confirmed' and substitute_teacher <> '' and ack_at is null
            group by substitute_teacher loop
    perform public.sub_notify_teacher(r.t, 'sub_assigned', 'เตือน: กรุณากดรับทราบการสอนแทน',
      r.c || ' คาบ เริ่ม ' || public.sub_th_date(r.d) || ' (ดูที่ "สอนแทนของฉัน")', 'mysubs', 'rn:' || r.t || ':' || txid_current());
    n := n + 1;
  end loop;
  return n;
end $$;
grant execute on function public.sub_renotify(uuid[]) to authenticated;

-- =====================================================================
--  รอบ 11: ครูว่างรับสอนแทนห้องนักเรียนน้อยได้ทีละ 2 ห้อง (2 ครูที่ลา) ในคาบเดียวกัน
--  แทน unique index เดิม: ครู 1 คนมีรายการสอนแทนได้ไม่เกิน 2 รายการต่อคาบ และรายการที่ 2 ต้องเป็นคาบคู่ (หมายเหตุขึ้นต้นด้วย "คาบคู่")
--  (ตัวช่วยจัดในหน้าเว็บตรวจเรื่องห้องเล็ก/ระยะตึก/จำนวนต่อวันตามกติกาคาบคู่ก่อนบันทึก)
-- =====================================================================
drop index if exists public.sub_records_no_double;

create or replace function public.sub_records_check_double() returns trigger
language plpgsql security definer set search_path = public as $$   -- ต้องเห็นทุกแถว (ไม่ติด RLS ของผู้บันทึก)
declare n int; d int;
begin
  if new.substitute_teacher = '' or new.status <> 'confirmed' then return new; end if;
  perform pg_advisory_xact_lock(hashtext('sub2:' || new.substitute_teacher || new.sub_date || ':' || new.period));
  select count(*), count(*) filter (where note like 'คาบคู่%') into n, d from public.sub_records
   where sub_date = new.sub_date and period = new.period and substitute_teacher = new.substitute_teacher
     and status = 'confirmed' and id <> new.id;
  if n >= 2 then
    raise exception 'sub_records_no_double: % สอนแทนคาบนี้ครบ 2 ห้องแล้ว', new.substitute_teacher using errcode = '23505';
  elsif n = 1 and d = 0 and new.note not like 'คาบคู่%' then
    raise exception 'sub_records_no_double: % สอนแทนคาบนี้อยู่แล้ว (ห้องที่ 2 ต้องเลือกจากกลุ่ม "คาบคู่" ห้องนักเรียนน้อย)', new.substitute_teacher using errcode = '23505';
  end if;
  return new;
end $$;

drop trigger if exists sub_records_check_double on public.sub_records;
create trigger sub_records_check_double before insert or update of sub_date, period, substitute_teacher, status, note
  on public.sub_records for each row execute function public.sub_records_check_double();

-- =====================================================================
--  รอบ 12: ผู้ดูแลระบบตั้งรหัสผ่านใหม่ให้ครู (ดูรหัสผ่านเดิมไม่ได้ — Supabase เก็บแบบ bcrypt ถอดกลับไม่ได้)
--  · เฉพาะผู้ดูแลระบบสอนแทน · บัญชีผู้ดูแลของ WL Admin ตั้งได้เฉพาะผู้ดูแล WL Admin
--  · บันทึกลง "บันทึกการใช้งาน" ว่าใครตั้งให้ใคร (ไม่เก็บตัวรหัสผ่าน)
-- =====================================================================
create extension if not exists pgcrypto with schema extensions;

create or replace function public.sub_admin_set_password(p_user uuid, p_password text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare em text;
begin
  if not public.sub_is_admin() then raise exception 'permission denied'; end if;
  if length(coalesce(p_password, '')) < 6 then raise exception 'รหัสผ่านต้องยาวอย่างน้อย 6 ตัวอักษร'; end if;
  if length(p_password) > 72 then raise exception 'รหัสผ่านยาวเกิน 72 ตัวอักษร'; end if;
  if exists (select 1 from public.profiles where id = p_user and role = 'admin') and not public.is_admin() then
    raise exception 'บัญชีนี้เป็นผู้ดูแล WL Admin — ต้องให้ผู้ดูแล WL Admin ตั้งรหัสผ่านให้';
  end if;
  update auth.users set encrypted_password = extensions.crypt(p_password, extensions.gen_salt('bf')), updated_at = now()
   where id = p_user returning email into em;
  if not found then raise exception 'ไม่พบบัญชีเข้าสู่ระบบนี้'; end if;
  insert into public.sub_audit (user_id, email, tbl, op, row_id, old_data, new_data)
  values (auth.uid(), coalesce(auth.jwt() ->> 'email', ''), 'auth_password', 'UPDATE', p_user::text,
          null, jsonb_build_object('account', coalesce(em, ''), 'password', 'ตั้งใหม่โดยผู้ดูแลระบบ'));
end $$;
revoke execute on function public.sub_admin_set_password(uuid, text) from public, anon;
grant execute on function public.sub_admin_set_password(uuid, text) to authenticated;

-- =====================================================================
--  รอบ 13: ลบ / ไม่อนุญาต / ยกเลิก / ย่นช่วงวันของใบลา -> คืนชื่อครูให้รับสอนแทนได้
--  ตัวช่วยจัดถือว่าครู "ลา/ไม่อยู่" จาก ทะเบียนการลา + คำขอที่ยังมีผล + รายการสอนแทนที่ครูคนนั้นเป็นผู้ลา
--  เดิมเปลี่ยนเฉพาะทะเบียนการลา คำขอ/รายการสอนแทนจึงค้าง (ชื่อครูไม่กลับมา) — trigger นี้ตามเก็บให้ตรงกัน
--  · คำขอที่ผูกไว้: ใบลาไม่มีผลแล้ว = ยกเลิกคำขอ · ยังมีผล = ปรับครู/ช่วงวันของคำขอตามใบลา
--  · ลบรายการสอนแทนในวันที่ไม่ได้ลาแล้ว (แจ้งยกเลิกครูสอนแทนผ่าน trigger sub_records_notify เดิม)
--    ไม่แตะ "แลกคาบ" · รายการของคำขออื่น · วันที่ยังมีใบลาอื่นของครูคนเดียวกันครอบอยู่
-- =====================================================================
create or replace function public.sub_leaves_release() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  still_on boolean := tg_op = 'UPDATE' and new.status in ('pending','approved');
  same_t   boolean := still_on and new.teacher_name = old.teacher_name;
begin
  if old.status not in ('pending','approved') then return null; end if;
  if same_t and new.date_from <= old.date_from and new.date_to >= old.date_to then return null; end if;   -- ช่วงใหม่ยังครอบช่วงเดิม
  if old.request_id is not null then
    if still_on then
      update public.sub_requests set teacher_name = new.teacher_name, date_from = new.date_from, date_to = new.date_to
       where id = old.request_id and status in ('pending','approved')
         and (teacher_name, date_from, date_to) is distinct from (new.teacher_name, new.date_from, new.date_to);
    else
      update public.sub_requests set status = 'cancelled' where id = old.request_id and status in ('pending','approved');
    end if;
  end if;
  delete from public.sub_records r
   where r.absent_teacher = old.teacher_name and r.sub_date between old.date_from and old.date_to
     and not (same_t and r.sub_date between new.date_from and new.date_to)
     and r.leave_type <> 'แลกคาบ'
     and (r.request_id is null or r.request_id is not distinct from old.request_id)
     and not exists (select 1 from public.sub_leaves o
                      where o.id <> old.id and o.teacher_name = old.teacher_name and o.status in ('pending','approved')
                        and r.sub_date between o.date_from and o.date_to);
  return null;
end $$;
drop trigger if exists sub_leaves_release on public.sub_leaves;
create trigger sub_leaves_release after update or delete on public.sub_leaves for each row execute function public.sub_leaves_release();

-- คำขอ -> ทะเบียน: ยกเลิกคำขอแล้วยกเลิกเฉพาะใบลาที่ยังมีผล (ใบลาที่ ผอ. ไม่อนุญาตคงสถานะ "ไม่อนุญาต" ไว้)
create or replace function public.sub_leave_sync() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    insert into public.sub_leaves (teacher_name, leave_type, date_from, date_to, reason, contact, status, request_id, created_by)
    values (new.teacher_name, new.leave_type, new.date_from, new.date_to, new.reason, new.contact, 'approved', new.id, new.requested_by)
    on conflict (request_id) where request_id is not null do nothing;
  elsif new.status = 'cancelled' and old.status <> 'cancelled' then
    update public.sub_leaves set status = 'cancelled' where request_id = new.id and status in ('pending','approved');
  end if;
  return null;
end $$;

-- =====================================================================
--  รอบ 14: แก้ประเภทการลาของรายการสอนแทนที่บันทึกแล้ว (ฝ่ายวิชาการ/ผู้ดูแล) ให้ทั้งชุดตรงกัน
--  sub_records_set_type(ids, ประเภท, ทั้งชุด)
--  · ทั้งชุด = false: เปลี่ยนเฉพาะรายการที่เลือก
--  · ทั้งชุด = true : การลาครั้งเดียวกันเปลี่ยนตามกันหมด — คำขอลาที่ผูกไว้ · ใบลาในทะเบียนที่ครอบวันนั้น (ยังมีผล)
--                     · ทุกคาบของคำขอ/ช่วงวันของใบลาเหล่านั้น (จำนวนวันลาคำนวณใหม่ตามประเภท)
--  · ไม่แตะรายการ "แลกคาบ" · คืนจำนวนรายการสอนแทนที่เปลี่ยน
-- =====================================================================
-- ทะเบียนการลา: เมื่อระบบปรับตาม (wlsub.sync = on) ไม่ตั้งสถานะใหม่ตามโหมดการอนุญาต (เดิมตั้งเมื่อผู้แก้ไม่ใช่งานบุคคล/ผอ.)
create or replace function public.sub_leaves_before() returns trigger language plpgsql as $$
begin
  new.days := public.sub_leave_days(new.date_from, new.date_to, new.leave_type, new.half);
  new.updated_at := now();
  if auth.uid() is not null and not (public.sub_is_hr() or public.sub_is_director()) and new.status <> 'cancelled'
     and coalesce(current_setting('wlsub.sync', true), '') <> 'on' then
    new.status := case when public.sub_leave_mode(new.leave_type) = 'director' then 'pending' else 'approved' end;
    if tg_op = 'UPDATE' then new.signed_at := old.signed_at; new.checked_at := old.checked_at; new.checked_by := old.checked_by;
      new.decided_at := old.decided_at; new.decided_by := old.decided_by; new.decision_note := old.decision_note; end if;
  end if;
  return new;
end $$;

create or replace function public.sub_records_set_type(p_ids uuid[], p_type text, p_all boolean default true) returns int
language plpgsql security definer set search_path = public as $$
declare lv uuid[]; rq uuid[]; n int;
begin
  if not public.sub_is_staff() then raise exception 'permission denied'; end if;
  if p_type = 'แลกคาบ' or not (p_type = 'ไม่ระบุ' or exists (select 1 from public.sub_leave_types where leave_type = p_type)) then
    raise exception 'ประเภทการลาไม่ถูกต้อง: %', p_type;
  end if;
  perform set_config('wlsub.sync', 'on', true);
  if not p_all then
    update public.sub_records set leave_type = p_type, updated_at = now()
     where id = any(p_ids) and leave_type <> 'แลกคาบ' and leave_type <> p_type;
    get diagnostics n = row_count;
    return n;
  end if;
  -- ใบลาที่ยังมีผลซึ่งผูกกับคำขอของรายการ หรือครอบวันของรายการ (ครูคนเดียวกัน)
  select coalesce(array_agg(distinct l.id), '{}') into lv
    from public.sub_records r join public.sub_leaves l
      on l.status in ('pending','approved')
     and ((r.request_id is not null and l.request_id = r.request_id)
          or (l.teacher_name = r.absent_teacher and r.sub_date between l.date_from and l.date_to))
   where r.id = any(p_ids) and r.leave_type <> 'แลกคาบ';
  select coalesce(array_agg(distinct x), '{}') into rq from (
    select request_id x from public.sub_records where id = any(p_ids) and leave_type <> 'แลกคาบ' and request_id is not null
    union select request_id from public.sub_leaves where id = any(lv) and request_id is not null) s;
  update public.sub_records r set leave_type = p_type, updated_at = now()
   where r.leave_type <> 'แลกคาบ' and r.leave_type <> p_type
     and (r.id = any(p_ids) or r.request_id = any(rq)
          or exists (select 1 from public.sub_leaves l where l.id = any(lv)
                      and l.teacher_name = r.absent_teacher and r.sub_date between l.date_from and l.date_to));
  get diagnostics n = row_count;
  update public.sub_requests set leave_type = p_type where id = any(rq) and leave_type <> p_type;
  update public.sub_leaves   set leave_type = p_type where id = any(lv) and leave_type <> p_type;
  return n;
end $$;
revoke execute on function public.sub_records_set_type(uuid[], text, boolean) from public, anon;
grant execute on function public.sub_records_set_type(uuid[], text, boolean) to authenticated;
