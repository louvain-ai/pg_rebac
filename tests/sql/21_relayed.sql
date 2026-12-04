-- rebac.relayed: whether writes have reached SpiceDB, from the ids rebac.write answered. False while one waits, true
-- once all are delivered (or pruned after delivery), and an error for a write SpiceDB refused or an id that names no
-- write of this tenant: never a false that never turns true.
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

select t.raises($$ select rebac.relayed(array[(select max(seq) from rebac.outbox) + 1000]) $$, 'RB422',
                'an id no write has is an error');
set rebac.tenant = 'globex';
select t.raises($$ select rebac.relayed(array(select seq from w)) $$, 'RB422', 'another tenant''s write is an error');
reset rebac.tenant;
select t.raises($$ select rebac.relayed(array(select seq from w)) $$, 'RB400', 'no tenant, no answer');
