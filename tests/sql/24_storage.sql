-- Storages: the projection is this file's own, and serves every read until another storage is installed and chosen.
-- A storage this file does not ship is a file of its own, installed by the schema's owner, identified by its hook
-- function rebac.hook_<name>(text); here a toy one, `echo`, whose reads are the projection's plus one container (gated
-- on rebac.checked), and whose hook records every event it is told of.
select t.fixture_relations();
select t.beat();
set rebac.tenant = 'acme';
select rebac.project('acme', 'ana', array['c1', 'c2'], 'z1', 'live', now());
create or replace function t.message_of(stmt text) returns text language plpgsql as $$
begin
  execute stmt;
  return null;
exception when others then
  return sqlerrm;
end $$;

-- 1. Only the projection is installed, and choosing anything else is refused in a sentence that names what is.
select t.eq((select array_agg(x order by x) from rebac.storages() x), array['projection'], 'the projection alone');
select t.raises($$ select rebac.use_storage('echo') $$, 'RB422', 'a storage that is not installed is refused');
select t.eq(t.message_of($$ select rebac.use_storage('echo') $$),
            'rebac: no storage named "echo" is installed (installed: projection)', 'and says so, naming what is');
select t.eq(t.set_of('ana'), array['c1', 'c2'], 'reads are the projection''s');

-- 2. Installed via its owner-owned hook, but its read bodies not created: still refused, naming what is missing.
create table t.events (n serial primary key, event text not null);
create table t.refused (event text primary key);
create or replace function rebac.hook_echo(event text) returns void language plpgsql as $$
begin
  if exists (select 1 from t.refused r where r.event = hook_echo.event) then
    raise exception 'echo refuses %', event;
  end if;
  insert into t.events (event) values (event);
end $$;
select t.raises($$ select rebac.use_storage('echo') $$, 'RB422', 'a storage missing its bodies is refused');
select t.ok(t.message_of($$ select rebac.use_storage('echo') $$) like
            'rebac: storage "echo" is installed but its SQL is not all there (missing rebac.breadth_echo(text), %',
            'and names the bodies it lacks');
select t.eq(t.set_of('ana'), array['c1', 'c2'], 'reads did not move');

-- 3. With its bodies (enforcing rebac.checked), it serves once its hook agrees, and the choice is recorded.
create function rebac.readable_set_echo(p text) returns setof text language sql stable as
  $$ select * from rebac.readable_set_projection(p) union all select 'echoed' where (select rebac.checked(p)) $$;
create function rebac.readable_set_echo(p text, within text[]) returns setof text language sql stable as
  $$ select * from rebac.readable_set_projection(p, within) $$;
create function rebac.readable_by_echo(p text, c text) returns boolean language sql stable as
  $$ select rebac.readable_by_projection(p, c) $$;
create function rebac.breadth_echo(p text) returns integer language sql stable as
  $$ select rebac.breadth_projection(p) $$;
create function rebac.version_echo(p text) returns bigint language sql stable as
  $$ select rebac.version_projection(p) $$;
create function rebac.fence_echo(p text) returns table (keys text[], probe text, runs boolean) language sql stable as
  $$ select * from rebac.fence_projection(p) $$;
insert into t.refused values ('serve');
select t.raises($$ select rebac.use_storage('echo') $$, 'P0001', 'its hook may refuse to serve');
select t.eq(t.set_of('ana'), array['c1', 'c2'], 'and reads stay where they were');
delete from t.refused;
select rebac.use_storage('echo');
select t.eq((select array_agg(event order by n) from t.events), array['serve'], 'asked before the switch');
select t.eq(t.set_of('ana'), array['c1', 'c2', 'echoed'], 'reads are its own');
select t.eq(rebac.setting('storage'), 'echo', 'and the choice is recorded');
delete from t.events;

