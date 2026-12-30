-- DOOM Faction Auction — run once in the Supabase SQL Editor.
-- Before running, replace __ADMIN_HASH__ with the SHA-256 hash of a random organizer secret.
-- Never put the password into config.js, GitHub or a public URL.
create extension if not exists pgcrypto with schema extensions;
create schema if not exists auction_private;
revoke all on schema auction_private from public, anon, authenticated;

create table if not exists auction_private.auction_settings (
  singleton boolean primary key default true check(singleton),
  admin_hash text not null,
  locked boolean not null default false,
  doom_budget integer not null default 100
);
insert into auction_private.auction_settings(singleton,admin_hash,locked,doom_budget)
values(true,'__ADMIN_HASH__',false,100)
on conflict (singleton) do nothing;

create table if not exists auction_private.auction_factions (
  id integer primary key check(id between 1 and 18),
  name text not null,
  logo text not null default ''
);
insert into auction_private.auction_factions (id,name)
select i, 'Faction ' || lpad(i::text,2,'0') from generate_series(1,18) as i
on conflict (id) do nothing;

create table if not exists auction_private.auction_players (
  id bigint generated always as identity primary key,
  name text not null unique,
  token_hash text not null unique,
  created_at timestamptz not null default now()
);

create table if not exists auction_private.auction_claims (
  player_id bigint not null references auction_private.auction_players(id) on delete cascade,
  faction_id integer not null references auction_private.auction_factions(id),
  bid integer not null default 0 check(bid>=0),
  updated_at timestamptz not null default now(),
  primary key(player_id,faction_id)
);

-- Do not expose tables for direct REST access. Only the carefully validated RPCs below.
alter table auction_private.auction_settings enable row level security;
alter table auction_private.auction_factions enable row level security;
alter table auction_private.auction_players enable row level security;
alter table auction_private.auction_claims enable row level security;
revoke all on auction_private.auction_settings,auction_private.auction_factions,auction_private.auction_players,auction_private.auction_claims from anon,authenticated;

create or replace function auction_private.auction_public_state()
returns jsonb language sql security definer set search_path = auction_private, extensions, pg_temp as $$
 select jsonb_build_object(
   'locked',(select locked from auction_settings where singleton),
   'budget',(select doom_budget from auction_settings where singleton),
   'factions', coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name,'logo',logo) order by id) from auction_factions),'[]'::jsonb),
   'players',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by id) from auction_players),'[]'::jsonb),
   'claims',coalesce((select jsonb_agg(jsonb_build_object('player_id',player_id,'faction_id',faction_id,'bid',bid) order by faction_id,player_id) from auction_claims),'[]'::jsonb)
 );
$$;

create or replace function auction_private.auction_player_id(p_token text)
returns bigint language sql stable security definer set search_path = auction_private, extensions, pg_temp as $$
  select id from auction_players where token_hash=encode(digest(coalesce(p_token,''),'sha256'),'hex') limit 1;
$$;

create or replace function auction_private.auction_admin_valid(p_password text)
returns boolean language sql stable security definer set search_path = auction_private, extensions, pg_temp as $$
  select coalesce((select admin_hash=encode(digest(coalesce(p_password,''),'sha256'),'hex') from auction_settings where singleton),false);
$$;

create or replace function auction_private.auction_join(p_token text,p_faction_id integer)
returns jsonb language plpgsql security definer set search_path = auction_private, extensions, pg_temp as $$
declare v_player bigint; v_n integer;
begin
 perform pg_advisory_xact_lock(790101);
 if (select locked from auction_settings where singleton) then raise exception 'Auction is locked'; end if;
 v_player := auction_player_id(p_token);
 if v_player is null then raise exception 'Invalid personal link'; end if;
 if not exists(select 1 from auction_factions where id=p_faction_id) then raise exception 'Unknown faction'; end if;
 if exists(select 1 from auction_claims where player_id=v_player and faction_id=p_faction_id) then return auction_public_state(); end if;
 select count(*) into v_n from auction_claims where player_id=v_player;
 if v_n >= 2 then raise exception 'You can select only two factions'; end if;
 insert into auction_claims(player_id,faction_id,bid) values(v_player,p_faction_id,0);
 return auction_public_state();
