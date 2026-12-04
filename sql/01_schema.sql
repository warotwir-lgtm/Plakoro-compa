-- KoroMate 1.0 — database schema
-- Run once in Supabase → SQL Editor → New query → paste → Run.
-- Safe to re-run: it drops nothing that holds player data, and uses IF NOT EXISTS / OR REPLACE.

create extension if not exists pgcrypto with schema extensions;

-- ─────────────────────────────────────────────────────────────
-- Profiles (one row per account; created automatically on sign-up)
-- ─────────────────────────────────────────────────────────────
create table if not exists public.profiles (
  id            uuid primary key references auth.users(id) on delete cascade,
  username      text not null unique check (username ~ '^[a-z0-9_]{3,20}$'),
  is_admin      boolean not null default false,
  recovery_hash text,
  lang          text not null default 'th' check (lang in ('th','en')),
  created_at    timestamptz not null default now()
);

-- Create the profile from the username sent at sign-up.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, username)
  values (new.id, lower(new.raw_user_meta_data->>'username'));
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Admin check used by every security rule below.
create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select is_admin from public.profiles where id = auth.uid()), false)
$$;

-- ─────────────────────────────────────────────────────────────
-- Game data (edited by the admin, read by everyone)
-- ─────────────────────────────────────────────────────────────
create table if not exists public.characters (
  id          text primary key check (id ~ '^[A-Z0-9]{3,6}-[0-9]{3}$'),
  name_en     text not null,
  name_th     text,
  type        text not null,
  weak        text not null,
  hp          int  not null check (hp > 0 and hp % 10 = 0),
  status      text not null default 'draft' check (status in ('published','draft','hidden')),
  img         text,          -- Thai/default card image (path or URL)
  img_en      text,          -- English card image
  sort        int  not null default 0,
  updated_at  timestamptz not null default now()
);

create table if not exists public.moves (
  id          bigint generated always as identity primary key,
  char_id     text not null references public.characters(id) on delete cascade,
  idx         int  not null check (idx >= 0 and idx < 10),
  name_en     text not null,
  name_th     text,
  type        text not null,
  promo       boolean not null default false,
  img         text,
  img_en      text,
  unique (char_id, idx)
);

-- ─────────────────────────────────────────────────────────────
-- Player data (each player sees and edits only their own rows)
-- ─────────────────────────────────────────────────────────────
create table if not exists public.collection (
  user_id      uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  char_id      text not null references public.characters(id) on delete restrict,
  owned_moves  int[] not null default '{}',
  primary key (user_id, char_id)
);

create table if not exists public.move_sets (
  id        bigint generated always as identity primary key,
  user_id   uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  char_id   text not null references public.characters(id) on delete cascade,
  name      text not null check (char_length(name) between 1 and 30),
  moves     int[] not null check (cardinality(moves) = 4)
);

create table if not exists public.teams (
  id        bigint generated always as identity primary key,
  user_id   uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  name      text not null check (char_length(name) between 1 and 30),
  members   text[] not null check (cardinality(members) = 3)
);

create table if not exists public.matches (
  id         bigint generated always as identity primary key,
  user_id    uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  played_at  timestamptz not null default now(),
  mode       text not null,
  chars      text[] not null,
  result     text not null check (result in ('W','L')),
  score      text,
  moves_used text[] not null default '{}'
);
create index if not exists matches_user_time on public.matches (user_id, played_at desc);

-- Feedback: anyone may send (guests too); only the admin reads all of it.
create table if not exists public.feedback (
  id          bigint generated always as identity primary key,
  user_id     uuid default auth.uid() references public.profiles(id) on delete set null,
  message     text not null check (char_length(message) between 1 and 2000),
  attachment  text,
  meta        jsonb not null default '{}',
  status      text not null default 'new' check (status in ('new','received','fixed')),
  created_at  timestamptz not null default now()
);

-- ─────────────────────────────────────────────────────────────
-- Security rules (Row Level Security)
-- ─────────────────────────────────────────────────────────────
alter table public.profiles   enable row level security;
alter table public.characters enable row level security;
alter table public.moves      enable row level security;
alter table public.collection enable row level security;
alter table public.move_sets  enable row level security;
alter table public.teams      enable row level security;
alter table public.matches    enable row level security;
alter table public.feedback   enable row level security;

drop policy if exists "own profile read"   on public.profiles;
drop policy if exists "own profile lang"   on public.profiles;
create policy "own profile read" on public.profiles for select using (id = auth.uid() or public.is_admin());
-- players may change only their language; username / admin flag / recovery hash change through functions below
create policy "own profile lang" on public.profiles for update using (id = auth.uid()) with check (id = auth.uid());
revoke update on public.profiles from anon, authenticated;
grant update (lang) on public.profiles to authenticated;

drop policy if exists "chars read"  on public.characters;
drop policy if exists "chars admin" on public.characters;
create policy "chars read"  on public.characters for select using (status = 'published' or public.is_admin());
create policy "chars admin" on public.characters for all using (public.is_admin()) with check (public.is_admin());

drop policy if exists "moves read"  on public.moves;
drop policy if exists "moves admin" on public.moves;
create policy "moves read"  on public.moves for select using (
  public.is_admin() or exists (select 1 from public.characters c where c.id = char_id and c.status = 'published'));
