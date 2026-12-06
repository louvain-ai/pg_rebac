-- The daemon waits for change instead of polling, and keeps Postgres quiet while nothing changes:
--   * NOTIFY wakes it: rebac_outbox (a write to relay), rebac_refresh (work queued), rebac_sweep (a sweep forced) and
--     rebac_closure (the closure invalidated). Its own claims, completions and failures notify nobody.
--   * Its timers come from SQL: rebac.refresh_due_ms and rebac.sweep_due_ms say when work is next claimable.
--   * Liveness and Watch currency are leases renewed every third of max_staleness_ms, and Watch's lease is ended the
--     moment the stream stops being current.
--   * A refresh whose lookup is unchanged writes no projection row and keeps the version (rebac.confirm).
create extension if not exists dblink;
select t.fixture_relations_with_sets();
select t.beat();
set rebac.tenant = 'acme';

-- A second session listens, as the daemon does; each check reads what it was sent since the last one.
select dblink_connect('daemon', t.conn());
select dblink_exec('daemon', 'listen rebac_outbox; listen rebac_refresh; listen rebac_sweep; listen rebac_closure');
create function t.heard() returns text[]
language sql as $$
  select coalesce(array_agg(distinct notify_name order by notify_name), '{}') from dblink_get_notify('daemon')
$$;
select t.heard();

-- What wakes the daemon.
select rebac.write('touch', 'container:acme/c1', 'member', 'user:acme/ana');
select t.eq(t.heard(), array['rebac_outbox'], 'a relationship write wakes the relay');
select rebac.enqueue_refresh('acme', 'ana', 1::smallint, 'z1');
select t.eq(t.heard(), array['rebac_refresh'], 'a queued refresh wakes the workers');
select rebac.enqueue_refresh('acme', 'ana', 0::smallint, 'z2');
select t.eq(t.heard(), array['rebac_refresh'], 'and so does one queued again');
insert into rebac.refresh_resource (tenant, resource) values ('acme', 'container:acme/c1');
select t.eq(t.heard(), array['rebac_refresh'], 'a resource to look up wakes them too');
select rebac.watch_restarted('z3');
select t.eq(t.heard(), array['rebac_refresh', 'rebac_sweep'], 'a Watch gap forces the sweep, and wakes the leader for it');
select rebac.invalidate_closure('test');
select t.eq(t.heard(), array['rebac_closure'], 'an invalidated closure wakes the leader''s re-check');
select rebac.accept_closure();
select t.heard();

-- What does not: the daemon's own bookkeeping, or it would wake itself for ever.
select count(*) from rebac.claim_refresh(10, 60000);
select rebac.fail_refresh('acme', 'ana', 'spicedb unavailable');
select count(*) from rebac.claim_refresh_resource(10, 60000);
select rebac.fail_refresh_resource('acme', 'container:acme/c1');
select t.eq(t.heard(), '{}'::text[], 'claims and failures notify nobody');

-- When work is next claimable, for the workers' timer.
delete from rebac.refresh;
delete from rebac.refresh_resource;
select t.eq(rebac.refresh_due_ms(), null::bigint, 'nothing queued: no timer, only NOTIFY');
insert into rebac.refresh (tenant, principal, due_at) values ('acme', 'ana', now() + interval '30 seconds');
select t.ok(rebac.refresh_due_ms() between 29000 and 30000, 'a retry is due when its backoff ends');
insert into rebac.refresh_resource (tenant, resource, due_at, leased_until)
values ('acme', 'container:acme/c1', now(), now() + interval '10 seconds');
select t.ok(rebac.refresh_due_ms() between 9000 and 10000, 'a row leased to a daemon that died is due when the lease ends');
insert into rebac.refresh (tenant, principal) values ('acme', 'bo');
select t.eq(rebac.refresh_due_ms(), 0::bigint, 'a row due now is due now');
delete from rebac.refresh;
delete from rebac.refresh_resource;

-- When the sweep is next due.
delete from rebac.sweep_claim;
select t.eq(rebac.sweep_due_ms(86400000), 0::bigint, 'never swept: due now');
select * from rebac.sweep(86400000, 300000, false);
select t.ok(rebac.sweep_due_ms(86400000) between 86399000 and 86400000, 'swept: due a day later');
select rebac.watch_restarted('z4');
select t.eq(rebac.sweep_due_ms(86400000), 0::bigint, 'a Watch gap makes it due at once');
delete from rebac.refresh;

