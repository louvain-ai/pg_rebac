-- Two heals the daily sweep used to provide, which must not wait a day:
--   * rebac.confirm keeps a set only when re-projecting it would write the same rows. A projection that depended on
--     anything besides the lookup (a node's rows it subtracted, the mirror a wildcard node is cut to) must be
--     projected again, never confirmed.
--   * Unlinking a subject from a principal (deleting or untrusting its rebac.subject row) fails that principal closed
--     at once and queues its refresh, since the rows that subject granted are still among its own.
create extension if not exists dblink;
select t.fixture_relations_with_sets();
select t.beat();
set rebac.tenant = 'acme';

-- 1. A node's refresh commits between a member's subtraction against it and the end of the member's projection.
--    ana holds c1 directly and through the node; the node then loses c1. ana's own rows never held c1, so she must
--    be projected again, not confirmed, or she reads {c2} while SpiceDB says {c1, c2}.
select rebac.project('acme', '#group:eng#member', array['c1'], 'z1', 'live', now(), null, '\x10'::bytea);
create table t.race (fired boolean not null default false);
insert into t.race values (false);
create function t.node_refresh_commits() returns trigger
language plpgsql as $$
begin
  if new.principal = 'ana' and not (select fired from t.race) then
    update t.race set fired = true;
    perform * from dblink(t.conn(),
      $q$select rebac.project('acme', '#group:eng#member', '{}', 'z2', 'live', now(), null, '\x11'::bytea)$q$)
      as r(n integer);
  end if;
  return null;
end $$;
create trigger node_refresh_commits after insert or update on rebac.principal_state
  for each row execute function t.node_refresh_commits();
select rebac.project('acme', 'ana', array['c1', 'c2'], 'z3', 'live', now(), array['#group:eng#member'], '\x01'::bytea);
drop trigger node_refresh_commits on rebac.principal_state;
select t.ok((select fired from t.race), 'the node''s refresh committed mid-projection');
select t.eq(t.set_of('ana'), array['c2'], 'ana reads narrower for now: the safe direction');
select t.eq(rebac.confirm('acme', 'ana', '\x01'::bytea, 'z4', now()), null::integer,
            'and the same lookup is projected again, which restores c1');
select rebac.project('acme', 'ana', array['c1', 'c2'], 'z4', 'live', now(), array['#group:eng#member'], '\x01'::bytea);
select t.eq(t.set_of('ana'), array['c1', 'c2'], 'restored');
select t.eq(rebac.confirm('acme', 'ana', '\x01'::bytea, 'z5', now()), 2, 'a pure projection is confirmed');

-- 2. A wildcard node is cut to what the mirror grants the wildcard. Projected before the mirror held c9, it may not
--    be confirmed after: the same lookup now projects to more.
insert into rebac.set_grant (tenant, container, relation, subject_set) values ('acme', 'c8', 'member', 'user:*');
select rebac.project('acme', '#user:*', array['c8', 'c9'], 'z6', 'live', now(), null, '\x20'::bytea);
select t.eq((select array_agg(container order by container) from rebac.readable where principal = '#user:*'),
            array['c8'], 'the wildcard node holds only what the mirror grants the wildcard');
insert into rebac.set_grant (tenant, container, relation, subject_set) values ('acme', 'c9', 'member', 'user:*');
select t.eq(rebac.confirm('acme', '#user:*', '\x20'::bytea, 'z7', now()), null::integer,
            'a projection that filtered its lookup is never confirmed');
delete from rebac.readable where principal = '#user:*';
delete from rebac.principal_state where principal = '#user:*';

-- 3. Unlinking a subject. bo reads c3 as user:acme/slack_B, a linked identity.
insert into rebac.subject (tenant, principal, subject, trusted) values ('acme', 'bo', 'user:acme/slack_B', true);
select rebac.project('acme', 'bo', array['c3'], 'z8', 'live', now(), '{}', '\x30'::bytea);
select t.eq(t.set_of('bo'), array['c3'], 'bo reads what his linked identity is granted');
delete from rebac.refresh;
delete from rebac.subject where principal = 'bo';
select t.raises($$select t.set_of('bo')$$, 'RB503', 'unlinked: bo fails closed at once, never reads c3 again');
select t.eq((select priority from rebac.refresh where principal = 'bo'), 0::smallint,
            'and is refreshed first, fully consistent');
select t.eq((select zedtoken from rebac.refresh where principal = 'bo'), '', 'fully consistent');

-- Untrusting does the same; trusting, or linking a new subject, only widens SpiceDB's answer, so it is not closed.
select rebac.project('acme', 'bo', '{}', 'z9', 'live', now(), '{}', '\x31'::bytea);
insert into rebac.subject (tenant, principal, subject, trusted) values ('acme', 'bo', 'user:acme/slack_B', false);
select t.eq(t.set_of('bo'), '{}'::text[], 'an untrusted link changes nothing');
update rebac.subject set trusted = true where principal = 'bo';
select t.eq(t.set_of('bo'), '{}'::text[], 'trusting it reads narrower until the refresh, never closed');
select rebac.project('acme', 'bo', array['c3'], 'z10', 'live', now(), '{}', '\x32'::bytea);
update rebac.subject set trusted = false where principal = 'bo';
select t.raises($$select t.set_of('bo')$$, 'RB503', 'untrusting fails him closed too');
