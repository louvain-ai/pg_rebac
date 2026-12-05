-- Subject types: 'subject_type' is a list, the first the default. A principal named 'key:01K' reads as SpiceDB's
-- 'key:<tenant>/01K' once 'key' is one of them, and a name without a type reads as the default's. A name holding ':'
-- could never be a SpiceDB id, so before this a typed name read as a subject SpiceDB cannot hold; now it reads as none.
select t.fixture_relations();
select t.beat();
set rebac.tenant = 'acme';

-- One type, the default install: a typed name reads as no implicit subject, and the default is unchanged.
select t.eq(array(select rebac.subjects_of('acme', 'alice')), array['user:acme/alice'], 'a plain name is a user');
select t.eq(array(select rebac.subjects_of('acme', 'key:01K')), '{}'::text[], 'an undeclared type reads as nothing');
select t.eq(array(select rebac.principals_of('acme', 'key:acme/01K')), '{}'::text[], 'and names nobody');

-- The list is read as rebacd reads it: each entry trimmed, an empty one dropped.
update rebac.config set value = E' user ,\tkey,, ' where key = 'subject_type';
select t.eq(rebac.subject_types(), array['user', 'key'], 'a list is trimmed and its empty entries dropped');
select t.eq(array(select rebac.principals_of('acme', ':acme/x')), '{}'::text[], 'an empty type names nobody');

-- Two types.
update rebac.config set value = 'user, key' where key = 'subject_type';
-- One subject, one principal name: the default type spelled out is no name, so a revocation narrows the one that
-- holds the rows.
select t.eq(array(select rebac.subjects_of('acme', 'user:alice')), '{}'::text[], 'the default type spelled out is no name');
select t.eq(array(select rebac.principals_of('acme', 'user:acme/alice')), array['alice'], 'its subject names one principal');
select t.eq(rebac.implicit_principal('acme', 'key:acme/a:b'), null::text, 'an id holding a colon names no principal');
select t.eq(array(select rebac.subjects_of('acme', 'key:01K')), array['key:acme/01K'], 'a key reads as a key');
select t.eq(array(select rebac.subjects_of('acme', 'alice')), array['user:acme/alice'], 'a plain name is still a user');
select t.eq(array(select rebac.principals_of('acme', 'key:acme/01K')), array['key:01K'], 'a key subject names its key');
select t.eq(array(select rebac.principals_of('acme', 'user:acme/alice')), array['alice'], 'a user subject, its user');
select t.eq(array(select rebac.principals_of('acme', 'robot:acme/x')), '{}'::text[], 'another type names nobody');
select t.eq(array(select rebac.principals_of('acme', 'key:globex/01K')), '{}'::text[], 'another tenant names nobody');

-- A key's set is read and narrowed as a user's is: a revocation is in force at commit.
select rebac.project('acme', 'key:01K', array['payroll', 'handbook'], 't', 'live', now());
select rebac.project('acme', 'alice', array['payroll'], 't', 'live', now());
select t.eq(t.set_of('key:01K'), array['handbook', 'payroll'], 'a key reads its projected set');
begin;
select rebac.write('delete', 'container:acme/payroll', 'member', 'key:acme/01K');
commit;
select t.eq(t.set_of('key:01K'), array['handbook'], 'a key revoked is narrowed at commit');
select t.eq(t.set_of('alice'), array['payroll'], 'and a user of the same id is someone else');
