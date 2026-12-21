-- WAC-170: the Warwick Academy console decides who may use this app and with which role.
-- Run AFTER 20261128d_pd_outbox_reopen_fix.sql, once.
--
-- SETUP (once, by Mark; never paste the value into chat or Git):
--   1. Run this file. Nobody loses access: people the console has not mentioned keep their role.
--   2. Netlify > Environment variables: CONSOLE_ACCESS_SECRET = a long random value (at least 32 characters).
--      The console's server gets the same value as ConnectedApps__ProfessionalDevelopment__Secret.
--   3. Publish the site, give one person access in the console (App access) and check it here.
--   4. When everyone who needs the app has access in the console, close it to all others with the update below.
--      To undo that: update public.console_access_settings set required = false;
--
-- * The console calls /api/console/access, which calls apply_console_access() below.
-- * A role can arrive before the person has ever signed in. It waits in console_access until they sign in with Microsoft.
-- * People the console has never mentioned keep working as before, until console_access_settings.required is switched on:
--       update public.console_access_settings
--          set required = true, emergency_profiles = array['<profile id of the emergency administrator>'::uuid];
-- * A person without access is stopped in the database: before every API call, and by a policy on every table and on files.

-- ---------------------------------------------------------------------
-- Tables (written only by the server; administrators may read them)
-- ---------------------------------------------------------------------
create table public.console_access (
  tenant_id   text not null,
  object_id   text not null,
  email       text not null,
  full_name   text,
  has_access  boolean not null,
  role        text check (role in ('user', 'instructor', 'leadership', 'admin')),
  version     bigint not null,
  profile_id  uuid unique references public.profiles(id) on delete set null,
  updated_at  timestamptz not null default now(),
  primary key (tenant_id, object_id),
  check (not has_access or role is not null)
);
create index console_access_email_idx on public.console_access (lower(email));

-- One-use request numbers, so a copied request cannot be sent again.
create table public.console_access_requests (
  id          text primary key,
  received_at timestamptz not null default now()
);

create table public.console_access_settings (
  id                 boolean primary key default true check (id),
  required           boolean not null default false,
  emergency_profiles uuid[] not null default '{}'
);
insert into public.console_access_settings default values;

alter table public.console_access enable row level security;
alter table public.console_access_requests enable row level security;
alter table public.console_access_settings enable row level security;
revoke all on public.console_access, public.console_access_requests, public.console_access_settings from anon, authenticated;
grant select on public.console_access, public.console_access_settings to authenticated;
create policy "console access admin read" on public.console_access for select using (public.is_admin());
create policy "console settings admin read" on public.console_access_settings for select using (public.is_admin());

-- ---------------------------------------------------------------------
-- May this person use the app?
-- ---------------------------------------------------------------------
create or replace function public.has_app_access(p_user uuid default auth.uid())
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((
    select p.is_active
           and (not s.required
                or p.id = any (s.emergency_profiles)
                or exists (select 1 from public.console_access c where c.profile_id = p.id and c.has_access))
      from public.profiles p
     cross join public.console_access_settings s
     where p.id = p_user
  ), false);
$$;
revoke all on function public.has_app_access(uuid) from public, anon;
grant execute on function public.has_app_access(uuid) to authenticated, service_role;

-- PostgREST runs this before every table and function call.
create or replace function public.check_app_access()
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if auth.uid() is not null and not public.has_app_access(auth.uid()) then
    raise sqlstate 'PT403' using message = 'app_access_denied';
  end if;
end;
$$;
grant execute on function public.check_app_access() to anon, authenticated, service_role;
alter role authenticator set pgrst.db_pre_request = 'public.check_app_access';
notify pgrst, 'reload config';

-- Files and live updates do not go through PostgREST, so the same rule is on the tables too.
do $$
declare
  t record;
begin
  for t in
    select n.nspname, c.relname
      from pg_class c
      join pg_namespace n on n.oid = c.relnamespace
     where c.relkind in ('r', 'p')
       and c.relrowsecurity
       and (n.nspname = 'public' or (n.nspname = 'storage' and c.relname = 'objects'))
  loop
    execute format(
      'create policy "app access required" on %I.%I as restrictive for all to authenticated '
      'using ((select public.has_app_access())) with check ((select public.has_app_access()))',
      t.nspname, t.relname);
  end loop;
end;
$$;

-- ---------------------------------------------------------------------
-- Giving a waiting role to the person it belongs to
-- ---------------------------------------------------------------------
-- Only a Microsoft identity counts. An email and password account could have been made by anyone.
create or replace function public.bind_console_access(p_user uuid)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_oid   text;
  v_names text[];
  r       public.console_access%rowtype;
