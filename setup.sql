-- اتاق مطالعهٔ مهدی و فرنوش (نسخهٔ حساب‌دار)
-- کل این فایل را در Supabase > SQL Editor جای‌گذاری و Run کنید (اجرای دوباره هم بی‌خطر است).

create table if not exists public.mf_rooms (
  code           text primary key,
  host           text not null check (host in ('mehdi','farnoosh')),
  minutes        int  not null default 60,
  ready_mehdi    boolean not null default false,
  ready_farnoosh boolean not null default false,
  seen_mehdi     timestamptz,
  seen_farnoosh  timestamptz,
  started_at     timestamptz,
  created_at     timestamptz not null default now()
);
alter table public.mf_rooms drop constraint if exists mf_rooms_minutes_check;
alter table public.mf_rooms add constraint mf_rooms_minutes_check check (minutes between 1 and 600);

create table if not exists public.mf_sessions (
  id       bigint generated always as identity primary key,
  code     text not null references public.mf_rooms(code) on delete cascade,
  minutes  int  not null,
  ended_at timestamptz not null
);
alter table public.mf_sessions add column if not exists started_at timestamptz;
alter table public.mf_sessions add column if not exists done boolean not null default true;
create index if not exists mf_sessions_code on public.mf_sessions(code);

-- هر حساب کاربری یک جایگاه (مهدی یا فرنوش) در یک اتاق دارد
create table if not exists public.mf_profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  who     text not null check (who in ('mehdi','farnoosh')),
  code    text references public.mf_rooms(code) on delete set null
);
create unique index if not exists mf_profiles_seat on public.mf_profiles(code, who);

-- دسترسی مستقیم به جدول‌ها بسته است؛ فقط از طریق تابع‌ها و فقط برای کاربر واردشده.
alter table public.mf_rooms    enable row level security;
alter table public.mf_sessions enable row level security;
alter table public.mf_profiles enable row level security;

-- توابع نسخهٔ قبلی (بدون حساب) حذف می‌شوند تا کسی با کد از بیرون وارد نشود
drop function if exists public.mf_state(text,text,int);
drop function if exists public.mf_create(text,text,int);
drop function if exists public.mf_action(text,text,text,int);

create or replace function public.mf_me()
returns json language sql security definer set search_path = public as $$
  select coalesce((select json_build_object('who', who, 'code', code) from mf_profiles where user_id = auth.uid()),
                  json_build_object('who', null, 'code', null));
$$;

-- وضعیت اتاق: حضور را ثبت می‌کند و جلسهٔ تمام‌شده را در تقویم می‌نویسد.
create or replace function public.mf_state(p_known int default -1)
returns json language plpgsql security definer set search_path = public as $$
declare pr mf_profiles; r mf_rooms; n int; t timestamptz := clock_timestamp(); ls timestamptz;
begin
  select * into pr from mf_profiles where user_id = auth.uid();
  if not found or pr.code is null then raise exception 'no_room'; end if;
  select * into r from mf_rooms where code = pr.code for update;
  if not found then raise exception 'no_room'; end if;

  ls := greatest(r.seen_mehdi, r.seen_farnoosh);   -- آخرین حضور، پیش از ثبت حضور فعلی
  if pr.who = 'mehdi' then r.seen_mehdi := t; else r.seen_farnoosh := t; end if;

  if r.started_at is not null and r.started_at + make_interval(mins => r.minutes) <= t then
    insert into mf_sessions(code, minutes, started_at, ended_at, done)
      values (r.code, r.minutes, r.started_at, r.started_at + make_interval(mins => r.minutes), true);
    r.started_at := null; r.ready_mehdi := false; r.ready_farnoosh := false;
  elsif r.started_at is not null and r.minutes >= 600 and ls is not null and ls < t - interval '15 minutes' then
    -- جلسهٔ آزاد که هر دو صفحه را رها کرده‌اند: تا آخرین حضور حساب می‌شود، نه ۱۰ ساعت کامل
    if ls > r.started_at then
      insert into mf_sessions(code, minutes, started_at, ended_at, done)
        values (r.code, greatest(1, round(extract(epoch from ls - r.started_at) / 60.0)), r.started_at, ls, false);
    end if;
    r.started_at := null; r.ready_mehdi := false; r.ready_farnoosh := false;
  end if;

  update mf_rooms set seen_mehdi = r.seen_mehdi, seen_farnoosh = r.seen_farnoosh,
    started_at = r.started_at, ready_mehdi = r.ready_mehdi, ready_farnoosh = r.ready_farnoosh
    where code = r.code;

  select count(*) into n from mf_sessions where code = r.code;

  return json_build_object(
    'now', extract(epoch from t) * 1000,
    'code', r.code,
    'host', r.host,
    'who', pr.who,
    'minutes', r.minutes,
    'startedAt', extract(epoch from r.started_at) * 1000,
    'ready', json_build_object('mehdi', r.ready_mehdi, 'farnoosh', r.ready_farnoosh),
    'online', json_build_object(
      'mehdi',    coalesce(t - r.seen_mehdi    < interval '12 seconds', false),
      'farnoosh', coalesce(t - r.seen_farnoosh < interval '12 seconds', false)),
    'count', n,
    'sessions', case when n = p_known then null else (
      select coalesce(json_agg(json_build_object(
        'minutes', s.minutes, 'startedAt', extract(epoch from s.started_at) * 1000,
        'endedAt', extract(epoch from s.ended_at) * 1000, 'done', s.done) order by s.id), '[]'::json)
      from mf_sessions s where s.code = r.code) end
  );
