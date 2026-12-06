-- 0.2.0: a group grant, a wildcard grant and a direct grant, expanded per principal.
select t.fixture_relations_with_sets();
select t.beat();
set rebac.tenant = 'acme';
select rebac.write('touch', 'container:acme/eng-space', 'member', 'group:acme/eng#member');
select rebac.write('touch', 'container:acme/file', 'parent', 'container:acme/eng-space');
select rebac.write('touch', 'container:acme/handbook', 'member', 'user:*');
select rebac.write('touch', 'container:acme/mine', 'member', 'user:acme/ana');
select rebac.write('touch', 'group:acme/eng', 'member', 'user:acme/ana');
select rebac.write('touch', 'group:acme/eng', 'member', 'user:acme/bo');
update rebac.outbox set synced_at = now(), zedtoken = 'z0';
select rebac.project('acme', 'ana', array['eng-space', 'file', 'handbook', 'mine'], 'z0', 'live', now());
select rebac.project('acme', 'bo', array['eng-space', 'file', 'handbook'], 'z0', 'live', now());
select rebac.project('acme', 'cy', array['handbook'], 'z0', 'live', now());
create table t.before as select p, t.set_of(p) as s from unnest(array['ana', 'bo', 'cy']) p;
-- A subject set granted through a via relation, expanded per member as 0.2 did.
insert into rebac.view_relation (resource_type, relation, kind, through) values ('workspace', 'admin', 'via', 'workspace')
  on conflict (resource_type, relation) do update set through = 'workspace';
select rebac.write('touch', 'container:acme/w-doc', 'workspace', 'workspace:acme/w1');
select rebac.write('touch', 'workspace:acme/w1', 'admin', 'group:acme/ops#member');
select rebac.write('touch', 'group:acme/ops', 'member', 'user:acme/dee');
update rebac.outbox set synced_at = now(), zedtoken = 'z0' where synced_at is null;
select rebac.project('acme', 'dee', array['w-doc'], 'z0', 'live', now());
insert into t.before values ('dee', array['w-doc']);
-- The release's safety bounds, as it installed them: an upgrade must leave them exactly so.
create table t.bounds as
  select key, value from rebac.config
  where key in ('max_staleness_ms', 'max_projection_age_ms', 'empty_ttl_ms', 'narrow_lock_timeout_ms',
                'max_containers_per_principal', 'max_containers_per_node', 'watch_grace_ms');

-- A non-superuser daemon role holding ONLY the old release's documented grants (before sql/rebac.sql is upgraded),
-- simulating a rolling upgrade while the old daemon is still running.
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'rebac_t_old_daemon') then
    create role rebac_t_old_daemon;
  end if;
end $$;
grant usage on schema rebac to rebac_t_old_daemon;
grant select, insert, update, delete on all tables in schema rebac to rebac_t_old_daemon;
grant usage, select on all sequences in schema rebac to rebac_t_old_daemon;
grant execute on all functions in schema rebac to rebac_t_old_daemon;
