-- Run only against a disposable local Supabase database after applying migrations.
begin;

create function pg_temp.expect(actual anyelement, expected anyelement, what text) returns void language plpgsql as $$
begin
  if actual is distinct from expected then raise exception '%: expected %, got %', what, expected, actual; end if;
end;
$$;

create function pg_temp.tell(p_request text, p_version bigint, p_access boolean, p_object text, p_email text, p_role text default null)
returns text language sql as $$
  select public.apply_console_access(p_request, p_version, p_access, 'tenant', p_object, p_email, 'Console Name', p_role);
$$;

-- What Supabase does when somebody signs in with Microsoft: the user, then the identity, then the sign-in time.
create function pg_temp.microsoft(p_id uuid, p_email text, p_object text default null) returns void language plpgsql as $$
begin
  insert into auth.users (id, email, raw_app_meta_data, raw_user_meta_data)
  values (p_id, p_email, '{"provider":"azure","providers":["azure"]}', '{}') on conflict (id) do nothing;
  insert into auth.identities (provider_id, provider, user_id, identity_data)
  values ('sub-' || p_id, 'azure', p_id, jsonb_build_object('email', p_email, 'custom_claims', jsonb_strip_nulls(jsonb_build_object('oid', p_object))))
  on conflict do nothing;
  update auth.users set last_sign_in_at = now() where id = p_id;
end;
$$;

create function pg_temp.person(p_id uuid) returns text language sql as $$
  select is_active || ' ' || user_type from public.profiles where id = p_id;
$$;

do $$
declare
  waiting  uuid := '00000000-0000-4000-8000-000000000201';
  password uuid := '00000000-0000-4000-8000-000000000202';
  existing uuid := '00000000-0000-4000-8000-000000000203';
  admin    uuid := '00000000-0000-4000-8000-000000000204';
  stranger uuid := '00000000-0000-4000-8000-000000000205';
