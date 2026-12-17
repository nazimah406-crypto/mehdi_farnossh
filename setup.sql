-- اتاق مطالعهٔ مهدی و فرنوش
-- کل این فایل را در Supabase > SQL Editor جای‌گذاری و Run کنید (اجرای دوباره هم بی‌خطر است).

create table if not exists public.mf_rooms (
  code           text primary key,
  host           text not null check (host in ('mehdi','farnoosh')),
  minutes        int  not null default 60 check (minutes in (60,90,120)),
  ready_mehdi    boolean not null default false,
  ready_farnoosh boolean not null default false,
  seen_mehdi     timestamptz,
  seen_farnoosh  timestamptz,
  started_at     timestamptz,
  created_at     timestamptz not null default now()
);

create table if not exists public.mf_sessions (
  id       bigint generated always as identity primary key,
  code     text not null references public.mf_rooms(code) on delete cascade,
  minutes  int  not null,
  ended_at timestamptz not null
);
create index if not exists mf_sessions_code on public.mf_sessions(code);

-- دسترسی مستقیم به جدول‌ها بسته است؛ فقط از طریق تابع‌ها و با داشتن کد اتاق.
alter table public.mf_rooms    enable row level security;
alter table public.mf_sessions enable row level security;

-- وضعیت اتاق: حضور را ثبت می‌کند و اگر زمان جلسه تمام شده باشد آن را در تقویم می‌نویسد.
create or replace function public.mf_state(p_code text, p_who text, p_known int default -1)
returns json language plpgsql security definer set search_path = public as $$
declare r mf_rooms; n int; t timestamptz := clock_timestamp();
begin
  if auth.uid() is null then raise exception 'authentication_required'; end if;
  if p_who not in ('mehdi','farnoosh') then raise exception 'bad_user'; end if;
  select * into r from mf_rooms where code = p_code for update;
  if not found then raise exception 'room_not_found'; end if;

  if p_who = 'mehdi' then r.seen_mehdi := t; else r.seen_farnoosh := t; end if;

  if r.started_at is not null and r.started_at + make_interval(mins => r.minutes) <= t then
    insert into mf_sessions(code, minutes, ended_at)
      values (r.code, r.minutes, r.started_at + make_interval(mins => r.minutes));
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
    'minutes', r.minutes,
    'startedAt', extract(epoch from r.started_at) * 1000,
    'ready', json_build_object('mehdi', r.ready_mehdi, 'farnoosh', r.ready_farnoosh),
    'online', json_build_object(
      'mehdi',    coalesce(t - r.seen_mehdi    < interval '12 seconds', false),
      'farnoosh', coalesce(t - r.seen_farnoosh < interval '12 seconds', false)),
    'count', n,
    'sessions', case when n = p_known then null else (
      select coalesce(json_agg(json_build_object(
        'minutes', s.minutes, 'endedAt', extract(epoch from s.ended_at) * 1000) order by s.id), '[]'::json)
      from mf_sessions s where s.code = r.code) end
  );
end $$;

create or replace function public.mf_create(p_code text, p_who text, p_minutes int)
returns json language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'authentication_required'; end if;
  if p_code !~ '^[A-Z0-9]{8}
  insert into mf_rooms(code, host, minutes) values (p_code, p_who, p_minutes);
  return mf_state(p_code, p_who);
end $$;

-- p_action: ready | unready | minutes | start | stop | leave
create or replace function public.mf_action(p_code text, p_who text, p_action text, p_minutes int default null)
returns json language plpgsql security definer set search_path = public as $$
declare r mf_rooms;
begin
  if auth.uid() is null then raise exception 'authentication_required'; end if;
  if p_who not in ('mehdi','farnoosh') then raise exception 'bad_user'; end if;
  perform mf_state(p_code, p_who);          -- ابتدا جلسهٔ تمام‌شده ثبت می‌شود
  select * into r from mf_rooms where code = p_code for update;

  if p_action in ('ready','unready') and r.started_at is null then
    if p_who = 'mehdi' then update mf_rooms set ready_mehdi = (p_action = 'ready') where code = p_code;
    else update mf_rooms set ready_farnoosh = (p_action = 'ready') where code = p_code; end if;

  elsif p_action = 'minutes' and r.started_at is null and p_who = r.host then
    update mf_rooms set minutes = p_minutes, ready_mehdi = false, ready_farnoosh = false where code = p_code;

  elsif p_action = 'start' and r.started_at is null and p_who = r.host
        and r.ready_mehdi and r.ready_farnoosh
        and r.seen_mehdi    > clock_timestamp() - interval '12 seconds'
        and r.seen_farnoosh > clock_timestamp() - interval '12 seconds' then
    update mf_rooms set started_at = clock_timestamp() where code = p_code;

  elsif p_action = 'stop' and r.started_at is not null then
    update mf_rooms set started_at = null, ready_mehdi = false, ready_farnoosh = false where code = p_code;

  elsif p_action = 'leave' then
    if p_who = 'mehdi' then
      update mf_rooms set seen_mehdi = null, ready_mehdi = ready_mehdi and started_at is not null where code = p_code;
    else
      update mf_rooms set seen_farnoosh = null, ready_farnoosh = ready_farnoosh and started_at is not null where code = p_code;
    end if;
    return null;
  end if;

  return mf_state(p_code, p_who);
end $$;