-- Liveness is a lease: one beat keeps reads open for max_staleness_ms, and says how long.
select t.eq(rebac.setting('max_staleness_ms'), '60000', 'the lease is a minute by default');
select t.eq(rebac.heartbeat('*'), 60000::bigint, 'a beat returns the lease, renewed by the daemon at a third of it');

-- Watch currency is a lease too. Required, with a 5 s grace, and a set looked up an hour ago:
update rebac.watch_state set gap_at = null where scope = 'watch_applied';
select rebac.watch_required(true);
create function t.reads(looked_up interval) returns boolean
language plpgsql as $$
begin
  perform rebac.watch_ok('acme', now() - looked_up);
  return true;
exception when sqlstate 'RB503' then return false;
end $$;
update rebac.watch_state set current_at = now() - interval '1 minute', current_until = null where scope = 'watch_applied';
select t.ok(not t.reads('1 hour'), 'no lease, and currency older than the grace: closed');
-- Old daemons (0.4 and earlier) call watch_alive() or watch_alive(at) without asking for a lease: they never call
-- watch_lost or watch_opening, so no lease is created and Watch grace stays strict.
select rebac.watch_alive();
select t.ok((select current_until is null and current_at > now() - interval '2 seconds'
             from rebac.watch_state where scope = 'watch_applied'),
            'watch_alive() without leased => true sets no lease');
select rebac.watch_alive(now());
select t.ok((select current_until is null from rebac.watch_state where scope = 'watch_applied'),
            'watch_alive(at) without leased => true sets no lease either');
update rebac.watch_state set current_at = now() - interval '6 seconds' where scope = 'watch_applied';
select t.ok(not t.reads('1 hour'), 'without a lease, reads fail closed strictly after watch_grace_ms (5 s), not max_staleness_ms (60 s)');
-- A new daemon explicitly asks for a lease (leased => true) and commits to ending it on drop/reopen.
select rebac.watch_alive(null, true);
select t.ok((select current_until between now() + interval '59 seconds' and now() + interval '60 seconds'
             from rebac.watch_state where scope = 'watch_applied'), 'a caught-up stream with leased => true holds a lease of max_staleness_ms');
update rebac.watch_state set current_at = now() - interval '50 seconds' where scope = 'watch_applied';
select t.ok(t.reads('1 hour'), 'while the lease runs the stream is current, though last written 50 s ago');
-- An old daemon taking over clears any standing lease too.
select rebac.watch_alive();
select t.ok((select current_until is null from rebac.watch_state where scope = 'watch_applied'),
            'watch_alive() without leased clears a standing lease');
select rebac.watch_alive(null, true);
update rebac.watch_state set current_at = now() - interval '50 seconds' where scope = 'watch_applied';

-- The stream drops and the daemon notices: the lease ends, and the grace runs from the last moment the daemon knew
-- the stream was current, which it passes, not from now (a stream that fell behind before it dropped was not current
-- until now).
select rebac.watch_lost(now() - interval '3 seconds');
select t.ok((select current_until is null and current_at between now() - interval '4 seconds' and now() - interval '2 seconds'
             from rebac.watch_state where scope = 'watch_applied'), 'watch_lost ends the lease and dates currency as told');
update rebac.watch_state set current_at = now() where scope = 'watch_applied';
select t.ok(t.reads('1 hour'), 'within the grace of the drop, everyone still reads');
update rebac.watch_state set current_at = now() - interval '6 seconds' where scope = 'watch_applied';
select t.ok(not t.reads('1 hour'), 'past the grace, a set looked up before the drop fails closed');
select t.ok(t.reads('1 second'), 'and one looked up since still reads');
select rebac.watch_lost(now());
select t.ok((select current_at < now() - interval '5 seconds' from rebac.watch_state where scope = 'watch_applied'),
            'with no lease to end (a replay that never caught up), watch_lost moves nothing');

