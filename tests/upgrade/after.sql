-- Re-run twice: the same reads, before any refresh.
select t.beat();
set rebac.tenant = 'acme';
select t.eq(rebac.setting('node_grants'), 'on', 'node grants are on after the upgrade');
-- An upgrade never changes a safety bound an install has, its old defaults included: only an operator does.
select t.eq((select array_agg(key || '=' || value order by key) from t.bounds
             where key in ('max_staleness_ms', 'max_projection_age_ms')),
            array['max_projection_age_ms=3600000', 'max_staleness_ms=5000'], 'the release installed its defaults');
select t.eq(rebac.setting(b.key), b.value, 'the upgrade leaves ' || b.key || ' as it was') from t.bounds b;
select t.eq(t.set_of(b.p), b.s, 'the same set after the upgrade: ' || b.p) from t.before b;
select t.ok((select last_at < now() - interval '1 day' from rebac.sweep_claim) is not false,
            'the upgrade forces a sweep, so every principal is re-projected with its memberships');
-- Revocations are in force at commit on 0.2's rows.
select rebac.write('delete', 'group:acme/eng', 'member', 'user:acme/ana');
select t.eq(t.set_of('ana'), array['handbook', 'mine'], 'a membership removed narrows 0.2''s rows at commit');
select rebac.write('delete', 'container:acme/handbook', 'member', 'user:*');
select t.eq(t.set_of('cy'), '{}'::text[], 'a wildcard removed narrows 0.2''s rows at commit');
select rebac.write('delete', 'container:acme/file', 'parent', 'container:acme/eng-space');
select t.eq(t.set_of('bo'), array['eng-space'], 'an arrow removed narrows 0.2''s rows at commit');
select rebac.write('delete', 'container:acme/eng-space', 'member', 'group:acme/eng#member');
select t.eq(t.set_of('bo'), '{}'::text[], 'a set grant removed narrows 0.2''s rows at commit');
-- A 0.2 daemon's six-argument project still resolves.
update rebac.outbox set synced_at = now(), zedtoken = 'z1' where synced_at is null;
select rebac.project('acme', 'cy', array['x'], 'z1', 'live', now());
select t.eq(t.set_of('cy'), array['x'], 'project with 0.2''s arguments');
-- 0.2 did not mirror a via grant to a set (nor a wildcard grant): an upgrade from it asks rebacd to re-read every
-- tenant's relationships once; 0.3 mirrored both, so an upgrade from it does not. Removing the grant itself narrows
-- every holder of what it reaches without the mirror.
select :'from' like '0.2.%' as from_0_2 \gset
select t.eq(exists (select 1 from rebac.config where key = 'remirror_pending'), :'from_0_2'::boolean,
            'the upgrade asks rebacd to re-mirror exactly when the release did not mirror');
begin;
select rebac.write('delete', 'workspace:acme/w1', 'admin', 'group:acme/ops#member');
select rebac.narrow_pending();   -- what the commit would do, so the next check can roll it back
select t.eq(t.set_of('dee'), '{}'::text[], 'a via grant to a set removed narrows 0.2''s rows at commit');
rollback;
-- Once re-mirrored (the row rebacd's re-read writes), leaving the set narrows 0.2's rows at commit too.
insert into rebac.set_grant values ('acme', 'workspace:w1', 'admin', 'group:ops#member') on conflict do nothing;
select rebac.write('delete', 'group:acme/ops', 'member', 'user:acme/dee');
select t.eq(t.set_of('dee'), '{}'::text[], 'leaving a set granted through a via relation narrows 0.2''s rows at commit');

-- Rolling-upgrade simulation: the old daemon keeps running with ONLY the old release's grants (no new GRANTs have been
-- re-run yet). Its fail-closed transitions must succeed, never roll back and leave reads open, and its watch_alive
-- calls must not create a lease that loosens Watch grace.
set role rebac_t_old_daemon;
select rebac.heartbeat('*');
select rebac.invalidate_closure('rolling_upgrade_schema_change');
reset role;
select t.eq((select state from rebac.closure_state), 'invalid',
            'old daemon with old grants can invalidate closure during rolling upgrade');
select t.raises($$ select t.set_of('cy') $$, 'RB503',
                'invalidated closure fails reads closed during rolling upgrade');

set role rebac_t_old_daemon;
select rebac.accept_closure();
select rebac.watch_restarted('z_gap');
reset role;
select t.ok((select gap_at is not null from rebac.watch_state where scope = 'watch_applied'),
            'old daemon with old grants can record a Watch gap during rolling upgrade');
select t.raises($$ select t.set_of('cy') $$, 'RB503',
                'Watch gap recorded by old daemon fails pre-gap reads closed');

-- Strict Watch grace under an old daemon: watch_alive() and watch_alive(at) must NOT set a lease.
update rebac.closure_state set changed_at = '-infinity';
update rebac.watch_state set gap_at = null where scope = 'watch_applied';
select rebac.watch_required(true);
select rebac.project('acme', 'cy', array['x'], 'z2', 'live', now() - interval '10 seconds');
set role rebac_t_old_daemon;
select rebac.watch_alive();
reset role;
select t.ok((select current_until is null from rebac.watch_state where scope = 'watch_applied'),
            'old daemon watch_alive() sets no lease');
set role rebac_t_old_daemon;
select rebac.watch_alive(now());
reset role;
select t.ok((select current_until is null from rebac.watch_state where scope = 'watch_applied'),
            'old daemon watch_alive(at) sets no lease');
update rebac.watch_state set current_at = now() - interval '6 seconds' where scope = 'watch_applied';
select t.raises($$ select t.set_of('cy') $$, 'RB503',
                'without a lease, old daemon Watch grace stays strictly at watch_grace_ms');

-- And from 0.3 onward (0.2 predated rebac.node_member, whose upgrade notes require re-running grants), a writer
-- holding only the old release's grants can still narrow revocations at commit without re-running grants first.
\if :from_0_2
\else
set role rebac_t_old_daemon;
select rebac.write('delete', 'container:acme/x', 'member', 'user:acme/cy');
select rebac.narrow_pending();
reset role;
update rebac.watch_state set watch_required = false where scope = 'watch_applied';
select t.eq(t.set_of('cy'), '{}'::text[], 'revocation under old grants narrows cleanly at commit');
\endif