begin
  select coalesce(i.identity_data -> 'custom_claims' ->> 'oid', i.identity_data ->> 'oid'),
         array_remove(array[lower(i.identity_data ->> 'email'), lower(i.identity_data ->> 'preferred_username')], null)
    into v_oid, v_names
    from auth.identities i
   where i.user_id = p_user and i.provider = 'azure'
   order by i.last_sign_in_at desc nulls last
   limit 1;
  if not found then return false; end if;

  -- The object ID never changes. Supabase does not always pass it on, so the email is used until the person is known.
  select c.* into r
    from public.console_access c
   where c.profile_id = p_user
      or c.object_id = v_oid
      or (v_oid is null and c.profile_id is null and lower(c.email) = any (v_names))
   order by (c.object_id = v_oid) desc nulls last, c.has_access desc, (c.profile_id = p_user) desc nulls last, c.version desc
   limit 1;
  if not found then return false; end if;

  update public.console_access set profile_id = null
   where profile_id = p_user and (tenant_id, object_id) <> (r.tenant_id, r.object_id);
  update public.console_access set profile_id = p_user
   where tenant_id = r.tenant_id and object_id = r.object_id and profile_id is distinct from p_user;

  update public.profiles
     set is_active  = r.has_access,
         user_type  = case when r.has_access then r.role else 'user' end
   where id = p_user;
  return true;
end;
$$;
revoke all on function public.bind_console_access(uuid) from public, anon, authenticated;

create or replace function public.on_auth_user_signed_in()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform public.bind_console_access(new.id);
  return new;
end;
$$;
revoke all on function public.on_auth_user_signed_in() from public, anon, authenticated;
drop trigger if exists on_auth_user_signed_in on auth.users;
create trigger on_auth_user_signed_in
  after update of raw_app_meta_data, last_sign_in_at on auth.users
  for each row execute function public.on_auth_user_signed_in();

-- ---------------------------------------------------------------------
-- One message from the console. Everything happens or nothing does.
-- ---------------------------------------------------------------------
create or replace function public.apply_console_access(
  p_request_id text,
  p_version    bigint,
  p_has_access boolean,
  p_tenant_id  text,
  p_object_id  text,
  p_email      text,
  p_name       text,
  p_role       text
)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid;
begin
  delete from public.console_access_requests where received_at < now() - interval '1 day';
  insert into public.console_access_requests (id) values (p_request_id) on conflict do nothing;
  if not found then return 'repeated'; end if;

  insert into public.console_access as c
    (tenant_id, object_id, email, full_name, has_access, role, version)
  values
    (lower(p_tenant_id), lower(p_object_id), lower(trim(p_email)), nullif(trim(p_name), ''), p_has_access,
     p_role, p_version)
  on conflict (tenant_id, object_id) do update
    set email = excluded.email, full_name = excluded.full_name, has_access = excluded.has_access, role = excluded.role,
        version = excluded.version, updated_at = now()
    where c.version <= excluded.version;
  if not found then return 'stale'; end if;

  select c.profile_id into v_user
    from public.console_access c
   where c.tenant_id = lower(p_tenant_id) and c.object_id = lower(p_object_id);

  if v_user is null and p_has_access then
    select i.user_id into v_user
      from auth.identities i
     where i.provider = 'azure'
       and (lower(coalesce(i.identity_data -> 'custom_claims' ->> 'oid', i.identity_data ->> 'oid')) = lower(p_object_id)
            or lower(trim(p_email)) in (lower(i.identity_data ->> 'email'), lower(i.identity_data ->> 'preferred_username')))
     order by (lower(coalesce(i.identity_data -> 'custom_claims' ->> 'oid', i.identity_data ->> 'oid')) = lower(p_object_id)) desc nulls last
     limit 1;
  end if;

  if v_user is not null then
    if not public.bind_console_access(v_user) then
      -- Known here, but the Microsoft identity is gone. A removal must still work.
      update public.profiles set is_active = false, user_type = 'user' where id = v_user and not p_has_access;
    end if;
    return 'applied';
  end if;

  if not p_has_access then
    -- Never matched to a person here. Stop any account with this email, unless it now belongs to somebody else.
    update public.profiles p
       set is_active = false, user_type = 'user'
     where lower(p.email) = lower(trim(p_email))
       and not exists (select 1 from public.console_access c where c.profile_id = p.id);
    return 'applied';
  end if;
  return 'waiting';
end;
$$;
revoke all on function public.apply_console_access(text, bigint, boolean, text, text, text, text, text) from public, anon, authenticated;
grant execute on function public.apply_console_access(text, bigint, boolean, text, text, text, text, text) to service_role;

-- ---------------------------------------------------------------------
-- New accounts: an email and password account made by the person has no access
-- ---------------------------------------------------------------------
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.profiles (id, name, email, user_type, is_active)
  values (
    new.id,
    coalesce(new.raw_user_meta_data->>'name', new.raw_user_meta_data->>'full_name', new.email),
    new.email,
    'user',
    -- The add user and import pages switch a new person on.
    coalesce(new.raw_app_meta_data->>'provider', 'azure') = 'azure'
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

-- ---------------------------------------------------------------------
-- Nobody changes these in the browser once the console decides them
-- ---------------------------------------------------------------------
create or replace function public.profiles_console_managed()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then return new; end if;
  if (new.user_type is distinct from old.user_type or new.is_active is distinct from old.is_active)
     and (exists (select 1 from public.console_access c where c.profile_id = old.id)
          or (select s.required from public.console_access_settings s))
  then
    raise exception 'Roles and access are managed in the Warwick Academy console';
  end if;
  return new;
end;
$$;
revoke all on function public.profiles_console_managed() from public, anon, authenticated;
create trigger trg_profiles_console_managed
  before update on public.profiles
  for each row execute function public.profiles_console_managed();

notify pgrst, 'reload schema';