end $$;

-- ساخت اتاق تازه (p_code خالی) یا ورود به اتاق با کد دعوت
create or replace function public.mf_join(p_who text, p_code text default null, p_minutes int default 60)
returns json language plpgsql security definer set search_path = public as $$
declare c text; abc text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; i int;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if p_who not in ('mehdi','farnoosh') then raise exception 'bad_user'; end if;
  if p_code is null or p_code = '' then
    loop
      c := '';
      for i in 1..8 loop c := c || substr(abc, 1 + floor(random() * 32)::int, 1); end loop;
      exit when not exists (select 1 from mf_rooms where code = c);
    end loop;
    insert into mf_rooms(code, host, minutes) values (c, p_who, least(greatest(coalesce(p_minutes, 60), 1), 600));
  else
    c := upper(p_code);
    if not exists (select 1 from mf_rooms where code = c) then raise exception 'room_not_found'; end if;
    if exists (select 1 from mf_profiles where code = c and who = p_who and user_id <> auth.uid()) then
      raise exception 'seat_taken';
    end if;
  end if;
  insert into mf_profiles(user_id, who, code) values (auth.uid(), p_who, c)
    on conflict (user_id) do update set who = excluded.who, code = excluded.code;
  return mf_state();
end $$;

-- p_action: ready | unready | minutes | start | stop | leave
create or replace function public.mf_action(p_action text, p_minutes int default null)
returns json language plpgsql security definer set search_path = public as $$
declare pr mf_profiles; r mf_rooms; w text; t timestamptz;
begin
  perform mf_state();                       -- ابتدا جلسهٔ تمام‌شده ثبت می‌شود
  select * into pr from mf_profiles where user_id = auth.uid();
  w := pr.who;
  select * into r from mf_rooms where code = pr.code for update;
  t := clock_timestamp();

  if p_action in ('ready','unready') and r.started_at is null then
    if w = 'mehdi' then update mf_rooms set ready_mehdi = (p_action = 'ready') where code = r.code;
    else update mf_rooms set ready_farnoosh = (p_action = 'ready') where code = r.code; end if;

  elsif p_action = 'minutes' and r.started_at is null and w = r.host and p_minutes between 1 and 600 then
    update mf_rooms set minutes = p_minutes, ready_mehdi = false, ready_farnoosh = false where code = r.code;

  elsif p_action = 'start' and r.started_at is null and w = r.host
        and r.ready_mehdi and r.ready_farnoosh
        and r.seen_mehdi    > t - interval '12 seconds'
        and r.seen_farnoosh > t - interval '12 seconds' then
    update mf_rooms set started_at = t where code = r.code;

  elsif p_action = 'stop' and r.started_at is not null then
    -- هر مدتی که درس خوانده‌اید، از ۱ ثانیه تا ۱۰ ساعت، دقیق ثبت می‌شود
    if t - r.started_at >= interval '1 second' then
      insert into mf_sessions(code, minutes, started_at, ended_at, done)
        values (r.code, greatest(1, round(extract(epoch from t - r.started_at) / 60.0)), r.started_at, t, false);
    end if;
    update mf_rooms set started_at = null, ready_mehdi = false, ready_farnoosh = false where code = r.code;

  elsif p_action = 'leave' then
    if w = 'mehdi' then
      update mf_rooms set seen_mehdi = null, ready_mehdi = ready_mehdi and started_at is not null where code = r.code;
    else
      update mf_rooms set seen_farnoosh = null, ready_farnoosh = ready_farnoosh and started_at is not null where code = r.code;
    end if;
    update mf_profiles set code = null where user_id = auth.uid();
    return null;
  end if;

  return mf_state();
end $$;

revoke execute on function public.mf_me(), public.mf_state(int), public.mf_join(text,text,int),
  public.mf_action(text,int) from public, anon;
grant execute on function public.mf_me(), public.mf_state(int), public.mf_join(text,text,int),
  public.mf_action(text,int) to authenticated;