create policy "moves admin" on public.moves for all using (public.is_admin()) with check (public.is_admin());

do $$ declare t text; begin
  foreach t in array array['collection','move_sets','teams','matches'] loop
    execute format('drop policy if exists "own rows" on public.%I', t);
    execute format('drop policy if exists "admin read" on public.%I', t);
    execute format('create policy "own rows" on public.%I for all using (user_id = auth.uid()) with check (user_id = auth.uid())', t);
    execute format('create policy "admin read" on public.%I for select using (public.is_admin())', t);
  end loop;
end $$;

drop policy if exists "feedback send"   on public.feedback;
drop policy if exists "feedback read"   on public.feedback;
drop policy if exists "feedback status" on public.feedback;
create policy "feedback send"   on public.feedback for insert with check (user_id is null or user_id = auth.uid());
create policy "feedback read"   on public.feedback for select using (user_id = auth.uid() or public.is_admin());
create policy "feedback status" on public.feedback for update using (public.is_admin()) with check (public.is_admin());

-- ─────────────────────────────────────────────────────────────
-- Functions the app calls
-- ─────────────────────────────────────────────────────────────

-- Save the hashed recovery code right after sign-up (only while none is set).
create or replace function public.set_recovery_code(code text)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  if char_length(code) < 12 then raise exception 'code too short'; end if;
  update public.profiles set recovery_hash = crypt(upper(code), gen_salt('bf'))
   where id = auth.uid() and recovery_hash is null;
end $$;

-- Forgot password: username + recovery code → new password. Returns true on success.
create or replace function public.reset_password_with_code(p_username text, p_code text, p_new_password text)
returns boolean language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid; h text;
begin
  if char_length(p_new_password) < 8 then raise exception 'password too short'; end if;
  select id, recovery_hash into uid, h from public.profiles where username = lower(p_username);
  if uid is null or h is null or crypt(upper(p_code), h) <> h then
    perform pg_sleep(1);  -- slow down guessing
    return false;
  end if;
  update auth.users set encrypted_password = crypt(p_new_password, gen_salt('bf')), updated_at = now() where id = uid;
  return true;
end $$;

-- Admin: give a player a temporary password. Returns it.
create or replace function public.admin_reset_password(p_username text)
returns text language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid; pw text := lower(substr(encode(gen_random_bytes(9),'base64'),1,10));
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  select id into uid from public.profiles where username = lower(p_username);
  if uid is null then raise exception 'no such user'; end if;
  pw := regexp_replace(pw, '[^a-z0-9]', 'x', 'g');
  update auth.users set encrypted_password = crypt(pw, gen_salt('bf')), updated_at = now() where id = uid;
  return pw;
end $$;

-- Admin: list of players with simple counts.
create or replace function public.admin_users()
returns table (username text, is_admin boolean, created_at timestamptz, owned bigint, matches bigint)
language sql stable security definer set search_path = public as $$
  select p.username, p.is_admin, p.created_at,
         (select count(*) from public.collection c where c.user_id = p.id),
         (select count(*) from public.matches m where m.user_id = p.id)
    from public.profiles p
   where public.is_admin()
   order by p.created_at desc
$$;

-- Is this username free? (used on the sign-up form)
create or replace function public.username_available(p_username text)
returns boolean language sql stable security definer set search_path = public as $$
  select not exists (select 1 from public.profiles where username = lower(p_username))
$$;

-- Player deletes their own account (PDPA: right to erasure).
create or replace function public.delete_my_account()
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  delete from auth.users where id = auth.uid();
end $$;

revoke all on function public.admin_reset_password(text), public.admin_users() from anon;
grant execute on function public.reset_password_with_code(text,text,text), public.username_available(text) to anon, authenticated;
grant execute on function public.set_recovery_code(text), public.delete_my_account(), public.admin_reset_password(text), public.admin_users() to authenticated;

-- ─────────────────────────────────────────────────────────────
-- Storage: card images uploaded by the admin, screenshots attached to feedback
-- ─────────────────────────────────────────────────────────────
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  values ('cards', 'cards', true, 1048576, array['image/png','image/jpeg','image/webp'])
  on conflict (id) do nothing;
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  values ('feedback', 'feedback', false, 2097152, array['image/png','image/jpeg','image/webp'])
  on conflict (id) do nothing;

drop policy if exists "cards admin write"   on storage.objects;
drop policy if exists "cards admin update"  on storage.objects;
drop policy if exists "cards admin delete"  on storage.objects;
drop policy if exists "feedback upload"     on storage.objects;
drop policy if exists "feedback admin read" on storage.objects;
create policy "cards admin write"   on storage.objects for insert with check (bucket_id = 'cards' and public.is_admin());
create policy "cards admin update"  on storage.objects for update using (bucket_id = 'cards' and public.is_admin());
create policy "cards admin delete"  on storage.objects for delete using (bucket_id = 'cards' and public.is_admin());
create policy "feedback upload"     on storage.objects for insert with check (bucket_id = 'feedback');
create policy "feedback admin read" on storage.objects for select using (bucket_id = 'feedback' and public.is_admin());

select 'KoroMate schema ready' as status;
