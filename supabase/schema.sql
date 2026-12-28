-- nysc_telescope schema. 모든 접근은 RPC(security definer)로만 한다.
create extension if not exists pgcrypto;

create table if not exists public.rooms(
  id uuid primary key default gen_random_uuid(),
  name text not null,
  operator text not null default '',
  token text not null unique,
  status text not null default 'open' check (status in ('open','closed')),
  graded_at timestamptz,
  created_at timestamptz not null default now()
);
create table if not exists public.participants(
  room_id uuid not null references public.rooms(id) on delete cascade,
  client uuid not null,
  grp text not null,
  name text not null,
  joined_at timestamptz not null default now(),
  last_seen timestamptz not null default now(),
  primary key(room_id, client)
);
create table if not exists public.submissions(
  room_id uuid not null references public.rooms(id) on delete cascade,
  client uuid not null,
  grp text not null,
  name text not null,
  answers jsonb not null,
  submitted_at timestamptz not null default now(),
  score int,
  results jsonb,
  primary key(room_id, client)
);
create table if not exists public.answer_key(
  no int primary key check (no between 1 and 10),
  answer text not null,
  kind text not null,
  points int not null default 10
);
insert into public.answer_key(no,answer,kind) values
 (1,'우주','글'),(2,'북극곰','사진'),(3,'지구','글'),(4,'토끼','사진'),(5,'달','글'),
 (6,'코난','사진'),(7,'가족','글'),(8,'짱구','사진'),(9,'태양','글'),(10,'펭귄','사진')
on conflict (no) do nothing;

alter table public.rooms enable row level security;
alter table public.participants enable row level security;
alter table public.submissions enable row level security;
alter table public.answer_key enable row level security;
revoke all on public.rooms, public.participants, public.submissions, public.answer_key from anon, authenticated;

create table if not exists public.admin_emails(email text primary key);
alter table public.admin_emails enable row level security;
revoke all on public.admin_emails from anon, authenticated;
-- 운영자 이메일은 여기에 추가: insert into public.admin_emails values ('이메일');
create or replace function public.is_admin() returns boolean language sql stable security definer set search_path=public as $$
  select coalesce(auth.role(),'')='authenticated' and coalesce((auth.jwt()->>'is_anonymous')::boolean,false)=false
     and exists(select 1 from public.admin_emails where lower(email)=lower(auth.jwt()->>'email')) $$;

create or replace function public.norm(t text) returns text language sql immutable as $$
  select lower(regexp_replace(coalesce(t,''),'[\s\u00a0]+','','g')) $$;

-- ===== 참가자 =====
create or replace function public.get_open_room(p_token text) returns json
language sql security definer set search_path=public as $$
  select json_build_object('id',id,'name',name) from rooms where token=p_token and status='open' $$;

create or replace function public.join_room(p_room uuid,p_client uuid,p_grp text,p_name text) returns json
language plpgsql security definer set search_path=public as $$
declare r rooms; s submissions;
begin
  select * into r from rooms where id=p_room and status='open';
  if not found then raise exception 'room_closed'; end if;
  p_grp:=left(trim(coalesce(p_grp,'')),30); p_name:=left(trim(coalesce(p_name,'')),30);
  if p_grp='' or p_name='' then raise exception 'name_required'; end if;
  insert into participants(room_id,client,grp,name) values(p_room,p_client,p_grp,p_name)
   on conflict (room_id,client) do update set grp=excluded.grp,name=excluded.name,last_seen=now();
  select * into s from submissions where room_id=p_room and client=p_client;
  return json_build_object('room',r.name,'submitted',found,'answers',s.answers,'locked',r.graded_at is not null);
end $$;

create or replace function public.heartbeat(p_room uuid,p_client uuid) returns text
language plpgsql security definer set search_path=public as $$
declare st text;
begin
  select status into st from rooms where id=p_room;
  update participants set last_seen=now() where room_id=p_room and client=p_client;
  return coalesce(st,'closed');
end $$;

create or replace function public.submit_answers(p_room uuid,p_client uuid,p_grp text,p_name text,p_answers jsonb) returns json
language plpgsql security definer set search_path=public as $$
declare r rooms; a jsonb:='[]'::jsonb; i int;
begin
  select * into r from rooms where id=p_room;
  if not found or r.status<>'open' then raise exception 'room_closed'; end if;
  if r.graded_at is not null then raise exception 'graded'; end if;
  if not exists(select 1 from participants where room_id=p_room and client=p_client) then raise exception 'not_joined'; end if;
  p_grp:=left(trim(coalesce(p_grp,'')),30); p_name:=left(trim(coalesce(p_name,'')),30);
  if p_grp='' or p_name='' then raise exception 'name_required'; end if;
  for i in 0..9 loop a:=a||to_jsonb(left(trim(coalesce(p_answers->>i,'')),40)); end loop;
  insert into submissions(room_id,client,grp,name,answers) values(p_room,p_client,p_grp,p_name,a)
   on conflict (room_id,client) do update set grp=excluded.grp,name=excluded.name,answers=excluded.answers,submitted_at=now(),score=null,results=null;
  update participants set grp=p_grp,name=p_name where room_id=p_room and client=p_client;
  return json_build_object('ok',true);
