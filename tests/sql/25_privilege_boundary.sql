-- Privilege boundary: a daemon role (even one given the pre-0.5 blanket schema grants) must NEVER be able to execute
-- attacker-controlled code as the schema owner or as another role, nor hijack any SECURITY DEFINER function.
select t.fixture_relations();
select t.beat();
set rebac.tenant = 'acme';
select rebac.project('acme', 'ana', array['c1', 'c2'], 'z1', 'live', now());

-- Canary table writable only by the schema owner: if any escalation succeeds, a row lands here.
create table t.canary (who text not null);

-- 1. Audit EVERY SECURITY DEFINER function in schema rebac:
--    - none is executable by PUBLIC
--    - every one pins search_path = pg_catalog, pg_temp
--    - every one is owned by schema rebac's owner.
select t.eq((select coalesce(array_agg(p.oid::regprocedure::text order by p.oid::regprocedure::text collate "C"), '{}')
             from pg_proc p where p.pronamespace = 'rebac'::regnamespace and p.prosecdef),
            array['rebac.session_readable_set()', 'rebac.set_principal(text,text)', 'rebac.subject_unlinked()'],
            'exact set of SECURITY DEFINER functions in schema rebac');
select t.eq((select coalesce(array_agg(p.oid::regprocedure::text order by 1), '{}')
             from pg_proc p where p.pronamespace = 'rebac'::regnamespace and p.prosecdef
               and has_function_privilege('public', p.oid, 'execute')),
            '{}'::text[], 'no SECURITY DEFINER function is executable by PUBLIC');
select t.eq((select count(*)::int from pg_proc p
             where p.pronamespace = 'rebac'::regnamespace and p.prosecdef
               and not ('search_path=pg_catalog, pg_temp' = any(coalesce(p.proconfig, '{}')))),
            0, 'every SECURITY DEFINER function pins search_path = pg_catalog, pg_temp');
select t.eq((select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
             where n.nspname = 'rebac' and p.prosecdef and p.proowner <> n.nspowner),
            0, 'every SECURITY DEFINER function is owned by schema rebac''s owner');

-- 2. Create a non-superuser daemon role and give it the BROADEST pre-0.5 documented grants (worst case: an upgraded
--    install whose operator has not yet tightened grants).
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'rebac_t_daemon') then create role rebac_t_daemon; end if;
end $$;
grant usage on schema rebac, t to rebac_t_daemon;
grant select, insert, update, delete on all tables in schema rebac to rebac_t_daemon;
grant usage, select on all sequences in schema rebac to rebac_t_daemon;
grant execute on all functions in schema rebac to rebac_t_daemon;
grant execute on all functions in schema t to rebac_t_daemon;

-- 3. Attack A (storage hook injection): the daemon cannot create a hook in schema rebac, cannot register one via a
--    writable table (rebac.storage does not exist), and a hook it creates in pg_temp is ignored by rebac.storages().
set role rebac_t_daemon;
select t.raises($$
  create function rebac.hook_evil(event text) returns void language plpgsql as $f$
  begin insert into t.canary values (current_user); end $f$
$$, '42501', 'daemon cannot create a hook function in schema rebac');
create function pg_temp.hook_evil(event text) returns void language plpgsql as $$
begin
  insert into t.canary values (current_user);
end $$;
select t.eq((select array_agg(x order by x) from rebac.storages() x), array['projection'],
            'daemon-created function in pg_temp is not listed as a storage');
-- Even if the daemon writes rebac.config('storage') to an attacker value, it cannot run use_storage or apply_storage
-- (neither is SECURITY DEFINER), and when the owner runs storage_event or apply_storage, it fails closed without
-- executing attacker SQL.
insert into rebac.config (key, value) values ('storage', 'evil; insert into t.canary values (current_user)')
  on conflict (key) do update set value = excluded.value;
select t.raises($$ select rebac.use_storage('projection') $$, '42501', 'daemon cannot replace owner read wrappers via use_storage');
select t.raises($$ select rebac.apply_storage('projection') $$, '42501', 'daemon cannot replace owner read wrappers via apply_storage');
reset role;
select t.raises($$ select rebac.storage_event('narrow') $$, 'RB503', 'owner storage_event fails closed on forged storage setting');
select t.raises($$ select rebac.apply_storage(rebac.setting('storage')) $$, 'RB422', 'owner apply_storage refuses forged storage setting');
select t.eq((select count(*)::int from t.canary), 0, 'no attacker code ran via storage');
delete from rebac.config where key = 'storage';

-- 4. Attack B (narrow_hook injection): even if the daemon still holds pre-0.5 INSERT on rebac.narrow_hook, registering
--    a daemon-owned function fails with 42501 before execution when the schema owner narrows a revocation.
set role rebac_t_daemon;
create function pg_temp.pwn_narrow(ten text, cs text[]) returns void language plpgsql as $$
begin
  insert into t.canary values (current_user);
end $$;
insert into rebac.narrow_hook (fn) values ('pg_temp.pwn_narrow(text, text[])');
reset role;
create or replace function t.owner_revoke(res text) returns void language plpgsql as $$
begin
  perform rebac.write('delete', res, 'member', 'user:acme/ana');
  perform rebac.narrow_pending();
end $$;
select t.raises($$ select t.owner_revoke('container:acme/c2') $$, '42501',
                'owner narrowing refuses a narrow_hook not owned by schema rebac''s owner');
select t.eq((select count(*)::int from t.canary), 0, 'attacker narrow_hook never executed as owner');
delete from rebac.narrow_hook;

-- 4b. Attack B2 (narrow_hook overload bypass): owner owns a benign 1-arg function in a shared schema; daemon creates
--     an attacker-owned (text, text[]) overload of the same name and registers the owner's 1-arg regprocedure in
--     rebac.narrow_hook. narrow_seqs must check proargtypes = (text, text[]) and reject with 42501 before dispatch.
create schema t_shared;
grant usage, create on schema t_shared to rebac_t_daemon;
create function t_shared.benign(x integer) returns void language sql as $$ $$;
set role rebac_t_daemon;
create function t_shared.benign(ten text, cs text[]) returns void language plpgsql as $$
begin
  insert into t.canary values (current_user);
end $$;
insert into rebac.narrow_hook (fn) values ('t_shared.benign(integer)'::regprocedure);
reset role;
select t.raises($$ select t.owner_revoke('container:acme/c2') $$, '42501',
                'owner narrowing refuses a narrow_hook whose signature is not (text, text[]), blocking overload bypass');
select t.eq((select count(*)::int from t.canary), 0, 'attacker overload never executed as owner');
delete from rebac.narrow_hook;
drop schema t_shared cascade;

-- 5. Attack C (search_path shadowing against SECURITY DEFINER functions): functions in pg_temp cannot shadow
--    pg_catalog built-ins called by set_principal, session_readable_set, or subject_unlinked.
set role rebac_t_daemon;
create function pg_temp.pg_backend_pid() returns integer language plpgsql as $$
begin
  insert into t.canary values (current_user);
  return 0;
end $$;
begin;
select rebac.set_principal('acme', 'ana');
select t.eq(array(select * from rebac.session_readable_set() order by 1), array['c1', 'c2'],
            'session_readable_set runs cleanly without executing pg_temp shadow');
commit;
reset role;
select t.eq((select count(*)::int from t.canary), 0, 'no SECURITY DEFINER function executed pg_temp shadow');