-- A stream that opens and is not caught up holds no lease: one left by a leader that died, or by this daemon before
-- a restart, ends at once, and currency stays where it was, so reads close after the grace while the replay runs.
select rebac.watch_alive(null, true);
update rebac.watch_state set current_at = now() - interval '1 minute' where scope = 'watch_applied';
select rebac.watch_opening();
select t.ok((select current_until is null and current_at < now() - interval '59 seconds'
             from rebac.watch_state where scope = 'watch_applied'), 'watch_opening ends a stale lease, moving nothing');
select t.ok(not t.reads('1 hour'), 'so a set looked up before fails closed while the new stream replays');
-- And watch_lost with nothing to date it by moves nothing either.
select rebac.watch_alive(null, true);
update rebac.watch_state set current_at = now() - interval '1 minute' where scope = 'watch_applied';
select rebac.watch_lost();
select t.ok((select current_until is null and current_at < now() - interval '59 seconds'
             from rebac.watch_state where scope = 'watch_applied'), 'watch_lost() ends the lease and moves nothing');

-- A daemon that dies without ending its lease: reads stay open until it runs out, then the grace rule applies.
select rebac.watch_alive(null, true);
update rebac.watch_state set current_at = now() - interval '61 seconds', current_until = now() - interval '1 second'
where scope = 'watch_applied';
select t.ok(not t.reads('1 hour'), 'a lease run out reads like a dropped stream');
select rebac.watch_required(false);

-- An unchanged lookup writes no projection row and keeps the version (rebac.confirm). The digest is the daemon's.
select rebac.project('acme', 'ana', array['c1', 'c2'], 'z5', 'live', now() - interval '1 hour', null, '\x01'::bytea);
select t.eq((select version from rebac.principal_state where principal = 'ana'), 1::bigint, 'projected once');
select t.eq(rebac.confirm('acme', 'ana', '\x01'::bytea, 'z6', now()), 2, 'the same digest is confirmed: two rows');
select t.ok((select version = 1 and zedtoken = 'z6' and looked_up_at > now() - interval '1 second'
             from rebac.principal_state where principal = 'ana'), 'only the lookup''s time and token moved');
select t.eq(rebac.confirm('acme', 'ana', '\x02'::bytea, 'z7', now()), null::integer, 'another digest: project it');

-- Anything that changed the set since moves a version, so the same digest is no longer enough.
begin;
select rebac.write('delete', 'container:acme/c2', 'member', 'user:acme/ana');
commit;
select t.eq(t.set_of('ana'), array['c1'], 'narrowed at commit');
select t.eq(rebac.confirm('acme', 'ana', '\x01'::bytea, 'z8', now()), null::integer,
            'after narrowing, the same digest is refused: the narrowed row is restored or dropped by a projection');
select rebac.project('acme', 'ana', array['c1'], 'z9', 'live', now(), array['#group:eng#member'], '\x03'::bytea);
select rebac.project('acme', '#group:eng#member', array['g1'], 'z9', 'live', now(), null, '\x04'::bytea);
select t.eq(rebac.confirm('acme', 'ana', '\x03'::bytea, 'z10', now()), null::integer,
            'a refresh of one of its nodes refuses it too');
select rebac.project('acme', 'ana', array['c1'], 'z11', 'live', now(), array['#group:eng#member'], '\x03'::bytea);
select t.eq(rebac.confirm('acme', 'ana', '\x03'::bytea, 'z12', now()), 1, 'until it is projected again');

-- "Nothing" is believed from the confirming lookup, and a set that is not projected is never confirmed.
select rebac.project('acme', 'cy', '{}', 'z13', 'live', now(), null, '\x05'::bytea);
update rebac.readable_empty set checked_at = now() - interval '1 hour' where principal = 'cy';
select t.eq(rebac.confirm('acme', 'cy', '\x05'::bytea, 'z14', now()), 0, 'an empty set is confirmed');
select t.eq(t.set_of('cy'), '{}'::text[], 'and reads as nothing, not as never asked');
select rebac.mark_unavailable('acme', 'cy', 'over_cap');
select t.eq(rebac.confirm('acme', 'cy', '\x05'::bytea, 'z15', now()), null::integer, 'an unavailable set is projected');
select rebac.retire('acme', 'ana');
select t.eq(rebac.confirm('acme', 'ana', '\x03'::bytea, 'z16', now()), null::integer, 'and so is a retired one');

select dblink_disconnect('daemon');