end $$;

create or replace function auction_private.auction_leave(p_token text,p_faction_id integer)
returns jsonb language plpgsql security definer set search_path = auction_private, extensions, pg_temp as $$
declare v_player bigint; v_bid integer;
begin
 perform pg_advisory_xact_lock(790101);
 if (select locked from auction_settings where singleton) then raise exception 'Auction is locked'; end if;
 v_player := auction_player_id(p_token);
 if v_player is null then raise exception 'Invalid personal link'; end if;
 select bid into v_bid from auction_claims where player_id=v_player and faction_id=p_faction_id;
 if v_bid is null then raise exception 'You have not joined this faction'; end if;
 if v_bid > 0 then raise exception 'A placed bid is binding. You cannot leave this faction'; end if;
 delete from auction_claims where player_id=v_player and faction_id=p_faction_id;
 return auction_public_state();
end $$;

create or replace function auction_private.auction_bid(p_token text,p_faction_id integer,p_new_bid integer)
returns jsonb language plpgsql security definer set search_path = auction_private, extensions, pg_temp as $$
declare v_player bigint; v_old integer; v_other integer; v_spent integer; v_budget integer;
begin
 perform pg_advisory_xact_lock(790101);
 if (select locked from auction_settings where singleton) then raise exception 'Auction is locked'; end if;
 v_player := auction_player_id(p_token);
 if v_player is null then raise exception 'Invalid personal link'; end if;
 select bid into v_old from auction_claims where player_id=v_player and faction_id=p_faction_id;
 if v_old is null then raise exception 'Join the faction before bidding'; end if;
 if p_new_bid is null or p_new_bid <= v_old then raise exception 'New bid must be higher than your current bid'; end if;
 select coalesce(max(bid),0) into v_other from auction_claims where faction_id=p_faction_id and player_id<>v_player;
 if p_new_bid <= v_other then raise exception 'Bid must exceed the leading rival bid (% Doom)',v_other; end if;
 select coalesce(sum(bid),0) into v_spent from auction_claims where player_id=v_player;
 select doom_budget into v_budget from auction_settings where singleton;
 if v_spent::bigint-v_old+p_new_bid > v_budget then raise exception 'Not enough available Doom'; end if;
 update auction_claims set bid=p_new_bid,updated_at=now() where player_id=v_player and faction_id=p_faction_id;
 return auction_public_state();
end $$;

create or replace function auction_private.auction_add_player(p_password text,p_name text,p_token text)
returns jsonb language plpgsql security definer set search_path = auction_private, extensions, pg_temp as $$
declare v_name text;
begin
 perform pg_advisory_xact_lock(790101);
 if not auction_admin_valid(p_password) then raise exception 'Wrong admin password'; end if;
 v_name:=btrim(coalesce(p_name,''));
 if length(v_name)<2 or length(v_name)>40 then raise exception 'Player name must be 2–40 characters'; end if;
 if coalesce(p_token,'') !~ '^[0-9a-f]{64}$' then raise exception 'Invalid personal token'; end if;
 if exists(select 1 from auction_players where lower(name)=lower(v_name)) then raise exception 'Player name already exists'; end if;
 insert into auction_players(name,token_hash) values(v_name,encode(digest(p_token,'sha256'),'hex'));
 return auction_public_state();
end $$;

create or replace function auction_private.auction_rotate_link(p_password text,p_player_id bigint,p_new_token text)
returns jsonb language plpgsql security definer set search_path = auction_private, extensions, pg_temp as $$
begin
 perform pg_advisory_xact_lock(790101);
 if not auction_admin_valid(p_password) then raise exception 'Wrong admin password'; end if;
 if coalesce(p_new_token,'') !~ '^[0-9a-f]{64}$' then raise exception 'Invalid personal token'; end if;
 update auction_players set token_hash=encode(digest(p_new_token,'sha256'),'hex') where id=p_player_id;
 if not found then raise exception 'Player not found'; end if;
 return auction_public_state();