grant execute on function public.mf_state(text,text,int), public.mf_create(text,text,int),
  public.mf_action(text,text,text,int) to anon, authenticated; then raise exception 'bad_code'; end if;
  if p_who not in ('mehdi','farnoosh') then raise exception 'bad_user'; end if;
  if p_minutes not in (60,90,120) then raise exception 'bad_minutes'; end if;
  insert into mf_rooms(code, host, minutes) values (p_code, p_who, p_minutes);
  return mf_state(p_code, p_who);
end $$;

-- p_action: ready | unready | minutes | start | stop | leave
create or replace function public.mf_action(p_code text, p_who text, p_action text, p_minutes int default null)
returns json language plpgsql security definer set search_path = public as $$
declare r mf_rooms;
begin
  perform mf_state(p_code, p_who);          -- ابتدا جلسهٔ تمام‌شده ثبت می‌شود
  select * into r from mf_rooms where code = p_code for update;

  if p_action in ('ready','unready') and r.started_at is null then
    if p_who = 'mehdi' then update mf_rooms set ready_mehdi = (p_action = 'ready') where code = p_code;
    else update mf_rooms set ready_farnoosh = (p_action = 'ready') where code = p_code; end if;

  elsif p_action = 'minutes' and r.started_at is null and p_who = r.host then
    update mf_rooms set minutes = p_minutes, ready_mehdi = false, ready_farnoosh = false where code = p_code;

  elsif p_action = 'start' and r.started_at is null and p_who = r.host
        and r.ready_mehdi and r.ready_farnoosh
        and r.seen_mehdi    > clock_timestamp() - interval '12 seconds'
        and r.seen_farnoosh > clock_timestamp() - interval '12 seconds' then
    update mf_rooms set started_at = clock_timestamp() where code = p_code;

  elsif p_action = 'stop' and r.started_at is not null then
    update mf_rooms set started_at = null, ready_mehdi = false, ready_farnoosh = false where code = p_code;

  elsif p_action = 'leave' then
    if p_who = 'mehdi' then
      update mf_rooms set seen_mehdi = null, ready_mehdi = ready_mehdi and started_at is not null where code = p_code;
    else
      update mf_rooms set seen_farnoosh = null, ready_farnoosh = ready_farnoosh and started_at is not null where code = p_code;
    end if;
    return null;
  end if;

  return mf_state(p_code, p_who);
end $$;

-- جلسات مطالعهٔ مستقل هر نفر؛ حتی یک دقیقه یا کمتر ثبت می‌شود.
create table if not exists public.mf_focus_sessions (
  id bigint generated always as identity primary key,
  code text not null references public.mf_rooms(code) on delete cascade,
  who text not null check (who in ('mehdi','farnoosh')),
  started_at timestamptz not null default clock_timestamp(),
  ended_at timestamptz,
  created_at timestamptz not null default clock_timestamp()
);
create index if not exists mf_focus_sessions_code_started on public.mf_focus_sessions(code, started_at);
create unique index if not exists mf_focus_one_active_per_person on public.mf_focus_sessions(code, who) where ended_at is null;
alter table public.mf_focus_sessions enable row level security;
revoke all on public.mf_focus_sessions from anon, authenticated;

create or replace function public.mf_focus_payload(p_code text)
returns json language plpgsql security definer set search_path = public as $$
declare t timestamptz := clock_timestamp();
begin
  if auth.uid() is null then raise exception 'authentication_required'; end if;
  if not exists(select 1 from mf_rooms where code=p_code) then raise exception 'room_not_found'; end if;
  return json_build_object(
    'now', extract(epoch from t)*1000,
    'sessions', coalesce((
      select json_agg(json_build_object(
        'id', f.id, 'who', f.who,
        'startedAt', extract(epoch from f.started_at)*1000,
        'endedAt', case when f.ended_at is null then null else extract(epoch from f.ended_at)*1000 end,
        'seconds', greatest(0, floor(extract(epoch from (coalesce(f.ended_at,t)-f.started_at))))::int
      ) order by f.started_at desc)
      from mf_focus_sessions f where f.code=p_code
    ), '[]'::json)
  );
end $$;

create or replace function public.mf_focus_history(p_code text)
returns json language plpgsql security definer set search_path = public as $$
begin
  return mf_focus_payload(p_code);
end $$;

create or replace function public.mf_focus_start(p_code text, p_who text)
returns json language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'authentication_required'; end if;
  if p_who not in ('mehdi','farnoosh') then raise exception 'bad_user'; end if;
  if not exists(select 1 from mf_rooms where code=p_code) then raise exception 'room_not_found'; end if;
  insert into mf_focus_sessions(code,who) values(p_code,p_who)
    on conflict (code,who) where ended_at is null do nothing;
  return mf_focus_payload(p_code);
end $$;

create or replace function public.mf_focus_stop(p_code text, p_who text)
returns json language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'authentication_required'; end if;
  if p_who not in ('mehdi','farnoosh') then raise exception 'bad_user'; end if;
  update mf_focus_sessions set ended_at=clock_timestamp()
   where code=p_code and who=p_who and ended_at is null;
  return mf_focus_payload(p_code);
end $$;

revoke all on function public.mf_state(text,text,int), public.mf_create(text,text,int),
  public.mf_action(text,text,text,int), public.mf_focus_payload(text),
  public.mf_focus_history(text), public.mf_focus_start(text,text),
  public.mf_focus_stop(text) from public, anon;
grant execute on function public.mf_state(text,text,int), public.mf_create(text,text,int),
  public.mf_action(text,text,text,int), public.mf_focus_payload(text),
  public.mf_focus_history(text), public.mf_focus_start(text,text),
  public.mf_focus_stop(text) to authenticated;
