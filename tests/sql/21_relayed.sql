-- rebac.relayed: whether writes have reached SpiceDB, from the ids rebac.write answered. False while one waits in this
-- tenant's outbox, true once none does (delivered, pruned after delivery, never committed), and an error for a write
-- SpiceDB refused or a NULL id: never a false that never turns true.
select t.fixture_relations();
set rebac.tenant = 'acme';

create temp table w as select rebac.write('touch', 'container:acme/a', 'member', 'user:acme/ana') as seq;
insert into w select rebac.write('touch', 'container:acme/b', 'member', 'user:acme/ana');
select t.eq(rebac.relayed(array(select seq from w)), false, 'waiting in the outbox');

select rebac.record_delivery(array(select min(seq) from w), 'z1', '{}', '{}');
select t.eq(rebac.relayed(array(select seq from w)), false, 'one delivered, one waiting');
select rebac.record_delivery(array(select max(seq) from w), 'z2', '{}', '{}');
select t.eq(rebac.relayed(array(select seq from w)), true, 'both delivered');

delete from rebac.outbox where seq = (select min(seq) from w);
select t.eq(rebac.relayed(array(select seq from w)), true, 'a delivered write pruned is still delivered');

create temp table refused as select rebac.write('touch', 'container:acme/c', 'member', 'user:acme/bo') as seq;
select rebac.record_delivery('{}', null, array(select seq from refused), array['schema refused it']);
select t.raises($$ select rebac.relayed(array(select seq from refused)) $$, 'RB422', 'a refused write is an error');

select t.eq(rebac.relayed(array[(select max(seq) from rebac.outbox) + 1000]), true, 'an id with no row waits for nothing');
begin;
create temp table rolled as select rebac.write('touch', 'container:acme/d', 'member', 'user:acme/cy') as seq;
rollback;
select t.eq(rebac.relayed(array[(select max(seq) from rebac.outbox) + 1]), true, 'a write never committed waits for nothing');
select t.eq(rebac.relayed('{}'), true, 'an empty list waits for nothing');
select t.raises($$ select rebac.relayed(array[null]::bigint[]) $$, 'RB422', 'a NULL id is an error');
select t.raises($$ select rebac.relayed(null) $$, 'RB422', 'a NULL list is an error');
create temp table waiting as select rebac.write('touch', 'container:acme/e', 'member', 'user:acme/dee') as seq;
set rebac.tenant = 'globex';
select t.eq(rebac.relayed(array(select seq from waiting)), true, 'another tenant''s write is not this tenant''s to wait on');
set rebac.tenant = 'acme';
select t.eq(rebac.relayed(array(select seq from waiting)), false, 'and still waits for its own');
reset rebac.tenant;
select t.raises($$ select rebac.relayed(array(select seq from w)) $$, 'RB400', 'no tenant, no answer');