end $$;

-- ===== 운영자 =====
create or replace function public.list_rooms() returns json
language plpgsql security definer set search_path=public as $$
begin
  if not is_admin() then raise exception 'forbidden'; end if;
  return coalesce((select json_agg(x order by x.created_at desc) from (
    select r.id,r.name,r.operator,r.token,r.status,r.graded_at,r.created_at,
      (select count(*) from participants p where p.room_id=r.id) as people,
      (select count(*) from submissions s where s.room_id=r.id) as submitted
    from rooms r order by r.created_at desc limit 30) x),'[]'::json);
end $$;

create or replace function public.open_room(p_name text,p_operator text,p_token text) returns json
language plpgsql security definer set search_path=public as $$
declare r rooms;
begin
  if not is_admin() then raise exception 'forbidden'; end if;
  p_name:=left(trim(coalesce(p_name,'')),40); if p_name='' then raise exception 'name_required'; end if;
  insert into rooms(name,operator,token) values(p_name,left(trim(coalesce(p_operator,'')),30),p_token) returning * into r;
  return row_to_json(r);
end $$;

create or replace function public.close_room(p_room uuid) returns void
language plpgsql security definer set search_path=public as $$
begin if not is_admin() then raise exception 'forbidden'; end if;
  update rooms set status='closed' where id=p_room; end $$;

create or replace function public.reopen_room(p_room uuid) returns void
language plpgsql security definer set search_path=public as $$
begin if not is_admin() then raise exception 'forbidden'; end if;
  update rooms set status='open' where id=p_room; end $$;

create or replace function public.delete_room(p_room uuid) returns void
language plpgsql security definer set search_path=public as $$
begin if not is_admin() then raise exception 'forbidden'; end if;
  delete from rooms where id=p_room; end $$;

create or replace function public.get_room_state(p_room uuid) returns json
language plpgsql security definer set search_path=public as $$
declare r rooms;
begin
  if not is_admin() then raise exception 'forbidden'; end if;
  select * into r from rooms where id=p_room;
  if not found then raise exception 'not_found'; end if;
  return json_build_object(
   'room',json_build_object('id',r.id,'name',r.name,'operator',r.operator,'token',r.token,'status',r.status,'graded_at',r.graded_at),
   'people',coalesce((select json_agg(json_build_object('client',p.client,'grp',p.grp,'name',p.name,
        'online',p.last_seen>now()-interval '25 seconds',
        'submitted',s.client is not null) order by p.joined_at)
      from participants p left join submissions s on s.room_id=p.room_id and s.client=p.client where p.room_id=p_room),'[]'::json),
   'subs',coalesce((select json_agg(json_build_object('client',s.client,'grp',s.grp,'name',s.name,'answers',s.answers,
        'submitted_at',s.submitted_at,'score',s.score,'results',s.results) order by s.submitted_at)
      from submissions s where s.room_id=p_room),'[]'::json));
end $$;

create or replace function public.get_answer_key() returns json
language plpgsql security definer set search_path=public as $$
begin if not is_admin() then raise exception 'forbidden'; end if;
  return (select json_agg(json_build_object('no',no,'answer',answer,'kind',kind,'points',points) order by no) from answer_key); end $$;

-- 운영자가 요청했을 때만 채점
create or replace function public.grade_room(p_room uuid) returns json
language plpgsql security definer set search_path=public as $$
begin
  if not is_admin() then raise exception 'forbidden'; end if;
  update submissions s set
    results=g.res, score=g.sc
  from (
    select s2.client,
      (select jsonb_agg(norm(s2.answers->>(k.no-1))=norm(k.answer) order by k.no) from answer_key k) as res,
      (select coalesce(sum(k.points) filter (where norm(s2.answers->>(k.no-1))=norm(k.answer)),0) from answer_key k) as sc
    from submissions s2 where s2.room_id=p_room) g
  where s.room_id=p_room and s.client=g.client;
  update rooms set graded_at=now() where id=p_room;
  return json_build_object('ok',true);
end $$;

create or replace function public.ungrade_room(p_room uuid) returns void
language plpgsql security definer set search_path=public as $$
begin if not is_admin() then raise exception 'forbidden'; end if;
  update submissions set score=null,results=null where room_id=p_room;
  update rooms set graded_at=null where id=p_room; end $$;

revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function public.get_open_room(text), public.join_room(uuid,uuid,text,text),
  public.heartbeat(uuid,uuid), public.submit_answers(uuid,uuid,text,text,jsonb) to anon, authenticated;
grant execute on function public.list_rooms(), public.open_room(text,text,text), public.close_room(uuid),
  public.reopen_room(uuid), public.delete_room(uuid), public.get_room_state(uuid), public.get_answer_key(),
  public.grade_room(uuid), public.ungrade_room(uuid), public.is_admin() to authenticated;