end $$;

create or replace function auction_private.auction_set_locked(p_password text,p_locked boolean)
returns jsonb language plpgsql security definer set search_path = auction_private, extensions, pg_temp as $$
begin
 perform pg_advisory_xact_lock(790101);
 if not auction_admin_valid(p_password) then raise exception 'Wrong admin password'; end if;
 if p_locked is null then raise exception 'Lock status required'; end if;
 if p_locked and (
    exists(select 1 from auction_players p where (select count(*) from auction_claims c where c.player_id=p.id)<>2)
    or exists(select faction_id from auction_claims group by faction_id having count(*)>1)
    or not exists(select 1 from auction_players)
 ) then raise exception 'Every player must have two uncontested factions before locking'; end if;
 update auction_settings set locked=p_locked where singleton;
 return auction_public_state();
end $$;

-- Optionally: use auction_admin_reset_claim to resolve a deadlock or an accidental bid.
-- This is organizer-only and intentionally exceptional; never callable by players.
create or replace function auction_private.auction_admin_reset_claim(p_password text,p_player_id bigint,p_faction_id integer)
returns jsonb language plpgsql security definer set search_path = auction_private, extensions, pg_temp as $$
begin
 perform pg_advisory_xact_lock(790101);
 if not auction_admin_valid(p_password) then raise exception 'Wrong admin password'; end if;
 delete from auction_claims where player_id=p_player_id and faction_id=p_faction_id;
 return auction_public_state();
end $$;


create or replace function auction_private.auction_me(p_token text)
returns bigint language sql security definer set search_path = auction_private, extensions, pg_temp as $$
 select auction_player_id(p_token);
$$;

create or replace function auction_private.auction_admin_login(p_password text)
returns boolean language sql security definer set search_path = auction_private, extensions, pg_temp as $$
 select auction_admin_valid(p_password);
$$;

create or replace function auction_private.auction_edit_faction(p_password text,p_faction_id integer,p_name text,p_logo text)
returns jsonb language plpgsql security definer set search_path = auction_private, extensions, pg_temp as $$
begin
 perform pg_advisory_xact_lock(790101);
 if not auction_admin_valid(p_password) then raise exception 'Wrong admin password'; end if;
 if length(btrim(coalesce(p_name,''))) not between 1 and 60 then raise exception 'Invalid faction name'; end if;
 if coalesce(p_logo,'') <> '' and (length(p_logo)>350000 or p_logo !~ '^data:image/(png|jpeg|webp|gif);base64,[A-Za-z0-9+/=]+$') then raise exception 'Invalid image: choose PNG, JPG, WEBP or GIF under 250 KB'; end if;
 update auction_factions set name=btrim(p_name),logo=coalesce(p_logo,'') where id=p_faction_id;
 if not found then raise exception 'Faction not found'; end if;
 return auction_public_state();
end $$;

revoke all on all functions in schema auction_private from public,anon,authenticated;
revoke all on all tables in schema auction_private from public,anon,authenticated;
grant usage on schema auction_private to anon;

create or replace function public.auction_public_state() returns jsonb
language sql security invoker set search_path = '' as $$ select auction_private.auction_public_state(); $$;
revoke all on function public.auction_public_state() from public,anon,authenticated;
grant execute on function public.auction_public_state() to anon;
grant execute on function auction_private.auction_public_state() to anon;

create or replace function public.auction_join(p_token text,p_faction_id integer) returns jsonb
language sql security invoker set search_path = '' as $$ select auction_private.auction_join(p_token,p_faction_id); $$;
revoke all on function public.auction_join(text,integer) from public,anon,authenticated;
grant execute on function public.auction_join(text,integer) to anon;
grant execute on function auction_private.auction_join(text,integer) to anon;