begin
  -- A role that arrives first waits, and is given at the first Microsoft sign-in.
  perform pg_temp.expect(pg_temp.tell('r1', 10, true, 'o-1', 'Waiting@example.test', 'instructor'), 'waiting', 'role before sign-in');
  perform pg_temp.microsoft(waiting, 'waiting@example.test');
  perform pg_temp.expect(pg_temp.person(waiting), 'true instructor', 'role after sign-in');

  -- Copied and late messages change nothing.
  perform pg_temp.expect(pg_temp.tell('r1', 99, false, 'o-1', 'waiting@example.test'), 'repeated', 'same request');
  perform pg_temp.expect(pg_temp.tell('r2', 9, false, 'o-1', 'waiting@example.test'), 'stale', 'older version');
  perform pg_temp.expect(pg_temp.person(waiting), 'true instructor', 'after repeated and stale');

  -- The person stays known when the console sends another email.
  perform pg_temp.expect(pg_temp.tell('r3', 11, true, 'o-1', 'renamed@example.test', 'leadership'), 'applied', 'role change');
  perform pg_temp.expect(pg_temp.person(waiting), 'true leadership', 'changed role');
  perform pg_temp.expect(pg_temp.tell('r4', 12, false, 'o-1', 'renamed@example.test'), 'applied', 'removal');
  perform pg_temp.expect(pg_temp.person(waiting), 'false user', 'after removal');
  perform pg_temp.microsoft(waiting, 'waiting@example.test');
  perform pg_temp.expect(pg_temp.person(waiting), 'false user', 'signing in again does not give access back');

  -- An unlinked person who comes back with another Microsoft account.
  perform pg_temp.expect(pg_temp.tell('r5', 13, true, 'o-1b', 'waiting@example.test', 'instructor'), 'applied', 'new Microsoft account');
  perform pg_temp.expect(pg_temp.person(waiting), 'true instructor', 'role on the new account');
  perform pg_temp.expect(pg_temp.tell('r6', 14, false, 'o-1', 'waiting@example.test'), 'applied', 'late removal of the old account');
  perform pg_temp.expect(pg_temp.person(waiting), 'true instructor', 'old account no longer counts');

  -- Somebody who registers a colleague's email with a password gets nothing.
  perform pg_temp.tell('r7', 10, true, 'o-2', 'boss@example.test', 'admin');
  insert into auth.users (id, email, raw_app_meta_data) values (password, 'boss@example.test', '{"provider":"email","providers":["email"]}');
  update auth.users set last_sign_in_at = now() where id = password;
  perform pg_temp.expect(pg_temp.person(password), 'false user', 'password account');
  perform pg_temp.expect(public.has_app_access(password), false, 'password account access');

  -- When Microsoft's object ID is known, a matching email is not enough.
  perform pg_temp.tell('r8', 10, true, 'o-3', 'reused@example.test', 'admin');
  perform pg_temp.microsoft(stranger, 'reused@example.test', 'o-other');
  perform pg_temp.expect(pg_temp.person(stranger), 'true user', 'reused email');

  -- People the console never mentioned keep working until the switch is on.
  perform pg_temp.microsoft(existing, 'existing@example.test');
  insert into auth.users (id, email) values (admin, 'emergency@example.test');
  update public.profiles set user_type = 'admin' where id = admin;
  perform pg_temp.expect(public.has_app_access(existing), true, 'existing person');
  update public.console_access_settings set required = true, emergency_profiles = array[admin];
  perform pg_temp.expect(public.has_app_access(existing), false, 'existing person after the switch');
  perform pg_temp.expect(public.has_app_access(waiting), true, 'console person after the switch');
  perform pg_temp.expect(public.has_app_access(admin), true, 'emergency administrator');
  update public.console_access_settings set required = false, emergency_profiles = '{}';

  -- Removing somebody who only has a password account here.
  perform pg_temp.expect(pg_temp.tell('r9', 10, false, 'o-9', 'emergency@example.test'), 'applied', 'removal by email');
  perform pg_temp.expect(pg_temp.person(admin), 'false user', 'removed by email');
  update public.profiles set is_active = true, user_type = 'admin' where id = admin;
end;
$$;

-- What a signed-in browser can do.
set local role authenticated;
do $$
declare
  blocked uuid := '00000000-0000-4000-8000-000000000202';
  admin   uuid := '00000000-0000-4000-8000-000000000204';
  staff   uuid := '00000000-0000-4000-8000-000000000201';
begin
  perform set_config('request.jwt.claim.sub', blocked::text, true);
  begin
    perform public.check_app_access();
    raise exception 'a blocked person passed the check';
  exception when sqlstate 'PT403' then null;
  end;
  if exists (select 1 from public.profiles) then raise exception 'a blocked person can read profiles'; end if;
  if exists (select 1 from public.courses) then raise exception 'a blocked person can read courses'; end if;
  update public.profiles set is_active = true where id = blocked;
  if found then raise exception 'a blocked person changed their own access'; end if;

  perform set_config('request.jwt.claim.sub', staff::text, true);
  perform public.check_app_access();
  if exists (select 1 from public.console_access) then raise exception 'staff can read the console list'; end if;
  begin
    perform public.apply_console_access('x', 1, true, 't', 'o', 'e', 'n', 'admin');
    raise exception 'a browser can give access';
  exception when insufficient_privilege then null;
  end;

  perform set_config('request.jwt.claim.sub', admin::text, true);
  begin
    update public.profiles set user_type = 'admin' where id = staff;
    raise exception 'an administrator changed a role the console decides';
  exception when raise_exception then
    if sqlerrm not like 'Roles and access are managed%' then raise; end if;
  end;
  update public.profiles set user_type = 'leadership' where id = '00000000-0000-4000-8000-000000000205';
  if not found then raise exception 'an administrator cannot change a role the console does not decide'; end if;
end;
$$;

rollback;