-- 3b. A storage enforces rebac.checked: unknown, retired, missing tenant, and closed states all fail closed.
select t.raises($$ select * from rebac.readable_set('nobody') $$, 'RB404', 'unknown principal is RB404 under echo');
select rebac.retire('acme', 'retired_one');
select t.eq(t.set_of('retired_one'), '{}'::text[], 'a retired principal reads nothing under echo, never echoed');
select rebac.invalidate_closure('echo_check');
select t.raises($$ select * from rebac.readable_set('ana') $$, 'RB503', 'invalid closure fails closed under echo');
select rebac.accept_closure();
update rebac.closure_state set changed_at = '-infinity';
delete from t.events;

-- 4. A revocation's commit tells it, and a hook that refuses fails the commit: the revocation is not lost to it.
begin;
select rebac.write('delete', 'container:acme/c2', 'member', 'user:acme/ana');
commit;
select t.eq((select array_agg(event order by n) from t.events), array['narrow'], 'a revocation is told at commit');
select t.eq(t.set_of('ana'), array['c1', 'echoed'], 'and is in force');
insert into t.refused values ('narrow');
-- The commit's narrowing, run in the statement, so that its failure is the statement's.
create or replace function t.revoke_now(resource text) returns void language plpgsql as $$
begin
  perform rebac.write('delete', resource, 'member', 'user:acme/ana');
  perform rebac.narrow_pending();
end $$;
select t.raises($$ select t.revoke_now('container:acme/c1') $$, 'P0001', 'a hook that refuses fails the revocation');
select t.eq(t.set_of('ana'), array['c1', 'echoed'], 'so the revocation did not happen');
select t.eq((select count(*)::int from rebac.outbox where resource = 'container:acme/c1'), 0, 'nor reached the outbox');
delete from t.refused;
delete from t.events;

-- 5. What can leave a storage behind is told to it.
select rebac.invalidate_closure('test');
select rebac.accept_closure();
select rebac.watch_restarted('z2');
select rebac.watch_opening();
select t.eq((select array_agg(event order by n) from t.events), array['closure_changed', 'watch_gap', 'watch_opening'],
            'a closure change, a Watch gap and a stream opening');
delete from t.events;
select rebac.project('acme', 'ana', array['c1'], 'z3', 'live', now());   -- both fail ana's set closed until re-projected

-- 6. Re-running this file (an upgrade) tells it first, keeps it installed, and keeps reads on it.
\i :root/sql/rebac.sql
select t.eq((select event from t.events order by n limit 1), 'reinstall', 'told before anything is replaced');
select t.eq((select array_agg(x order by x) from rebac.storages() x), array['echo', 'projection'], 'still installed');
select t.eq(t.set_of('ana'), array['c1', 'echoed'], 'and still serving');

-- 7. An upgrade that adds a read body the storage's own file has not created yet: re-running this file completes, and
--    that read fails until the storage's file runs; it never falls back to the projection.
drop function rebac.version_echo(text);
\i :root/sql/rebac.sql
select t.raises($$ select rebac.version('ana') $$, '42883', 'the read the storage lacks fails');
select t.eq(t.set_of('ana'), array['c1', 'echoed'], 'and the rest still serve');
create function rebac.version_echo(p text) returns bigint language sql stable as
  $$ select rebac.version_projection(p) $$;
select t.ok(rebac.version('ana') is not null, 'it serves once the storage creates it');

-- 8. A serving storage whose hook is gone fails closed: a revocation cannot commit past a storage it cannot tell.
drop function rebac.hook_echo(text);
select t.raises($$ select t.revoke_now('container:acme/c1') $$, 'RB503', 'a serving storage whose hook is gone fails the revocation');
select t.eq(t.set_of('ana'), array['c1', 'echoed'], 'and nothing was revoked past it');

-- 9. Switching back to the projection is always allowed, and once projection serves, dropping a storage's hook
--    cleanly uninstalls it.
select rebac.use_storage('projection');
select t.eq(t.set_of('ana'), array['c1'], 'the projection serves again, kept all along');
select t.eq((select array_agg(x order by x) from rebac.storages() x), array['projection'], 'echo is gone once its hook is dropped');
select t.revoke_now('container:acme/c1');
select t.eq(t.set_of('ana'), '{}'::text[], 'and revocations commit cleanly under the projection');