create or replace function public.auction_leave(p_token text,p_faction_id integer) returns jsonb
language sql security invoker set search_path = '' as $$ select auction_private.auction_leave(p_token,p_faction_id); $$;
revoke all on function public.auction_leave(text,integer) from public,anon,authenticated;
grant execute on function public.auction_leave(text,integer) to anon;
grant execute on function auction_private.auction_leave(text,integer) to anon;

create or replace function public.auction_bid(p_token text,p_faction_id integer,p_new_bid integer) returns jsonb
language sql security invoker set search_path = '' as $$ select auction_private.auction_bid(p_token,p_faction_id,p_new_bid); $$;
revoke all on function public.auction_bid(text,integer,integer) from public,anon,authenticated;
grant execute on function public.auction_bid(text,integer,integer) to anon;
grant execute on function auction_private.auction_bid(text,integer,integer) to anon;

create or replace function public.auction_add_player(p_password text,p_name text,p_token text) returns jsonb
language sql security invoker set search_path = '' as $$ select auction_private.auction_add_player(p_password,p_name,p_token); $$;
revoke all on function public.auction_add_player(text,text,text) from public,anon,authenticated;
grant execute on function public.auction_add_player(text,text,text) to anon;
grant execute on function auction_private.auction_add_player(text,text,text) to anon;

create or replace function public.auction_rotate_link(p_password text,p_player_id bigint,p_new_token text) returns jsonb
language sql security invoker set search_path = '' as $$ select auction_private.auction_rotate_link(p_password,p_player_id,p_new_token); $$;
revoke all on function public.auction_rotate_link(text,bigint,text) from public,anon,authenticated;
grant execute on function public.auction_rotate_link(text,bigint,text) to anon;
grant execute on function auction_private.auction_rotate_link(text,bigint,text) to anon;

create or replace function public.auction_set_locked(p_password text,p_locked boolean) returns jsonb
language sql security invoker set search_path = '' as $$ select auction_private.auction_set_locked(p_password,p_locked); $$;
revoke all on function public.auction_set_locked(text,boolean) from public,anon,authenticated;
grant execute on function public.auction_set_locked(text,boolean) to anon;
grant execute on function auction_private.auction_set_locked(text,boolean) to anon;

create or replace function public.auction_admin_reset_claim(p_password text,p_player_id bigint,p_faction_id integer) returns jsonb
language sql security invoker set search_path = '' as $$ select auction_private.auction_admin_reset_claim(p_password,p_player_id,p_faction_id); $$;
revoke all on function public.auction_admin_reset_claim(text,bigint,integer) from public,anon,authenticated;
grant execute on function public.auction_admin_reset_claim(text,bigint,integer) to anon;
grant execute on function auction_private.auction_admin_reset_claim(text,bigint,integer) to anon;

create or replace function public.auction_me(p_token text) returns bigint
language sql security invoker set search_path = '' as $$ select auction_private.auction_me(p_token); $$;
revoke all on function public.auction_me(text) from public,anon,authenticated;
grant execute on function public.auction_me(text) to anon;
grant execute on function auction_private.auction_me(text) to anon;

create or replace function public.auction_admin_login(p_password text) returns boolean
language sql security invoker set search_path = '' as $$ select auction_private.auction_admin_login(p_password); $$;
revoke all on function public.auction_admin_login(text) from public,anon,authenticated;
grant execute on function public.auction_admin_login(text) to anon;
grant execute on function auction_private.auction_admin_login(text) to anon;

create or replace function public.auction_edit_faction(p_password text,p_faction_id integer,p_name text,p_logo text) returns jsonb
language sql security invoker set search_path = '' as $$ select auction_private.auction_edit_faction(p_password,p_faction_id,p_name,p_logo); $$;
revoke all on function public.auction_edit_faction(text,integer,text,text) from public,anon,authenticated;
grant execute on function public.auction_edit_faction(text,integer,text,text) to anon;
grant execute on function auction_private.auction_edit_faction(text,integer,text,text) to anon;
