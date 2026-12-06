-- pg_rebac: permission-aware SQL for Postgres, pure-SQL mode.
--
-- Install with `psql -v ON_ERROR_STOP=1 -f sql/rebac.sql`. Needs nothing beyond plain SQL and PL/pgSQL, so it runs on
-- any Postgres 14 or later, hosted or not. Everything lives in schema `rebac`.
--
-- The model, in one paragraph. SpiceDB is the authority for who may view what. `rebac.readable` is a local,
-- per-tenant, per-principal projection of one permission (by default `container#view`), kept by the `rebacd` daemon.
-- A query fences itself with `container in (select * from rebac.readable_set(:principal))`, which Postgres inlines
-- into an indexed semi-join, so the fence sits inside the same plan as a vector or keyword ordering. Relationship
-- writes made through `rebac.write` are queued in `rebac.outbox` and relayed to SpiceDB in order; a revocation among
-- them is removed from the projection by a deferred trigger before the writing transaction commits.
--
-- Errors (SQLSTATE, condition):
--   RB400 rebac_no_tenant       no `rebac.tenant` setting: a read without a tenant is a bug, not an empty set
--   RB404 rebac_not_projected   this principal was never asked; ask the daemon (POST /lookup) and retry
--   RB503 rebac_unavailable     the projection cannot be trusted now (stale, over its cap, or the store unreachable)
--   RB422 rebac_invalid         a write the fence refuses (a tenant mismatch, a malformed reference)
-- "Never asked", "nothing" and "unavailable" are three different answers, and only "nothing" is an empty set.
--
-- Storages. A read is answered by a storage, and this file's is the projection. Another storage is a file of its own,
-- installed after this one by the schema's owner, whose hook (rebac.hook_<name>) this file tells of everything that
-- can leave it behind (rebac.storage_event); rebac.use_storage switches the read functions to it.
--
-- Search paths. The three SECURITY DEFINER functions (rebac.set_principal, rebac.session_readable_set and the trigger
-- rebac.subject_unlinked) pin `search_path = pg_catalog, pg_temp`. Every other function runs with the caller's rights
-- and leaves it alone, so that rebac.readable_set stays inlinable (a function with a SET clause never is); each names
-- its own objects `rebac.`-qualified.

create schema if not exists rebac;

-- Before this file replaces any function that calls a storage's hook, every storage is told ('reinstall'), so that one
-- can see whether the functions in place still reached it: an older release's file, run over this one, did not.
do $$
begin
  if to_regprocedure('rebac.storage_event(text,text)') is not null then
    perform rebac.storage_event('reinstall');
  end if;
end $$;

-- -------------------------------------------------------------------------------------------------------------------
-- Configuration. One row per key; the daemon reads the same table, so SQL and daemon cannot disagree.
-- -------------------------------------------------------------------------------------------------------------------
create table if not exists rebac.config (
  key   text primary key,
  value text not null
);

insert into rebac.config (key, value) values
  -- What is projected: the SpiceDB resource type, its permission, and the subject types principals read as (a
  -- comma-separated list, the first the default: 'user,key' reads 'alice' as a user and 'key:01K' as a key).
  ('resource_type', 'container'),
  ('permission', 'view'),
  ('subject_type', 'user'),
  -- Object ids are '<tenant><sep><id>'; '' when ids carry no tenant prefix.
  ('tenant_separator', '/'),
  -- A principal also reads as '<its subject type>:<tenant><sep><its id>' (rebac.implicit_subject).
  ('implicit_subject', 'true'),
  -- Liveness, as a lease: a heartbeat vouches for the daemon this long, and reads fail closed (RB503) once the newest
  -- has run out. The daemon renews it every third of this. 0 turns it off.
  ('max_staleness_ms', '60000'),
  -- Freshness: a principal whose last SpiceDB lookup began longer ago, or never (unknown), fails closed (RB503); 0
  -- turns it off. Keep it above the daemon's sweep interval (a day) plus the time a sweep takes to drain.
  ('max_projection_age_ms', '93600000'),
  -- How long "can read nothing" is believed.
  ('empty_ttl_ms', '60000'),
  -- Over these, a set is unavailable (RB503), never truncated: a principal's own rows, and a grant node's.
  ('max_containers_per_principal', '100000'),
  ('max_containers_per_node', '1000000'),
  -- How long narrowing waits for a principal's lock before it fails the commit.
  ('narrow_lock_timeout_ms', '5000'),
  -- rebac.fenced_ids sorts exactly below this many candidate rows, and runs the fenced ANN scan above.
  ('exact_below_rows', '5000'),
  -- A grant to a subject set or a wildcard is stored once, under its GRANT NODE, and expanded at read time ('off':
  -- every grant is expanded per principal, as in 0.2).
  ('node_grants', 'on'),
  -- The id a wildcard node is looked up as (SpiceDB cannot look up `user:*`). Grant nothing to it.
  ('wildcard_probe', '__rebac_anyone__'),
  -- With Watch required, how long a set stays readable after both its own lookup and the stream's last current
  -- moment (rebac.watch_ok).
  ('watch_grace_ms', '5000'),
  -- This deployment's name, which rebacd signs its SpiceDB writes with, so Watch can tell them from anyone else's.
  ('deployment_id', gen_random_uuid()::text)
on conflict (key) do nothing;

create or replace function rebac.setting(k text) returns text
language sql stable parallel safe as $$
  select value from rebac.config where key = k
$$;

-- -------------------------------------------------------------------------------------------------------------------
-- Tables.
-- -------------------------------------------------------------------------------------------------------------------

-- The projection: one row per (tenant, holder, container) the holder may view. A holder is a principal, or a GRANT
-- Node: a subject set (`#group:eng#member`) or a wildcard (`#user:*`) that a grant names, stored once under the node
-- and read by every member through rebac.holders_of. A node's name starts with '#', which no principal may. The
-- column keeps its 0.2 name, `principal`.
create table if not exists rebac.readable (
  tenant    text not null,
  principal text not null,
  container text not null,   -- the resource id with the tenant prefix stripped
  primary key (tenant, principal, container)
);
-- The reverse direction: narrowing, and "who can read this container".
create index if not exists readable_container_idx on rebac.readable (tenant, container);

-- A second projection with the same shape, written only by a daemon in shadow mode and compared, never read.
create table if not exists rebac.readable_shadow (like rebac.readable including all);

-- "This principal was asked and can read nothing", with when. Only ever narrows, for at most `empty_ttl_ms`.
create table if not exists rebac.readable_empty (
  tenant     text not null,
  principal  text not null,
  checked_at timestamptz not null default now(),
  primary key (tenant, principal)
);

-- Per-principal state. `retired` reads nothing whatever SpiceDB holds, and no refresh can grow it back.
create table if not exists rebac.principal_state (
  tenant       text not null,
  principal    text not null,
  state        text not null check (state in ('projected', 'pending', 'unavailable', 'retired')),
  reason       text,
  zedtoken     text,
  projected_at timestamptz,
  n_containers integer not null default 0,
  version      bigint not null default 0,   -- moves on every change to the set: a cache key for the application
  -- When the SpiceDB lookup behind this principal's set BEGAN: the time up to which every change SpiceDB held is
  -- reflected in it (narrowing since only removes). NULL is unknown, and reads fail closed on it
  -- (max_projection_age_ms).
  looked_up_at timestamptz,
  -- The SHA-256 the daemon computed over the lookup this set was projected from, and rebac.holders_state just after.
  -- A later lookup with the same digest, while the holders' state still matches, changes nothing: rebac.confirm only
  -- moves the lookup time. Anything that changes the set since (narrowing, a node's refresh) moves a version.
  digest         bytea,
  digest_holders text,
  -- Moves whenever one of the principal's subjects is unlinked (rebac.subject_unlinked), so a refresh that read the
  -- old subjects cannot store what they granted (rebac.begin_refresh, rebac.project).
  subjects_version bigint not null default 0,
  primary key (tenant, principal)
);

-- Which grant nodes a principal stands for: its memberships of subject sets, as SpiceDB answered them in the
-- principal's own lookup (so they are exactly as fresh as its set), written only by rebac.project under the
-- principal's lock, and removed at commit by a membership's revocation. A wildcard node needs no row: every principal
-- with a subject of its type stands for it.
create table if not exists rebac.node_member (
  tenant    text not null,
  principal text not null,
  node      text not null,   -- '#group:eng#member'
  primary key (tenant, principal, node)
);
create index if not exists node_member_node_idx on rebac.node_member (tenant, node);

-- Principal -> SpiceDB subjects. A principal reads as the union of its subjects (and its implicit one). The
-- application writes this table; only `trusted` rows count.
create table if not exists rebac.subject (
  tenant    text not null,
  principal text not null,
  subject   text not null,   -- a full SpiceDB subject reference, e.g. 'user:acme/slack_U042'
  trusted   boolean not null,
  primary key (tenant, principal, subject)
);
create index if not exists subject_by_subject_idx on rebac.subject (tenant, subject);

-- The relations that can change the projected permission, derived from the SpiceDB schema by the daemon and checked
-- against it at start. kind: 'direct' (a relation on the resource type that grants it), 'arrow' (a relation on the
-- resource type the permission walks through; its tuples are mirrored into rebac.edge), 'via' (a relation on an
-- arrowed type that grants it there; `through` names the arrow), 'set' (a relation whose tuples are memberships of
-- a subject set, `group#member`, that a direct relation grants to).
create table if not exists rebac.view_relation (
  resource_type text not null,
  relation      text not null,
  kind          text not null check (kind in ('direct', 'arrow', 'via', 'set')),
  target_type   text,          -- arrow: the type it points at
  through       text,          -- via: the arrow on the projected type that reaches this relation
  primary key (resource_type, relation)
);

-- The closure's state, for the whole deployment (rebac.view_relation is deployment-wide). The daemon re-derives the
-- closure whenever SpiceDB's schema changes. 'invalid' while the live schema's closure is unsupported, or differs from
-- the stored one and the mirrors (edge, set_grant) and projections have not been rebuilt: every read fails closed
-- (RB503). After a rebuild it is 'valid' again, and `changed_at` stays: a principal whose lookup began before it
-- still fails closed until it is re-projected. No row is the state before any daemon has checked: valid.
create table if not exists rebac.closure_state (
  id         boolean primary key default true check (id),
  state      text not null check (state in ('valid', 'invalid')),
  reason     text,
  changed_at timestamptz not null default now()
);

-- Local copy of arrow tuples (child#relation@parent), so narrowing works with SpiceDB and the daemon down.
create table if not exists rebac.edge (
  tenant   text not null,
  child    text not null,   -- stripped id of the projected type
  relation text not null,   -- the arrow relation
  parent   text not null,   -- typed and stripped: 'container:space-7', 'workspace:w1'
  primary key (tenant, child, relation, parent)
);
create index if not exists edge_parent_idx on rebac.edge (tenant, parent, relation);

-- Local copy of grants to a SUBJECT SET (container#member@group:eng#member), so a membership's removal narrows with
-- SpiceDB and the daemon down: everyone it named loses what the set was granted.
create table if not exists rebac.set_grant (
  tenant      text not null,
  container   text not null,   -- stripped id of the projected type
  relation    text not null,
  subject_set text not null,   -- typed, stripped, with its relation: 'group:eng#member'
  primary key (tenant, container, relation, subject_set)
);
create index if not exists set_grant_set_idx on rebac.set_grant (tenant, subject_set);

-- The outbox: relationship writes made through rebac.write, in the order they must reach SpiceDB.
create table if not exists rebac.outbox (
  seq           bigserial primary key,
  tenant        text not null,
  op            text not null check (op in ('touch', 'delete')),
  resource      text not null,
  relation      text not null,
  subject       text not null,
  committed_xid xid8 not null default pg_current_xact_id(),
  created_at    timestamptz not null default now(),
  synced_at     timestamptz,
  zedtoken      text,
  error         text,
  requeued_at   timestamptz,
  -- Where a row came from: 'write' (rebac.write, relayed to SpiceDB) or 'watch' (a change made in SpiceDB without
  -- rebac.write, seen on Watch and applied here: never relayed and never re-sent, since SpiceDB already holds it).
  origin        text not null default 'write' constraint outbox_origin_check check (origin in ('write', 'watch')),
  -- Who a revocation narrowed that it does not name (the holders of a container an arrow, a set grant or a wildcard
  -- took away, and what was under it): each is re-projected once the relay has delivered it, so one who also reads a
  -- container another way gets it back at the delete's token, not only at the next sweep.
  narrowed      text[],
  -- The containers a revocation took from a grant node. A member whose own rows were subtracted against the node may
  -- also read one of them another way; its delivery asks SpiceDB who still views each (LookupSubjects).
  narrowed_containers text[]
);
create index if not exists outbox_unsynced_idx on rebac.outbox (tenant, seq) where synced_at is null;
create index if not exists outbox_tenant_relationship_idx on rebac.outbox (tenant, resource, relation, subject, seq desc);
drop index if exists rebac.outbox_relationship_idx;                                       -- before 0.3.0: no tenant
create index if not exists outbox_xid_idx on rebac.outbox (committed_xid);
create index if not exists outbox_error_idx on rebac.outbox (seq) where error is not null;   -- status() on each scrape

-- The durable refresh queue: principals whose projection a delivered write (or a sweep) may have changed.
create table if not exists rebac.refresh (
  tenant      text not null,
  principal   text not null,
  priority    smallint not null default 1,   -- 0 = revocation-driven, 1 = grant, 2 = sweep
  zedtoken    text,                          -- the lookup must be at least as fresh as this
  due_at      timestamptz not null default now(),
  attempts    integer not null default 0,
  leased_until timestamptz,
  last_error  text,
  generation  bigint not null default 0,     -- moves on every enqueue, so a refresh completes only what it claimed
  primary key (tenant, principal)
);
create index if not exists refresh_due_idx on rebac.refresh (priority, due_at);

-- The daemon's Watch position and liveness. scope '*' is the deployment; a tenant may have its own row.
create table if not exists rebac.watch_state (
  scope          text primary key,
  zedtoken       text,
  heartbeat_at   timestamptz,
  external_writes bigint not null default 0,  -- relationship changes seen on Watch that did not come through
                                              -- rebac.write (applied: rebac.apply_watch)
  -- When the Watch stream last delivered a message (replayed ones included) or connected with everything it
  -- delivered applied. The daemon resumes from a position only while this is within watch_resume_max_age_ms.
  watched_at     timestamptz,
  gap_at         timestamptz,   -- THE WATCH GAP, below
  current_at     timestamptz,   -- WATCH CURRENCY, below
  current_until  timestamptz,   -- the lease on it, below
  watch_required boolean not null default false
);
-- The Watch gap. When the daemon cannot resume Watch from the position it applied through (none stored, a position
-- SpiceDB refuses, or one older than `watch_resume_max_age_ms`), it restarts from SpiceDB's head and records when.
-- Changes made outside rebac.write in between were never applied, so a principal whose lookup began before
-- `gap_at` fails closed (RB503) until it is re-projected; the daemon forces a sweep to do that. The applied position
-- is kept under scope 'watch_applied' (0.1's observe-only position, scope 'watch', applied nothing).

-- Watch currency, per principal. `current_at` is when the applied Watch stream was last known caught up (every change
-- SpiceDB committed before it delivered and applied); only the daemon's caught-up stream moves it (rebac.watch_alive),
-- never a replayed message. `watch_required` is set by a live daemon with Watch on. While it is true, a principal is
-- read only if Watch was current, or its own lookup began, within `watch_grace_ms` (rebac.watch_ok): when the stream
-- drops, a principal looked up since is still exact, and everyone else fails closed only after the grace.
-- `current_until` is a lease on currency, so a caught-up stream need not write every second: the daemon renews it every
-- third of `max_staleness_ms` and ends it (rebac.watch_lost) the moment the stream stops being current. Until it runs
-- out the stream counts as current; a daemon that dies without ending it leaves it standing at most that long.

-- Functions the application registers to run inside a narrowing transaction: fn(tenant text, containers text[]).
create table if not exists rebac.narrow_hook (
  fn regprocedure primary key
);

-- Upgrading an earlier install. Every table above is created with its current columns; an install made by an earlier
-- release gets the ones it lacks here, so re-running this file upgrades it in place. Each line names the release
-- that first had it (the first four predate 0.1.0, for installs made before it).
alter table rebac.principal_state add column if not exists looked_up_at timestamptz;
alter table rebac.view_relation drop constraint if exists view_relation_kind_check;
alter table rebac.view_relation add constraint view_relation_kind_check check (kind in ('direct', 'arrow', 'via', 'set'));
alter table rebac.refresh add column if not exists generation bigint not null default 0;
alter table rebac.watch_state add column if not exists watched_at timestamptz;
alter table rebac.outbox add column if not exists origin text not null default 'write';               -- 0.2.0
alter table rebac.outbox drop constraint if exists outbox_origin_check;
alter table rebac.outbox add constraint outbox_origin_check check (origin in ('write', 'watch'));
alter table rebac.watch_state add column if not exists gap_at timestamptz;                             -- 0.2.0
alter table rebac.outbox add column if not exists narrowed text[];                                     -- 0.3.0
alter table rebac.outbox add column if not exists narrowed_containers text[];                          -- 0.3.0
alter table rebac.watch_state add column if not exists current_at timestamptz;                         -- 0.3.0
alter table rebac.watch_state add column if not exists watch_required boolean not null default false;  -- 0.3.0
alter table rebac.watch_state add column if not exists current_until timestamptz;                      -- 0.5.0
alter table rebac.principal_state add column if not exists subjects_version bigint not null default 0;  -- 0.5.0
alter table rebac.principal_state add column if not exists digest bytea;                               -- 0.5.0
alter table rebac.principal_state add column if not exists digest_holders text;                       -- 0.5.0

-- Clean up any pre-release storage table or SECURITY DEFINER hook wrapper from an earlier development build.
drop function if exists rebac.storage_narrow();
drop table if exists rebac.storage;
revoke all on rebac.narrow_hook from public;

-- -------------------------------------------------------------------------------------------------------------------
-- Identity helpers.
-- -------------------------------------------------------------------------------------------------------------------

-- A tenant name, refused (RB422) when it contains the tenant separator: object ids are '<tenant><sep><id>', so
-- tenant 'a/b' and tenant 'a' with id 'b/...' would name the same objects.
create or replace function rebac.checked_tenant(t text) returns text
language plpgsql stable parallel safe as $$
declare sep text := coalesce(rebac.setting('tenant_separator'), '');
begin
  if sep <> '' and strpos(t, sep) > 0 then
    raise exception 'rebac: a tenant name may not contain the tenant separator %', quote_literal(sep)
      using errcode = 'RB422', hint = 'object ids are <tenant><separator><id>, so the separator ends a tenant name';
  end if;
  return t;
end $$;

-- The tenant of this transaction. A missing setting is an error, never an empty set.
create or replace function rebac.tenant() returns text
language plpgsql stable parallel safe as $$
declare t text := current_setting('rebac.tenant', true);
begin
  if t is null or t = '' then
    raise exception 'rebac: no tenant is set for this transaction'
      using errcode = 'RB400', hint = 'set local rebac.tenant = ''<tenant>'' before a fenced read or write';
  end if;
  return rebac.checked_tenant(t);
end $$;

-- '<tenant><sep>' or '' when ids carry no tenant prefix.
create or replace function rebac.prefix(t text) returns text
language sql stable parallel safe as $$
  select case when coalesce(rebac.setting('tenant_separator'), '') = '' then '' else t || rebac.setting('tenant_separator') end
$$;

-- An object id with its tenant prefix removed, or NULL when it does not carry THIS tenant's prefix.
create or replace function rebac.strip(t text, id text) returns text
language sql stable parallel safe as $$
  select case when rebac.prefix(t) = '' then id
              when starts_with(id, rebac.prefix(t)) then substr(id, length(rebac.prefix(t)) + 1)
              else null end
$$;

-- 'type:id' split.
create or replace function rebac.obj_type(ref text) returns text
language sql immutable parallel safe as $$ select split_part(ref, ':', 1) $$;
create or replace function rebac.obj_id(ref text) returns text
language sql immutable parallel safe as $$ select substr(ref, strpos(ref, ':') + 1) $$;

-- The subject types principals read as ('subject_type', a comma-separated list), the default first: each entry
-- trimmed and an empty one dropped, as rebacd reads the same setting (db.rs, `subject_types`).
create or replace function rebac.subject_types() returns text[]
language sql stable parallel safe as $$
  select array_remove(array(select btrim(x, E' \t\r\n')
                            from unnest(string_to_array(rebac.setting('subject_type'), ',')) x), '')
$$;

-- A principal's subject type: a name without one reads as the default's, and 'key:01K' as one of the others. A name
-- spelling the default type ('user:alice') or a type not listed has none, and reads as no implicit subject: one
-- subject has one principal name, so a revocation narrows the name that holds its rows.
create or replace function rebac.principal_type(p text) returns text
language sql stable parallel safe as $$
  select case when strpos(p, ':') = 0 then types[1]
              when split_part(p, ':', 1) = any(types[2:]) then split_part(p, ':', 1) end
  from (select rebac.subject_types() as types) s
$$;

-- A principal's implicit subject in tenant t: 'alice' is 'user:acme/alice', and 'key:01K' is 'key:acme/01K'.
create or replace function rebac.implicit_subject(t text, p text) returns text
language sql stable parallel safe as $$
  select rebac.principal_type(p) || ':' || rebac.prefix(t) || substr(p, strpos(p, ':') + 1)
$$;

-- Its inverse: the principal a subject of one of the subject types names in tenant t, or NULL for any other subject
-- (another type, another tenant's prefix, or an id holding ':', which no principal name can round-trip).
create or replace function rebac.implicit_principal(t text, subj text) returns text
language sql stable parallel safe as $$
  select case when strpos(id, ':') > 0 then null
              when ty = types[1] then id
              when ty = any(types[2:]) then ty || ':' || id end
  from (select rebac.obj_type(subj) as ty, rebac.strip(t, rebac.obj_id(subj)) as id,
               rebac.subject_types() as types) s
$$;

-- 'group:acme/eng#member' as the set_grant table spells it in tenant t: 'group:eng#member'.
create or replace function rebac.set_ref(t text, ref text) returns text
language sql stable parallel safe as $$
  select rebac.obj_type(ref) || ':' || rebac.strip(t, split_part(rebac.obj_id(ref), '#', 1))
         || '#' || split_part(ref, '#', 2)
$$;

-- Grant nodes. A holder whose name starts with '#' is a node: '#group:eng#member' (a subject set, tenant prefix
-- stripped) or '#user:*' (a wildcard). Nodes are projected like principals (their own lookup, row in
-- rebac.principal_state, the same lock), but nobody reads as one: rebac.checked refuses a node name (RB400).
create or replace function rebac.is_node(p text) returns boolean
language sql immutable parallel safe as $$ select starts_with(p, '#') $$;

create or replace function rebac.nodes_on() returns boolean
language sql stable parallel safe as $$ select coalesce(rebac.setting('node_grants'), 'off') = 'on' $$;

-- The SpiceDB subjects a principal reads as. A retired principal reads as nothing. A node reads as its own subject
-- ('group:acme/eng#member', or 'user:*', which the daemon looks up as its wildcard probe).
create or replace function rebac.subjects_of(t text, p text) returns setof text
language sql stable as $$
  select s from (
    select subject as s from rebac.subject where tenant = t and principal = p and trusted and not rebac.is_node(p)
    union
    select rebac.implicit_subject(t, p)
    where rebac.setting('implicit_subject') = 'true' and not rebac.is_node(p) and rebac.principal_type(p) is not null
    union
    select case when rebac.obj_id(substr(p, 2)) = '*' then substr(p, 2)
                else rebac.obj_type(substr(p, 2)) || ':' || rebac.prefix(t) || split_part(rebac.obj_id(substr(p, 2)), '#', 1)
                     || '#' || split_part(substr(p, 2), '#', 2) end
    where rebac.is_node(p)
  ) x
  where not exists (select 1 from rebac.principal_state ps
                    where ps.tenant = t and ps.principal = p and ps.state = 'retired')
$$;

-- The principals a subject reference stands for in a tenant: its explicit links, and its implicit principal. With
-- node grants on, a subject set (`group:acme/eng#member`) and a wildcard (`user:*`) stand for their NODE.
-- A subject whose prefix is not this tenant's stands for nobody here.
create or replace function rebac.principals_of(t text, subj text) returns setof text
language sql stable as $$
  select principal from rebac.subject where tenant = t and subject = subj and trusted
  union
  select rebac.implicit_principal(t, subj)
  where rebac.setting('implicit_subject') = 'true'
    and rebac.implicit_principal(t, subj) is not null
    and strpos(subj, '#') = 0
    and rebac.obj_id(subj) <> '*'   -- a wildcard names no principal: its removal narrows every holder instead
  union
  select '#' || rebac.set_ref(t, subj)
  where rebac.nodes_on() and strpos(subj, '#') > 0 and rebac.strip(t, split_part(rebac.obj_id(subj), '#', 1)) is not null
  union
  select '#' || subj
  where rebac.nodes_on() and rebac.obj_id(subj) = '*'
$$;

-- The holders a principal reads through: itself, the subject-set nodes it is a member of, and the wildcard node of
-- each subject type it reads as. Only nodes that have been projected count (a node never projected holds nothing:
-- what it grants is still in the principal's own rows). A principal's nodes are a short array, computed once per query.
create or replace function rebac.holders_of(t text, p text) returns text[]
language sql stable parallel safe as $$
  select array[p] || case when not rebac.nodes_on() then '{}'::text[] else array(
    select ps.principal from rebac.principal_state ps
    where ps.tenant = t and ps.state in ('projected', 'unavailable')
      and ps.principal in (
        select m.node from rebac.node_member m where m.tenant = t and m.principal = p
        union all
        select '#' || rebac.principal_type(p) || ':*'
        where rebac.setting('implicit_subject') = 'true' and rebac.principal_type(p) is not null
        union all
        select '#' || rebac.obj_type(su.subject) || ':*' from rebac.subject su
        where su.tenant = t and su.principal = p and su.trusted and strpos(su.subject, '#') = 0)
    order by ps.principal) end
$$;

-- The lock order, for every writer of the projection: the TENANT first, then the PRINCIPAL. A grant node is a
-- principal here: its refresh and its narrowing take its own lock, in the same sorted order as everyone else's.
--   * A refresh, a lazy first read, a retirement and a narrowing that names its principals take the tenant SHARED, then
--     the principal's own lock exclusively (rebac.lock_principal), before asking SpiceDB, until they commit.
--   * A narrowing that removes an arrow tuple or a grant to a subject set names nobody: it narrows every holder of the
--     container. It takes the tenant EXCLUSIVELY (rebac.lock_tenant) before it reads who the holders are, so every
--     refresh of that tenant in flight has committed (and its row is visible to the read), and every refresh after it
--     waits for its commit (and then sees the revocation pending in the outbox).
-- Tenant locks use the two-key advisory space and principal locks the one-key space, so the two never collide.
-- Tenants are always locked in sorted order, then principals in sorted order: no two writers wait on each other.
create or replace function rebac.lock_tenant(t text, exclusive boolean default false) returns void
language plpgsql volatile as $$
begin
  if exclusive then
    perform pg_advisory_xact_lock(1919050595, hashtext(t));
  else
    perform pg_advisory_xact_lock_shared(1919050595, hashtext(t));
  end if;
end $$;

create or replace function rebac.lock_principal(t text, p text) returns void
language plpgsql volatile as $$
begin
  perform rebac.lock_tenant(t, false);
  perform rebac.lock_principal_only(t, p);
end $$;

-- The principal's own lock without its tenant's. Only the relay's re-narrowing takes it alone (rebac.narrow_seqs).
create or replace function rebac.lock_principal_only(t text, p text) returns void
language sql volatile as $$
  select pg_advisory_xact_lock(hashtextextended('rebac:' || t || ':' || p, 0))
$$;

-- -------------------------------------------------------------------------------------------------------------------
-- The read side.
-- -------------------------------------------------------------------------------------------------------------------

-- Whether anything may be read in tenant `t` now, as far as the daemon goes; raises RB503, else returns.
--   * LIVENESS: the daemon is up and can reach SpiceDB and Postgres (a lease, max_staleness_ms). It says nothing about
--     how current a set is.
--   * THE CLOSURE: a schema change that alters what can grant view makes every set suspect until it is rebuilt.
create or replace function rebac.daemon_ok(t text) returns void
language plpgsql stable parallel safe as $$
declare
  bound bigint := coalesce(rebac.setting('max_staleness_ms'), '0')::bigint;
  beat timestamptz;
  cl rebac.closure_state;
begin
  if bound > 0 then
    select max(heartbeat_at) into beat from rebac.watch_state where scope in ('*', t);
    if beat is null or statement_timestamp() - beat > bound * interval '1 millisecond' then
      raise exception 'rebac: the daemon is not live (no heartbeat within % ms)', bound
        using errcode = 'RB503', hint = 'rebac_stale: check that rebacd is running and can reach SpiceDB';
    end if;
  end if;
  select * into cl from rebac.closure_state;
  if found and cl.state = 'invalid' then
    raise exception 'rebac: the SpiceDB schema changed what grants view (%); reads wait for the rebuild',
      coalesce(cl.reason, 'unknown')
      using errcode = 'RB503', hint = 'rebac_closure: rebacd re-derives the closure and rebuilds; see rebac.closure_state';
  end if;
end $$;

-- May THIS principal be read for, now? True to read its rows; false for a principal that reads nothing (retired, or
-- a fresh "nothing" mark); otherwise it raises. The sets below use it as a pseudo-constant qual, which the planner
-- places in a one-time gating filter, evaluated once and before the scan of rebac.readable.
create or replace function rebac.checked(p text) returns boolean
language plpgsql stable parallel safe as $$
declare
  t text := rebac.tenant();
  age bigint := coalesce(rebac.setting('max_projection_age_ms'), '0')::bigint;
  cl rebac.closure_state;
  st rebac.principal_state;
  nodes text[];             -- the grant nodes this principal reads through
  eff timestamptz;          -- the oldest lookup behind this set: the principal's own, or any of its nodes'
  n_nodes integer := 0;
  node_unknown boolean := false;
  node_bad text;
begin
  if p is null or p = '' then
    raise exception 'rebac: no principal' using errcode = 'RB400';
  end if;
  if rebac.is_node(p) then
    raise exception 'rebac: % is a grant node, not a principal: nobody reads as one', p using errcode = 'RB400';
  end if;
  perform rebac.daemon_ok(t);
  select * into cl from rebac.closure_state;
  select * into st from rebac.principal_state where tenant = t and principal = p;
  if found then
    if st.state = 'retired' then return false; end if;
    if st.state = 'unavailable' then
      raise exception 'rebac: the projection of this principal is unavailable (%)', coalesce(st.reason, 'unknown')
        using errcode = 'RB503';
    end if;
    if st.state = 'projected' then
      -- The nodes this principal reads through. Each was looked up on its own, so the set is as old as the oldest of
      -- them and the principal's own lookup; a node that is unavailable (over its cap, or not looked up) fails closed.
      nodes := array_remove(rebac.holders_of(t, p), p);
      if cardinality(nodes) > 0 then
        select count(*), bool_or(ps.looked_up_at is null), min(ps.looked_up_at),
               min(ps.principal || ' (' || coalesce(ps.reason, 'unknown') || ')') filter (where ps.state <> 'projected')
          into n_nodes, node_unknown, eff, node_bad
        from rebac.principal_state ps
        where ps.tenant = t and ps.principal = any(nodes);
        if node_bad is not null then
          raise exception 'rebac: a grant node this principal reads through is unavailable: %', node_bad
            using errcode = 'RB503', hint = 'rebac_node: the node is re-projected by the daemon, or its cap raised';
        end if;
      end if;
      eff := case when st.looked_up_at is null or coalesce(node_unknown, false) then null
                  when n_nodes > 0 then least(st.looked_up_at, eff) else st.looked_up_at end;
      -- Freshness: the set reflects SpiceDB as of its lookup; one older than the bound, or of unknown age, is not read.
      if age > 0 and (eff is null or statement_timestamp() - eff > age * interval '1 millisecond') then
        raise exception 'rebac: the projection of this principal (or of a grant node it reads through) is older than % ms, or of unknown age', age
          using errcode = 'RB503',
                hint = 'rebac_not_fresh: the daemon''s sweep re-projects everyone; POST /lookup re-projects one now';
      end if;
      -- Watch: the gap (Watch restarted from head) and, with Watch required, the grace (rebac.watch_ok), against the
      -- oldest lookup behind the set.
      perform rebac.watch_ok(t, eff);
      if cl.changed_at > '-infinity' and (eff is null or eff < cl.changed_at) then
        raise exception 'rebac: this principal (or a grant node it reads through) was projected before the schema''s closure last changed'
          using errcode = 'RB503', hint = 'rebac_closure: it is re-projected by the rebuild, the sweep or POST /lookup';
      end if;
      if st.n_containers > 0 or n_nodes > 0 then return true; end if;
      if exists (select 1 from rebac.readable_empty e where e.tenant = t and e.principal = p
                   and e.checked_at > statement_timestamp()
                       - coalesce(rebac.setting('empty_ttl_ms'), '0')::bigint * interval '1 millisecond') then
        return false;
      end if;
    end if;
  end if;
  raise exception 'rebac: this principal has not been projected'
    using errcode = 'RB404', hint = 'ask the daemon (POST /lookup) to project it, then retry';
end $$;

-- The set. Inlined by the planner when used in FROM, so
--     where p.container in (select * from rebac.readable_set(:principal))
-- is a semi-join on rebac.readable's primary key. The principal is compared as the caller's own value, so the
-- planner estimates its breadth from ordinary statistics; the checks run once, in a gating filter. A scalar function
-- with a sub-select is never inlined, which is why the planner-shaped form is a set and not a boolean.
-- Guarantee: no row is ever returned without rebac.checked having passed. An answer that is empty for another reason
-- (nothing to fence) may return empty without evaluating it.
-- With grant nodes the set is rebac.readable's rows for the principal's HOLDERS (itself and its nodes, a short array
-- computed once in an InitPlan): still one table and one index, so a plan with the HNSW scan outside probes one index
-- per candidate row (`principal = ANY(holders) AND container = c`), as in 0.2. A container held both directly and
-- through a node, or through two nodes, appears more than once; `in` and `= any` are unaffected.
create or replace function rebac.readable_set_projection(p text) returns setof text
language sql stable parallel safe rows 1000 as $$
  select r.container from rebac.readable r
  where (select rebac.checked(p)) and r.tenant = (select rebac.tenant())
    and r.principal = any((select rebac.holders_of((select rebac.tenant()), p))::text[])
$$;

-- The set, narrowed by a list the caller resolved: an intersection, so the list can only narrow, never widen.
create or replace function rebac.readable_set_projection(p text, within text[]) returns setof text
language sql stable parallel safe rows 1000 as $$
  select r.container from rebac.readable r
  where (select rebac.checked(p)) and r.tenant = (select rebac.tenant())
    and r.principal = any((select rebac.holders_of((select rebac.tenant()), p))::text[])
    and r.container = any(within)
$$;

-- One check, one container: the principal is checked first, always. Evaluated row by row, so use readable_set to
-- filter a scan.
create or replace function rebac.readable_by_projection(p text, c text) returns boolean
language plpgsql stable parallel safe as $$
begin
  if not rebac.checked(p) then return false; end if;
  return exists (select 1 from rebac.readable r where r.tenant = rebac.tenant()
                   and r.principal = any((select rebac.holders_of(rebac.tenant(), p))::text[]) and r.container = c);
end $$;

-- How many containers a principal reads (checked like a read), for choosing the exact path or the ANN path: below
-- a few thousand candidate rows the exact path is both faster and complete (docs/planner.md). The sum over its
-- holders, read from rebac.principal_state: a container held through two of them counts twice.
create or replace function rebac.breadth_projection(p text) returns integer
language sql stable as $$
  select case when rebac.checked(p) then
    (select coalesce(sum(n_containers), 0)::integer from rebac.principal_state
     where tenant = rebac.tenant() and principal = any((select rebac.holders_of(rebac.tenant(), p))::text[])) else 0 end
$$;

-- The set's version, for caches keyed on it: a value that changes whenever the principal's rows, its memberships or
-- any of its nodes' rows change. With no node it is the principal's own counter, as in 0.2; with nodes it is a hash of
-- every holder's counter, because a sum stands still when a membership removed takes a node's count away.
create or replace function rebac.version_projection(p text) returns bigint
language sql stable as $$
  select case when count(*) filter (where principal <> p) = 0 then coalesce(max(version), 0)
              else hashtextextended(string_agg(principal || '=' || version, ',' order by principal collate "C"), 0) end
  from rebac.principal_state
  where tenant = rebac.tenant() and principal = any((select rebac.holders_of(rebac.tenant(), p))::text[])
$$;

-- What rebac.fenced_ids probes each candidate row with, for the projection: the principal's holders, a probe of
-- rebac.readable by holder and container, and whether the set comes in more than one run (one per holder), which the
-- index scan below would otherwise sort.
create or replace function rebac.fence_projection(p text) returns table (keys text[], probe text, runs boolean)
language sql stable as $$
  select h, 'select true from rebac.readable r where r.tenant = $4 and r.principal = any($2) and r.container = x.%I limit 1',
         cardinality(h) > 1
  from (select rebac.holders_of(rebac.tenant(), p) as h) x
$$;

-- The read functions are one-line wrappers over the bodies of the storage in use (`_projection` above, or another
-- storage's), so a statement is planned against one storage's body whole. Each stays an inlinable SQL function.
-- rebac.use_storage switches them, and this file applies the stored choice here and again at its end.

-- The storages installed: the projection, and each other storage by its HOOK, a function rebac.hook_<name>(text) owned
-- by the schema's owner. A storage is identified by code only the owner can create (no role the documented grants
-- make can create a function in this schema), never by a row another role could write: what a storage runs is what its
-- owner installed.
create or replace function rebac.storages() returns setof text
language sql stable as $$
  select 'projection'
  union all
  select substr(p.proname, 6) from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'rebac' and p.proname ~ '^hook_[a-z][a-z0-9_]*$' and p.proname <> 'hook_projection'
    and p.prokind = 'f' and p.proargtypes = '25'::oidvector and p.proowner = n.nspowner
  order by 1
$$;

-- Refuses a storage that is not installed, or whose six read bodies are not all there (and owned by the schema's owner),
-- naming what is missing.
create or replace function rebac.storage_installed(s text) returns void
language plpgsql stable as $$
declare missing text;
begin
  if s is null or not exists (select 1 from rebac.storages() x where x = s) then
    raise exception 'rebac: no storage named "%" is installed (installed: %)', s,
      (select string_agg(x, ', ' order by x collate "C") from rebac.storages() x) using errcode = 'RB422';
  end if;
  select string_agg(f, ', ' order by f) into missing
  from unnest(array['readable_set_%1$s(text)', 'readable_set_%1$s(text,text[])', 'readable_by_%1$s(text,text)',
                    'breadth_%1$s(text)', 'version_%1$s(text)', 'fence_%1$s(text)']) b,
       lateral (select format('rebac.' || b, s) as f) x
  where not exists (
    select 1 from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace
    where p.oid = to_regprocedure(f) and n.nspname = 'rebac' and p.proowner = n.nspowner);
  if missing is not null then
    raise exception 'rebac: storage "%" is installed but its SQL is not all there (missing %)', s, missing
      using errcode = 'RB422', hint = 'run the storage''s SQL file again';
  end if;
end $$;

-- Re-creates the read functions over storage `s`'s bodies. A body that does not exist yet (a re-run of this file
-- before the storage's own file, in an upgrade that adds one) leaves its wrapper failing every call until it does:
-- closed, never another storage's answer. rebac.use_storage asks for every body before it switches. The name is one
-- rebac.storages() lists, and is quoted as an identifier besides.
create or replace function rebac.apply_storage(s text) returns void
language plpgsql volatile set check_function_bodies = off as $$
begin
  if s is null or not exists (select 1 from rebac.storages() x where x = s) then
    perform rebac.storage_installed(s);   -- raises, naming what is installed
  end if;
  execute format($f$
    create or replace function rebac.readable_set(p text) returns setof text
    language sql stable parallel safe rows 1000 as $b$ select * from rebac.%1$I(p) $b$;
    create or replace function rebac.readable_set(p text, within text[]) returns setof text
    language sql stable parallel safe rows 1000 as $b$ select * from rebac.%1$I(p, within) $b$;
    create or replace function rebac.readable_by(p text, c text) returns boolean
    language sql stable parallel safe as $b$ select rebac.%2$I(p, c) $b$;
    create or replace function rebac.breadth(p text) returns integer
    language sql stable as $b$ select rebac.%3$I(p) $b$;
    create or replace function rebac.version(p text) returns bigint
    language sql stable as $b$ select rebac.%4$I(p) $b$;
    create or replace function rebac.fence(p text) returns table (keys text[], probe text, runs boolean)
    language sql stable as $b$ select * from rebac.%5$I(p) $b$;
  $f$, 'readable_set_' || s, 'readable_by_' || s, 'breadth_' || s, 'version_' || s, 'fence_' || s);
end $$;
revoke all on function rebac.apply_storage(text) from public;
-- `psql -f` runs this file statement by statement, so from here to its end, and for good if it stops on an error,
-- reads come from the storage in use, never from another.
select rebac.apply_storage(coalesce(rebac.setting('storage'), 'projection'));

-- Tell the storages that `event` happened: every installed storage's hook in name order, or only storage `target`'s.
-- A hook runs with the rights of whoever caused the event (the writer at commit, the daemon for Watch and the closure,
-- the owner running this file or rebac.use_storage), so it can do nothing its caller could not; a storage that must
-- reach tables the writer cannot (to narrow its index at commit) does that, and only that, in a SECURITY DEFINER
-- function of its own. A hook that raises fails the statement that caused the event, so a revocation's commit fails
-- rather than leave a storage wider than the projection. The events: 'reinstall' (this file is about to replace the
-- functions that call hooks), 'narrow' (a transaction that queued revocations commits: rebac.narrow_pending, before
-- it moves the transaction's mark, so a storage reads the same outbox rows past the same mark), 'watch_gap' (Watch
-- restarted from head, its position lost), 'watch_opening' (a stream opens, before it is caught up), 'closure_changed'
-- (the closure was invalidated), and 'serve' (rebac.use_storage is about to switch reads to it: it raises if it may
-- not serve). Every role may call it, as an older daemon's calls into this file do.
create or replace function rebac.storage_event(event text, target text default null) returns void
language plpgsql volatile as $$
declare
  s text;
  active text := coalesce(rebac.setting('storage'), 'projection');
begin
  -- Fail closed if the serving storage (or an explicit target) has lost its owner-owned hook: a revocation or Watch
  -- event may never succeed past a storage it cannot reach.
  if target is not null and target <> 'projection'
     and not exists (select 1 from rebac.storages() x where x = target) then
    raise exception 'rebac: storage "%"''s hook is gone', target
      using errcode = 'RB503', hint = 'run the storage''s SQL file again';
  end if;
  if target is null and active <> 'projection'
     and not exists (select 1 from rebac.storages() x where x = active) then
    raise exception 'rebac: storage "%"''s hook is gone', active
      using errcode = 'RB503', hint = 'run the storage''s SQL file again';
  end if;
  for s in select x from rebac.storages() x where x <> 'projection' and (target is null or x = target)
           order by x collate "C" loop
    execute format('select rebac.%I($1::text)', 'hook_' || s) using event;
  end loop;
end $$;

-- Switch the read functions to storage `s` and record it. The storage's hook is asked first ('serve') and may refuse.
-- Switching to the projection is always allowed: it is kept whichever storage serves.
create or replace function rebac.use_storage(s text) returns void
language plpgsql volatile as $$
begin
  perform rebac.storage_installed(s);
  perform rebac.storage_event('serve', s);
  perform rebac.apply_storage(s);
  insert into rebac.config (key, value) values ('storage', s) on conflict (key) do update set value = excluded.value;
end $$;
revoke all on function rebac.use_storage(text) from public;

-- Every holder of a principal with its version, spelt out: equal exactly when none of their rows or memberships has
-- changed. rebac.confirm compares it, so it is the counters themselves and not a hash of them. `nodes_only` leaves the
-- principal out: rebac.project reads that in the statement that subtracts the nodes' rows.
drop function if exists rebac.holders_state(text, text);
create or replace function rebac.holders_state(t text, p text, nodes_only boolean default false) returns text
language sql stable as $$
  select string_agg(principal || '=' || version, ',' order by principal collate "C")
  from rebac.principal_state
  where tenant = t and principal = any((select rebac.holders_of(t, p))::text[]) and not (nodes_only and principal = p)
$$;

-- The grant nodes a principal reads through that a read would refuse soon or now (unknown age, older than half the
-- freshness bound, from before the Watch gap or the closure's last change, or unavailable): `POST /lookup`
-- re-projects them with the principal.
create or replace function rebac.stale_nodes(t text, p text) returns setof text
language sql stable as $$
  select ps.principal from rebac.principal_state ps
  where ps.tenant = t and ps.principal = any((select rebac.holders_of(t, p))::text[]) and ps.principal <> p
    and (ps.state <> 'projected' or ps.looked_up_at is null
         or (coalesce(rebac.setting('max_projection_age_ms'), '0')::bigint > 0 and statement_timestamp() - ps.looked_up_at
             > rebac.setting('max_projection_age_ms')::bigint / 2 * interval '1 millisecond')
         or ps.looked_up_at < (select w.gap_at from rebac.watch_state w where w.scope = 'watch_applied')
         or ps.looked_up_at < (select c.changed_at from rebac.closure_state c))
$$;

-- Every container a principal's holders hold, unchecked: for operators (`rebacd verify`, tests), never for a fence.
create or replace function rebac.expanded(t text, p text) returns setof text
language sql stable as $$
  select distinct r.container from rebac.readable r
  where r.tenant = t and r.principal = any((select rebac.holders_of(t, p))::text[])
$$;

-- -------------------------------------------------------------------------------------------------------------------
-- Breadth-routed nearest neighbours.
-- -------------------------------------------------------------------------------------------------------------------

-- THE k NEAREST ROWS A PRINCIPAL MAY READ, by the path that is right for its breadth. A fenced HNSW scan of a narrow
-- reader walks to pgvector's scan limit and returns too few rows at low recall; an exact sort of a broad reader's rows
-- is slow. So: count the reader's candidate rows up to `exact_below_rows` (one index range scan, stopped there), and
-- below it sort them exactly (complete, recall 1.0); above it run the fenced HNSW scan with
-- hnsw.iterative_scan = relaxed_order (all k rows, approximate) and order the k it returns. `path` says which ran.
--   select id from rebac.fenced_ids('priya', 'passage', $1::vector, 20);
-- Fenced like every read (rebac.readable_set: RB400, RB404, RB503 as usual). Needs pgvector 0.8 or later for the ANN
-- path, and an index on `container_col` (with `tenant_col` first when given) for the count. `tenant_col` adds
-- `tenant_col = rebac.tenant()`, for a table holding several tenants' rows. `op` is a pgvector distance operator.
-- The threshold is rebac.config's `exact_below_rows` (5,000), or `exact_below` when given. Measured through this
-- function on the planner study's data (500,000 passages, 128 dimensions, k = 20, HNSW defaults, p50 of 20 queries):
-- exact took 4.9 / 8.3 / 11.9 / 14.2 / 20.9 ms at 500 / 2,000 / 4,000 / 5,000 / 10,000 candidate rows, ANN 85.7 /
-- 25.1 / 12.3 / 10.8 / 6.1 ms at recall 0.60 / 0.80 / 0.91 / 0.92 / 0.89. The crossover is 4,000 to 5,000 rows;
-- the 768-dimension study (docs/planner.md) crosses at about 5,000 too. Re-measure on your own data.
create or replace function rebac.fenced_ids(p text, tbl regclass, q anyelement, k integer,
                                            id_col text default 'id', container_col text default 'container',
                                            embedding_col text default 'embedding', tenant_col text default null,
                                            op text default '<=>', exact_below integer default null)
returns table (id text, distance float8, path text)
language plpgsql volatile as $$
declare
  prior text;
  thr integer := coalesce(exact_below, coalesce(rebac.setting('exact_below_rows'), '5000')::integer);
  arr text[];
  tenant_filter text := '';
  n bigint;
  ids text[];
  ds float8[];
  exact_sql text;
  fence record;
begin
  if op not in ('<=>', '<->', '<#>', '<+>') then
    raise exception 'rebac.fenced_ids: op is a pgvector distance operator (<=>, <->, <#>, <+>)' using errcode = 'RB422';
  end if;
  if tenant_col is not null then
    tenant_filter := format('%I = rebac.tenant() and ', tenant_col);
  end if;
  -- The set, checked (it raises rather than return empty by accident).
  -- A set read through several holders comes in one run per holder, and an unsorted array of thousands makes the
  -- index scan below sort it (measured 3x slower at 21,000): sort it here, in "C", the cheap order. One holder's
  -- rows come in index order already.
  select * into fence from rebac.fence(p);
  if fence.runs then
    arr := array(select c from rebac.readable_set(p) c order by c collate "C");
  else
    arr := array(select * from rebac.readable_set(p));
  end if;
  -- Checked first, so an unknown principal is RB404 whatever k is.
  if cardinality(arr) = 0 or k is null or k < 1 then return; end if;
  execute format('select count(*) from (select 1 from %s where %s%I = any($1) limit $2) x',
                 tbl, tenant_filter, container_col)
    into n using arr, thr::bigint + 1;
  -- Materialised, so the planner cannot hand the sort to the HNSW index (which would make it approximate again).
  exact_sql := format(
    'with c as materialized (select %I::text as i, (%I %s $1)::float8 as d from %s where %s%I = any($2))
     select c.i, c.d, ''exact''::text from c order by c.d limit $3',
    id_col, embedding_col, op, tbl, tenant_filter, container_col);
  if n <= thr then
    return query execute exact_sql using q, arr, k;
    return;
  end if;
  if coalesce((select string_to_array(extversion, '.')::int[] from pg_extension where extname = 'vector'),
              '{0}') < '{0,8}' then
    raise exception 'rebac.fenced_ids: the ANN path needs pgvector 0.8 or later (hnsw.iterative_scan)'
      using errcode = 'RB422', hint = 'without iterative scans a fenced HNSW scan silently returns fewer than k rows';
  end if;
  -- relaxed_order for this one query, then the caller's value back. Set here at run time, not as a function-level SET:
  -- a role that is not a superuser may not set a placeholder, which hnsw.iterative_scan is until pgvector's library is
  -- loaded, so a SET clause would refuse the install itself on hosted Postgres. Loading the library first makes it a
  -- real, user-settable parameter.
  execute (select format('select %L::%I.vector', '[1]', n.nspname)
           from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'vector');
  prior := current_setting('hnsw.iterative_scan');
  perform set_config('hnsw.iterative_scan', 'relaxed_order', true);
  -- relaxed_order returns the k rows slightly out of order: they are put back in order here. The fence is a probe per
  -- candidate row (a sub-select the planner cannot turn into a join), so the HNSW scan is always the outer loop: the
  -- `in` form lets the planner choose, and with grant nodes it cannot see a broad reader's breadth (docs/planner.md).
  -- The set was checked above (rebac.readable_set raised or returned rows); the probe is the storage's own
  -- (rebac.fence), its keys computed once.
  execute format(
    'select array_agg(s.i order by s.d), array_agg(s.d order by s.d) from (
       select x.%I::text as i, (x.%I %s $1)::float8 as d from %s x
       where %s(%s)
       order by x.%I %s $1 limit $3) s',
    id_col, embedding_col, op, tbl,
    case when tenant_col is null then '' else format('x.%I = rebac.tenant() and ', tenant_col) end,
    format(fence.probe, container_col), embedding_col, op)
    into ids, ds using q, fence.keys, k, rebac.tenant();
  perform set_config('hnsw.iterative_scan', prior, true);
  -- The reader has more than `thr` candidate rows, so fewer than k from the scan means it stopped short
  -- (hnsw.max_scan_tuples): never returned short, the exact path answers instead.
  if coalesce(cardinality(ids), 0) < k then
    return query execute exact_sql using q, arr, k;
    return;
  end if;
  return query select u.i, u.d, 'ann'::text from unnest(ids, ds) with ordinality u(i, d, o) order by u.o;
end $$;

-- -------------------------------------------------------------------------------------------------------------------
-- Projection writers (the daemon's entry points). Each takes the tenant explicitly; none clears another tenant.
-- -------------------------------------------------------------------------------------------------------------------

-- The containers a via relation's tuple reaches: those whose arrow (the via's `through`) points at its object.
create or replace function rebac.via_children(t text, resource text, relation text) returns setof text
language sql stable as $$
  select e.child from rebac.view_relation v
  join rebac.edge e on e.tenant = t and e.relation = v.through
   and e.parent = rebac.obj_type(resource) || ':' || rebac.strip(t, rebac.obj_id(resource))
  where v.kind = 'via' and v.resource_type = rebac.obj_type(resource) and v.relation = via_children.relation
$$;

-- The containers a mirrored grant to a subject set reaches: its container, or, for a grant through a via relation
-- (its object typed, 'workspace:w1'), the containers whose arrow points at that object.
create or replace function rebac.set_grant_containers(g rebac.set_grant) returns setof text
language sql stable as $$
  select g.container where strpos(g.container, ':') = 0
  union
  select e.child from rebac.view_relation v
  join rebac.edge e on e.tenant = g.tenant and e.relation = v.through and e.parent = g.container
  where strpos(g.container, ':') > 0 and v.kind = 'via' and v.relation = g.relation
    and v.resource_type = split_part(g.container, ':', 1)
$$;

-- The containers a pending (undelivered) revocation names for this principal, which no projection may include:
-- SpiceDB still holds the grant until the relay delivers the delete. Read BEFORE SpiceDB is asked; a delete delivered
-- after this read is also absent from the lookup that follows.
create or replace function rebac.pending_revoked(t text, p text) returns setof text
language sql stable as $$
  with recursive
  subj as (select rebac.subjects_of(t, p) as s),
  net as (  -- latest undelivered op per relationship in this tenant
    select distinct on (resource, relation, subject) op, resource, relation, subject
    from rebac.outbox where tenant = t and synced_at is null
    order by resource, relation, subject, seq desc
  ),
  deleted as (select * from net where op = 'delete'),
  seed as (
    -- a direct view relation of this principal's subjects
    select rebac.strip(t, rebac.obj_id(d.resource)) as c
    from deleted d join rebac.view_relation v
      on v.kind = 'direct' and v.relation = d.relation and v.resource_type = rebac.obj_type(d.resource)
    where d.subject in (select s from subj) and v.resource_type = rebac.setting('resource_type')
    union
    -- a via relation (e.g. workspace#admin): every container whose edge reaches it
    select e.child
    from deleted d join rebac.view_relation v
      on v.kind = 'via' and v.relation = d.relation and v.resource_type = rebac.obj_type(d.resource)
    join rebac.edge e on e.tenant = t and e.relation = v.through
      and e.parent = rebac.obj_type(d.resource) || ':' || rebac.strip(t, rebac.obj_id(d.resource))
    where d.subject in (select s from subj)
    union
    -- an arrow tuple, a grant to a subject set or a wildcard, being removed holds its container for everyone until delivered
    select rebac.strip(t, rebac.obj_id(d.resource))
    from deleted d join rebac.view_relation v
      on v.relation = d.relation and v.resource_type = rebac.obj_type(d.resource)
     and (v.kind = 'arrow' or (v.kind = 'direct' and (strpos(d.subject, '#') > 0 or rebac.obj_id(d.subject) = '*')))
    union
    -- a grant to a subject set through a via relation, likewise, for what it reaches
    select c from deleted d cross join lateral rebac.via_children(t, d.resource, d.relation) c
    where strpos(d.subject, '#') > 0
    union
    -- a membership of a subject set: whatever the set was granted
    select c.container
    from deleted d join rebac.view_relation v
      on v.kind = 'set' and v.relation = d.relation and v.resource_type = rebac.obj_type(d.resource)
    join rebac.set_grant g on g.tenant = t
      and g.subject_set = rebac.obj_type(d.resource) || ':' || rebac.strip(t, rebac.obj_id(d.resource)) || '#' || d.relation
    cross join lateral rebac.set_grant_containers(g) c(container)
    where d.subject in (select s from subj)
    union
    -- and everything its node holds
    select r.container
    from deleted d join rebac.view_relation v
      on v.kind = 'set' and v.relation = d.relation and v.resource_type = rebac.obj_type(d.resource)
    join rebac.readable r on r.tenant = t
      and r.principal = '#' || rebac.obj_type(d.resource) || ':' || rebac.strip(t, rebac.obj_id(d.resource)) || '#' || d.relation
    where d.subject in (select s from subj)
  ),
  closure as (  -- and everything under those through self-arrows (a space's shared files)
    select c from seed where c is not null
    union
    select e.child from closure k
    join rebac.edge e on e.tenant = t and e.parent = rebac.setting('resource_type') || ':' || k.c
    join rebac.view_relation v on v.kind = 'arrow' and v.relation = e.relation
      and v.target_type = rebac.setting('resource_type')
  )
  select c from closure
$$;

-- The grant nodes a pending (undelivered) membership revocation takes this principal out of. Read BEFORE SpiceDB is
-- asked, like pending_revoked: SpiceDB still answers the membership until the relay delivers its delete.
create or replace function rebac.pending_left_nodes(t text, p text) returns setof text
language sql stable as $$
  with net as (
    select distinct on (resource, relation, subject) op, resource, relation, subject
    from rebac.outbox where tenant = t and synced_at is null
    order by resource, relation, subject, seq desc
  )
  select distinct '#' || rebac.obj_type(d.resource) || ':' || rebac.strip(t, rebac.obj_id(d.resource)) || '#' || d.relation
  from net d join rebac.view_relation v
    on v.kind = 'set' and v.relation = d.relation and v.resource_type = rebac.obj_type(d.resource)
  where d.op = 'delete' and d.subject in (select rebac.subjects_of(t, p))
    and rebac.strip(t, rebac.obj_id(d.resource)) is not null
$$;

-- The containers a wildcard node may hold, from the local mirror: every container granted to `T:*` and everything
-- under those through self-arrows. A wildcard node's lookup runs as a stand-in subject (SpiceDB cannot look up a
-- wildcard), so its answer is intersected with this: a grant made to the stand-in itself never widens anyone.
create or replace function rebac.wildcard_closure(t text, node text) returns setof text
language sql stable as $$
  with recursive c(container) as (
    select g.container from rebac.set_grant g where g.tenant = t and g.subject_set = substr(node, 2)
    union
    select e.child from c join rebac.edge e on e.tenant = t and e.parent = rebac.setting('resource_type') || ':' || c.container
    join rebac.view_relation v on v.kind = 'arrow' and v.relation = e.relation and v.target_type = rebac.setting('resource_type')
  )
  select container from c
$$;

-- Replace a principal's projection with `containers`, minus pending revocations, at `token`. The caller holds the
-- principal's lock (rebac.lock_principal) from BEFORE its SpiceDB lookup. `target` is 'live' or 'shadow'.
-- `looked_up_at` is when that lookup BEGAN (the daemon reads it from this database's clock); a caller that passes
-- none asserts the set is current now.
-- Grant nodes (node_grants on, live). `p` may be a node ('#group:eng#member', '#user:*'), projected like a principal
-- under its own cap. For a principal, `nodes` is the subject-set nodes SpiceDB says it is a member of, from the same
-- lookup: they replace its memberships (minus pending membership revocations), and its own rows keep only what no node
-- it reads through already holds. That subtraction only saves space; a container held both ways is still read once.
-- `input_digest` is the daemon's SHA-256 of the lookup (`containers` and `nodes`), kept for rebac.confirm.
-- `subjects_seen` is what rebac.begin_refresh returned: if a subject was unlinked since, this writes nothing and returns
-- 0, and the refresh the unlink queued projects again.
drop function if exists rebac.project(text, text, text[], text, text);
drop function if exists rebac.project(text, text, text[], text, text, timestamptz);
drop function if exists rebac.project(text, text, text[], text, text, timestamptz, text[]);
drop function if exists rebac.project(text, text, text[], text, text, timestamptz, text[], bytea);
create or replace function rebac.project(t text, p text, containers text[], token text, target text default 'live',
                                         looked_up_at timestamptz default now(), nodes text[] default null,
                                         input_digest bytea default null, subjects_seen bigint default null)
returns integer
language plpgsql volatile as $$
declare
  is_node boolean := rebac.is_node(p);
  cap integer := case when is_node
                      then coalesce(rebac.setting('max_containers_per_node'), '1000000')::integer
                      else coalesce(rebac.setting('max_containers_per_principal'), '100000')::integer end;
  final text[];
  gone text[];
  held text[];
  n integer;
  n_in integer;          -- distinct containers the lookup named
  pure boolean;          -- the rows are a function of the lookup alone, so the same lookup may be confirmed
  subtracted text;       -- the nodes' versions in the snapshot their rows were subtracted in
begin
  perform rebac.checked_tenant(t);
  if target not in ('live', 'shadow') then
    raise exception 'rebac.project: target must be live or shadow' using errcode = 'RB422';
  end if;
  if exists (select 1 from rebac.principal_state where tenant = t and principal = p and state = 'retired') then
    if target = 'shadow' then
      delete from rebac.readable_shadow where tenant = t and principal = p;
    else
      delete from rebac.readable where tenant = t and principal = p;
      delete from rebac.node_member where tenant = t and principal = p;
    end if;
    return 0;
  end if;
  -- Locks the row, so an unlink still committing is waited for and then seen.
  if subjects_seen is not null and subjects_seen is distinct from
     (select s.subjects_version from rebac.principal_state s where s.tenant = t and s.principal = p for update) then
    return 0;
  end if;
  select coalesce(array_agg(distinct c) filter (where c not in (select rebac.pending_revoked(t, p))), '{}'),
         count(distinct c)
    into final, n_in
  from unnest(containers) c
  where c is not null;

  -- Shadow: every grant expanded per principal, no nodes, no cap, no state: the set alone, for comparison.
  if target = 'shadow' then
    delete from rebac.readable_shadow r where r.tenant = t and r.principal = p
      and not exists (select 1 from unnest(final) f(c) where f.c = r.container);
    insert into rebac.readable_shadow (tenant, principal, container)
    select t, p, c from unnest(final) c
    on conflict do nothing;
    return cardinality(final);
  end if;

  if is_node and rebac.obj_id(substr(p, 2)) = '*' then
    -- A wildcard node holds only what the mirror says is granted to the wildcard (its lookup ran as a stand-in).
    select coalesce(array_agg(c), '{}') into final
    from unnest(final) c where c in (select rebac.wildcard_closure(t, p));
  end if;
  -- Anything filtered out of the lookup (a pending revocation, the wildcard's mirror) depends on more than the lookup.
  pure := cardinality(final) = n_in
          and not exists (select 1 from unnest(nodes) x where x in (select rebac.pending_left_nodes(t, p)));
  if not is_node and nodes is not null and rebac.nodes_on() then
    delete from rebac.node_member m where m.tenant = t and m.principal = p
      and (m.node <> all(nodes) or m.node in (select rebac.pending_left_nodes(t, p)));
    insert into rebac.node_member (tenant, principal, node)
    select distinct t, p, x from unnest(nodes) x
    where rebac.is_node(x) and x not in (select rebac.pending_left_nodes(t, p))
    on conflict do nothing;
    held := array_remove(rebac.holders_of(t, p), p);
    if cardinality(held) > 0 then
      select coalesce(array_agg(c), '{}'), rebac.holders_state(t, p, nodes_only => true) into final, subtracted
      from unnest(final) c
      where not exists (select 1 from rebac.readable r
                        where r.tenant = t and r.principal = any(held) and r.container = c);
    end if;
  end if;
  n := cardinality(final);
  if n > cap then
    delete from rebac.readable where tenant = t and principal = p;
    -- Never truncated: a truncated set is a wrong fence. Unavailable until someone raises the cap.
    insert into rebac.principal_state (tenant, principal, state, reason, zedtoken, projected_at, n_containers, version)
    values (t, p, 'unavailable', 'over_cap', token, now(), 0, 1)
    on conflict (tenant, principal) do update
      set state = 'unavailable', reason = 'over_cap', zedtoken = excluded.zedtoken, projected_at = now(),
          n_containers = 0, version = rebac.principal_state.version + 1;
    return 0;
  end if;
  -- A diff, not a rewrite: only the containers that left are deleted and only the new ones inserted, so a refresh
  -- after a small change writes a small amount (no dead tuple, no index entry, no WAL for what stayed).
  with d as (
    delete from rebac.readable r where r.tenant = t and r.principal = p
      and not exists (select 1 from unnest(final) f(c) where f.c = r.container)
    returning r.container)
  select coalesce(array_agg(container), '{}') into gone from d;
  if n > 0 then
    insert into rebac.readable (tenant, principal, container) select t, p, c from unnest(final) c
    on conflict do nothing;
    delete from rebac.readable_empty where tenant = t and principal = p;
  else
    insert into rebac.readable_empty (tenant, principal, checked_at) values (t, p, now())
    on conflict (tenant, principal) do update set checked_at = now();
  end if;
  insert into rebac.principal_state (tenant, principal, state, reason, zedtoken, projected_at, n_containers, version,
                                     looked_up_at)
  values (t, p, 'projected', null, token, now(), n, 1, project.looked_up_at)
  on conflict (tenant, principal) do update
    set state = 'projected', reason = null, zedtoken = excluded.zedtoken, projected_at = now(),
        n_containers = excluded.n_containers, version = rebac.principal_state.version + 1,
        looked_up_at = excluded.looked_up_at;
  -- A node that shrank. Its members' own rows were subtracted against what it held, so one who also holds a lost
  -- container directly now reads narrower: the safe direction, restored here. Few containers: ask SpiceDB who views
  -- each (LookupSubjects); many: re-project the members.
  if is_node and cardinality(gone) > 0 then
    if cardinality(gone) <= 1000 or rebac.obj_id(substr(p, 2)) = '*' then
      insert into rebac.refresh_resource (tenant, resource, zedtoken, due_at, generation)
      select t, rebac.setting('resource_type') || ':' || rebac.prefix(t) || c, token, now(), 1 from unnest(gone) c
      on conflict (tenant, resource) do update
        set zedtoken = case when rebac.refresh_resource.zedtoken = '' or excluded.zedtoken = '' then ''
                            else excluded.zedtoken end,
            due_at = least(rebac.refresh_resource.due_at, now()),
            generation = rebac.refresh_resource.generation + 1;
    else
      perform rebac.enqueue_refresh(t, m.principal, 1::smallint, token)
      from rebac.node_member m where m.tenant = t and m.node = p;
    end if;
  end if;
  -- One statement, so the versions stored are the ones compared: a node refreshed since the subtraction leaves no
  -- digest, and the next lookup is projected again rather than confirmed.
  update rebac.principal_state s
  set digest = case when pure and (subtracted is null or subtracted = rebac.holders_state(t, p, nodes_only => true))
                    then input_digest end,
      digest_holders = rebac.holders_state(t, p)
  where s.tenant = t and s.principal = p;
  return n;
end $$;

-- The daemon's lookup for a principal came back with the digest its set was projected from, so projecting it again
-- would write nothing. Unless something has changed the set since (any narrowing, or a refresh of one of its nodes,
-- moves a holder's version), only the lookup's time and token move: no row of rebac.readable is touched and the
-- version stays, so caches keyed on it stay warm. Returns the principal's row count, or NULL when the caller must
-- project. Called under the principal's lock, like rebac.project.
create or replace function rebac.confirm(t text, p text, input_digest bytea, token text, looked_up_at timestamptz)
returns integer
language plpgsql volatile as $$
declare n integer;
begin
  update rebac.principal_state s
  set zedtoken = token, projected_at = now(), looked_up_at = confirm.looked_up_at
  where s.tenant = t and s.principal = p and s.state = 'projected'
    and s.digest = input_digest and s.digest_holders = rebac.holders_state(t, p)
  returning s.n_containers into n;
  if n = 0 then
    -- "Nothing" is believed for empty_ttl_ms from the lookup that said so: this one.
    insert into rebac.readable_empty (tenant, principal, checked_at) values (t, p, now())
    on conflict (tenant, principal) do update set checked_at = now();
  end if;
  return n;
end $$;

-- Mark a principal as unreadable for now (the store could not be asked on a first read). Never an empty set.
create or replace function rebac.mark_unavailable(t text, p text, why text) returns void
language sql volatile as $$
  insert into rebac.principal_state (tenant, principal, state, reason)
  values (t, p, 'unavailable', why)
  on conflict (tenant, principal) do update set state = 'unavailable', reason = excluded.reason
  where rebac.principal_state.state <> 'retired'
$$;

-- Retire a principal: it reads nothing from now on, whatever SpiceDB holds, until rebac.unretire.
create or replace function rebac.retire(t text, p text) returns void
language plpgsql volatile as $$
begin
  perform rebac.checked_tenant(t);
  perform rebac.lock_principal(t, p);
  delete from rebac.readable where tenant = t and principal = p;
  delete from rebac.readable_empty where tenant = t and principal = p;
  delete from rebac.node_member where tenant = t and principal = p;
  insert into rebac.principal_state (tenant, principal, state, reason, version)
  values (t, p, 'retired', null, 1)
  on conflict (tenant, principal) do update
    set state = 'retired', reason = null, n_containers = 0, version = rebac.principal_state.version + 1;
end $$;

create or replace function rebac.unretire(t text, p text) returns void
language sql volatile as $$
  update rebac.principal_state set state = 'pending', version = version + 1
  where tenant = t and principal = p and state = 'retired';
  insert into rebac.refresh (tenant, principal, priority) values (t, p, 0)
  on conflict (tenant, principal) do update set priority = least(rebac.refresh.priority, 0), due_at = now()
$$;

-- -------------------------------------------------------------------------------------------------------------------
-- The write side: rebac.write and revocation-first narrowing.
-- -------------------------------------------------------------------------------------------------------------------

-- Mirror a touched arrow tuple into rebac.edge, and a touched grant to a subject set into rebac.set_grant, so narrowing
-- never needs SpiceDB. A delete keeps its mirror row until narrowing has used it; narrow_seqs removes it.
create or replace function rebac.mirror(t text, op text, resource text, relation text, subject text) returns void
language plpgsql volatile as $$
begin
  if op <> 'touch' then return; end if;
  -- A grant to a subject set through a VIA relation (workspace#admin@group:ops#member) is mirrored with its object
  -- typed ('workspace:w1'), so a member's leaving narrows what sits under that object at commit.
  if strpos(subject, '#') > 0 and rebac.obj_type(resource) <> rebac.setting('resource_type')
     and exists (select 1 from rebac.view_relation vr where vr.resource_type = rebac.obj_type(resource)
                   and vr.relation = mirror.relation and vr.kind = 'via') then
    insert into rebac.set_grant (tenant, container, relation, subject_set)
    values (t, rebac.obj_type(resource) || ':' || rebac.strip(t, rebac.obj_id(resource)), mirror.relation,
            rebac.set_ref(t, subject))
    on conflict do nothing;
  end if;
  if rebac.obj_type(resource) <> rebac.setting('resource_type') then return; end if;
  if exists (select 1 from rebac.view_relation vr where vr.resource_type = rebac.obj_type(resource)
               and vr.relation = mirror.relation and vr.kind = 'arrow') then
    insert into rebac.edge (tenant, child, relation, parent)
    values (t, rebac.strip(t, rebac.obj_id(resource)), mirror.relation,
            rebac.obj_type(subject) || ':' || rebac.strip(t, rebac.obj_id(subject)))
    on conflict do nothing;
  end if;
  if (strpos(subject, '#') > 0 or rebac.obj_id(subject) = '*')
     and exists (select 1 from rebac.view_relation vr where vr.resource_type = rebac.obj_type(resource)
                   and vr.relation = mirror.relation and vr.kind = 'direct') then
    -- A wildcard grant is mirrored as its subject, 'user:*': it bounds what a wildcard node may hold.
    insert into rebac.set_grant (tenant, container, relation, subject_set)
    values (t, rebac.strip(t, rebac.obj_id(resource)), mirror.relation,
            case when rebac.obj_id(subject) = '*' then subject else rebac.set_ref(t, subject) end)
    on conflict do nothing;
  end if;
end $$;

-- Queue one relationship write in the caller's transaction. Arrow tuples and grants to a subject set or a wildcard
-- are mirrored at once (rebac.mirror), so narrowing never needs SpiceDB. A reference whose id does not carry this tenant's prefix is refused.
create or replace function rebac.write(op text, resource text, relation text, subject text) returns bigint
language plpgsql volatile as $$
declare
  t text := rebac.tenant();
  new_seq bigint;
begin
  if op not in ('touch', 'delete') then
    raise exception 'rebac.write: op must be touch or delete' using errcode = 'RB422';
  end if;
  if strpos(resource, ':') = 0 or strpos(subject, ':') = 0 or relation = '' or strpos(resource, '#') > 0 then
    raise exception 'rebac.write: references are type:id (a subject may add #relation, a resource may not)'
      using errcode = 'RB422';
  end if;
  if rebac.strip(t, rebac.obj_id(resource)) is null
     or (rebac.strip(t, split_part(rebac.obj_id(subject), '#', 1)) is null and rebac.obj_id(subject) <> '*') then
    raise exception 'rebac.write: a reference does not carry this tenant''s prefix' using errcode = 'RB422';
  end if;
  -- A revocation is narrowed at commit by deleting rows that a refresh may have committed a moment earlier. Under
  -- REPEATABLE READ or SERIALIZABLE that delete reads the transaction's first snapshot and cannot see such a row, so
  -- it would commit un-narrowed: refused, never weakened.
  if op = 'delete' and current_setting('transaction_isolation') <> 'read committed'
     and exists (select 1 from rebac.view_relation vr
                 where vr.resource_type = rebac.obj_type(resource) and vr.relation = write.relation) then
    raise exception 'rebac.write: a revocation must commit under READ COMMITTED (this transaction is %)',
      current_setting('transaction_isolation')
      using errcode = 'RB422', hint = 'write revocations in a READ COMMITTED transaction (the Postgres default)';
  end if;
  insert into rebac.outbox (tenant, op, resource, relation, subject)
  values (t, op, resource, relation, subject) returning outbox.seq into new_seq;

  perform rebac.mirror(t, op, resource, relation, subject);
  return new_seq;
end $$;

-- What these outbox rows amount to: the latest operation on each relationship among them.
create or replace function rebac.net_ops(seqs bigint[])
returns table (tenant text, op text, resource text, relation text, subject text)
language sql stable as $$
  select distinct on (o.resource, o.relation, o.subject) o.tenant, o.op, o.resource, o.relation, o.subject
  from rebac.outbox o where o.seq = any(seqs)
  order by o.resource, o.relation, o.subject, o.seq desc
$$;

-- Narrow every revocation among these outbox rows (net per relationship, latest seq wins), under the lock order above.
-- Returns the number of projection rows removed. The commit trigger calls it with this transaction's rows and
-- `hold_tenants` true; the relay calls it again with the rows it claims and `hold_tenants` false, which is a no-op when
-- the writing transaction already narrowed, and the safety net when it did not. (The relay's rows are committed, so a
-- refresh reads them as pending and needs no tenant lock to be kept from regrowing them; and the relay holds its
-- transaction across SpiceDB writes, which must not stall every refresh of a tenant.)
--
-- The steps, in order. The lock order is the file's: tenants (sorted) before principals (sorted), every wait bounded
-- by narrow_lock_timeout_ms, so a narrowing and a refresh can never wait on each other.
--   1. Holders: the containers whose every holder loses them (an arrow, a set grant or a wildcard grant removed).
--   2. Lock tenants exclusively, for those containers only (commit path only): every refresh in flight has committed.
--   3. Pairs: who loses what, by name (direct, via and membership revocations), plus every holder of step 1's
--      containers, read now under the tenant lock. MEMBERS: the set memberships removed.
--   4. Closure: whatever lies under a lost container through self-arrows, and members' own copies of what a node lost.
--   5. Mirrors: removed arrows and set grants leave rebac.edge and rebac.set_grant.
--   6. Lock principals (and grant nodes), each exclusively: a lookup in flight finishes before the delete below.
--   7. Own rows: a member leaving a set loses the rows it stored of what the set holds, read under its lock.
--   8. Apply: delete the pairs, record them on the outbox rows, drop the memberships, bump versions, mark "nothing",
--      call the narrow hooks, notify.
drop function if exists rebac.narrow_seqs(bigint[]);
create or replace function rebac.narrow_seqs(seqs bigint[], hold_tenants boolean default true) returns integer
language plpgsql volatile as $$
declare
  removed integer := 0;
  rec_p record;
  rec_h record;
  root text := rebac.setting('resource_type');
  prior text := current_setting('lock_timeout');
begin
  if seqs is null or cardinality(seqs) = 0 then return 0; end if;
  if current_setting('transaction_isolation') <> 'read committed' and exists (
       select 1 from rebac.outbox o join rebac.view_relation v
         on v.resource_type = rebac.obj_type(o.resource) and v.relation = o.relation
       where o.seq = any(seqs) and o.op = 'delete') then
    raise exception 'rebac: a revocation must be narrowed under READ COMMITTED (this transaction is %)',
      current_setting('transaction_isolation') using errcode = 'RB422';
  end if;
  create temp table if not exists rebac_narrow_pairs (tenant text, principal text, container text)
    on commit drop;
  truncate rebac_narrow_pairs;
  create temp table if not exists rebac_narrow_holders (tenant text, container text) on commit drop;
  truncate rebac_narrow_holders;
  -- Memberships removed: (tenant, principal, node). Their node_member rows go, under the principal's lock.
  create temp table if not exists rebac_narrow_members (tenant text, principal text, node text) on commit drop;
  truncate rebac_narrow_members;

  -- 1. Holders. An arrow, a grant to a subject set or a wildcard, removed: everyone who holds the container loses it.
  -- Who holds it is read only AFTER the tenant is held exclusively (step 3).
  insert into rebac_narrow_holders (tenant, container)
  with net as (select * from rebac.net_ops(seqs))
  select distinct d.tenant, rebac.strip(d.tenant, rebac.obj_id(d.resource))
  from net d join rebac.view_relation v
    on v.resource_type = rebac.obj_type(d.resource) and v.relation = d.relation
   and (v.kind = 'arrow' or (v.kind = 'direct' and (strpos(d.subject, '#') > 0 or rebac.obj_id(d.subject) = '*')))
  where d.op = 'delete' and v.resource_type = root
  union
  -- a grant to a subject set through a via relation: every holder of what it reaches (rows from before the set's node
  -- was projected, or 0.2's, hold it under the members' own names)
  select distinct d.tenant, c
  from net d cross join lateral rebac.via_children(d.tenant, d.resource, d.relation) c
  where d.op = 'delete' and strpos(d.subject, '#') > 0;

  -- 2. Lock tenants.
  perform set_config('lock_timeout', rebac.setting('narrow_lock_timeout_ms') || 'ms', true);
  if hold_tenants then
    for rec_p in select distinct tenant from rebac_narrow_holders order by tenant loop
      perform rebac.lock_tenant(rec_p.tenant, true);
    end loop;
  end if;
  perform set_config('lock_timeout', prior, true);

  -- 3. Pairs, by name, and every holder of step 1's containers.
  with net as (select * from rebac.net_ops(seqs)),
  del as (select * from net where op = 'delete'),
  -- a direct view relation whose subject holds no OTHER view relation by the outbox's net state (a demotion
  -- from editor to member is not a revocation). Only rows SpiceDB holds or will count: a quarantined one (error
  -- set) was refused and grants nothing.
  direct as (
    select d.tenant, d.resource, d.subject
    from del d join rebac.view_relation v
      on v.kind = 'direct' and v.resource_type = rebac.obj_type(d.resource) and v.relation = d.relation
    where v.resource_type = root
      and not exists (
        select 1 from rebac.view_relation o
        cross join lateral (
          select x.op from rebac.outbox x
          where x.tenant = d.tenant and x.resource = d.resource and x.relation = o.relation
            and x.subject = d.subject and x.error is null
          order by x.seq desc limit 1) latest
        where o.kind = 'direct' and o.resource_type = v.resource_type and o.relation <> d.relation
          and latest.op = 'touch')
  ),
  via as (
    select d.tenant, d.subject, e.child as container
    from del d join rebac.view_relation v
      on v.kind = 'via' and v.resource_type = rebac.obj_type(d.resource) and v.relation = d.relation
    join rebac.edge e on e.tenant = d.tenant and e.relation = v.through
      and e.parent = rebac.obj_type(d.resource) || ':' || rebac.strip(d.tenant, rebac.obj_id(d.resource))
  )
  insert into rebac_narrow_pairs (tenant, principal, container)
  select x.tenant, p, rebac.strip(x.tenant, rebac.obj_id(x.resource))
  from direct x cross join lateral rebac.principals_of(x.tenant, x.subject) p
  union
  select x.tenant, p, x.container
  from via x cross join lateral rebac.principals_of(x.tenant, x.subject) p
  union
  -- a new statement, so a new snapshot: it sees every refresh that committed while the tenant lock was awaited
  select r.tenant, r.principal, r.container
  from rebac_narrow_holders a join rebac.readable r on r.tenant = a.tenant and r.container = a.container;

  -- 3. Members: the set memberships removed.
  insert into rebac_narrow_members (tenant, principal, node)
  with net as (select * from rebac.net_ops(seqs))
  select distinct d.tenant, p,
         '#' || rebac.obj_type(d.resource) || ':' || rebac.strip(d.tenant, rebac.obj_id(d.resource)) || '#' || d.relation
  from net d join rebac.view_relation v
    on v.kind = 'set' and v.resource_type = rebac.obj_type(d.resource) and v.relation = d.relation
  cross join lateral rebac.principals_of(d.tenant, d.subject) p
  where d.op = 'delete' and rebac.strip(d.tenant, rebac.obj_id(d.resource)) is not null;

  -- 4. Closure. Everything under a lost container through self-arrows goes with it (a space's shared files).
  with recursive closure(tenant, principal, container) as (
    select tenant, principal, container from rebac_narrow_pairs
    union
    select k.tenant, k.principal, e.child
    from closure k
    join rebac.edge e on e.tenant = k.tenant and e.parent = root || ':' || k.container
    join rebac.view_relation v on v.kind = 'arrow' and v.relation = e.relation and v.target_type = root
  )
  insert into rebac_narrow_pairs select * from closure
  except select * from rebac_narrow_pairs;

  -- A node that loses a container: so does every member's own copy of it (and, through the closure above, of
  -- anything under it). Such a copy is a row its member stored before the node held it; it is read through the node
  -- and must not outlive the node's. A wildcard node's members are everyone; a set node's, its node_member rows.
  insert into rebac_narrow_pairs
  select r.tenant, r.principal, r.container
  from (select distinct tenant, principal, container from rebac_narrow_pairs where rebac.is_node(principal)) n
  join rebac.readable r on r.tenant = n.tenant and r.container = n.container and not rebac.is_node(r.principal)
  where rebac.obj_id(substr(n.principal, 2)) = '*'
     or exists (select 1 from rebac.node_member m where m.tenant = r.tenant and m.principal = r.principal
                  and m.node = n.principal)
  except select * from rebac_narrow_pairs;

  -- 5. Mirrors. Removed arrows leave the edge table now that narrowing has used them.
  delete from rebac.edge e using rebac.net_ops(seqs) n
  where n.op = 'delete' and e.tenant = n.tenant and e.relation = n.relation
    and e.child = rebac.strip(n.tenant, rebac.obj_id(n.resource))
    and e.parent = rebac.obj_type(n.subject) || ':' || rebac.strip(n.tenant, rebac.obj_id(n.subject));

  -- Removed grants to a subject set leave the set_grant table likewise.
  delete from rebac.set_grant g using rebac.net_ops(seqs) n
  where n.op = 'delete' and (strpos(n.subject, '#') > 0 or rebac.obj_id(n.subject) = '*')
    and g.tenant = n.tenant and g.relation = n.relation
    and g.container = case when rebac.obj_type(n.resource) = root then rebac.strip(n.tenant, rebac.obj_id(n.resource))
                           else rebac.obj_type(n.resource) || ':' || rebac.strip(n.tenant, rebac.obj_id(n.resource)) end
    and g.subject_set = case when rebac.obj_id(n.subject) = '*' then n.subject else rebac.set_ref(n.tenant, n.subject) end;

  if not exists (select 1 from rebac_narrow_pairs) and not exists (select 1 from rebac_narrow_members) then
    return 0;
  end if;

  -- 6. Lock principals. A lookup that began before this revocation may be in flight under the principal's lock: wait
  -- for it, so it cannot write the grant back afterwards. Sorted, and bounded, so this cannot deadlock against the
  -- daemon. A grant node is locked here like a principal.
  perform set_config('lock_timeout', rebac.setting('narrow_lock_timeout_ms') || 'ms', true);
  for rec_p in select tenant, principal from rebac_narrow_pairs union select tenant, principal from rebac_narrow_members
               order by tenant, principal loop
    if hold_tenants then
      perform rebac.lock_principal(rec_p.tenant, rec_p.principal);
    else
      -- The relay's re-narrowing only removes rows, so it takes no tenant lock at all: it must never hold up an
      -- arrow or set-grant revocation while its transaction waits on SpiceDB.
      perform rebac.lock_principal_only(rec_p.tenant, rec_p.principal);
    end if;
  end loop;
  perform set_config('lock_timeout', prior, true);

  -- 7. Own rows. A MEMBER WHO LEAVES A SET loses their OWN rows of what the set holds, or of anything under it through
  -- self-arrows: rows written before the node was projected, or before it learned of a child, or by 0.2. Read now,
  -- under the member's lock, so a refresh in flight has committed. Each own row is walked UP its parents and goes if
  -- it or an ancestor is the node's or mirrored for the set; reading through the node ends with its membership row.
  insert into rebac_narrow_pairs (tenant, principal, container)
  select a.tenant, a.principal, a.orig
  from (
    with recursive up(tenant, principal, node, orig, cur) as (
      select m.tenant, m.principal, m.node, r.container, r.container
      from rebac_narrow_members m join rebac.readable r on r.tenant = m.tenant and r.principal = m.principal
      union
      select u.tenant, u.principal, u.node, u.orig,
             case when starts_with(e.parent, root || ':') then substr(e.parent, length(root) + 2) else e.parent end
      from up u join rebac.edge e on e.tenant = u.tenant and e.child = u.cur
      join rebac.view_relation v on v.kind = 'arrow' and v.relation = e.relation and v.resource_type = root
      where strpos(u.cur, ':') = 0   -- an arrow to another type is one hop: its object ('workspace:w1') ends the walk
    )
    select * from up) a
  where exists (select 1 from rebac.set_grant g where g.tenant = a.tenant and g.subject_set = substr(a.node, 2)
                  and g.container = a.cur)
     or exists (select 1 from rebac.readable n where n.tenant = a.tenant and n.principal = a.node
                  and n.container = a.cur)
  except select * from rebac_narrow_pairs;

  -- 8. Apply.
  delete from rebac.readable r using rebac_narrow_pairs n
  where r.tenant = n.tenant and r.principal = n.principal and r.container = n.container;
  get diagnostics removed = row_count;
  -- Remembered on the revocations themselves, for the refreshes their delivery queues (rebac.queue_refreshes).
  update rebac.outbox o set narrowed = array(select distinct x from unnest(coalesce(o.narrowed, '{}') || n.ps) x)
  from (select tenant, array_agg(distinct principal) as ps from rebac_narrow_pairs group by tenant) n
  where o.seq = any(seqs) and o.op = 'delete' and o.tenant = n.tenant;
  update rebac.outbox o
  set narrowed_containers = array(select distinct x from unnest(coalesce(o.narrowed_containers, '{}') || n.cs) x)
  from (select tenant, array_agg(distinct container) as cs from rebac_narrow_pairs where rebac.is_node(principal)
        group by tenant) n
  where o.seq = any(seqs) and o.op = 'delete' and o.tenant = n.tenant;
  delete from rebac.node_member m using rebac_narrow_members n
  where m.tenant = n.tenant and m.principal = n.principal and m.node = n.node;

  update rebac.principal_state s set version = s.version + 1,
    n_containers = (select count(*) from rebac.readable r where r.tenant = s.tenant and r.principal = s.principal)
  from (select tenant, principal from rebac_narrow_pairs union select tenant, principal from rebac_narrow_members) n
  where s.tenant = n.tenant and s.principal = n.principal;
  -- Narrowed to nothing is a known answer, "nothing", not "never asked".
  insert into rebac.readable_empty (tenant, principal, checked_at)
  select s.tenant, s.principal, now() from rebac.principal_state s
  join (select distinct tenant, principal from rebac_narrow_pairs) n
    on s.tenant = n.tenant and s.principal = n.principal
  where s.n_containers = 0 and s.state = 'projected'
  on conflict (tenant, principal) do update set checked_at = now();

  for rec_h in
    select h.fn, n.nspname, p.proname, p.proowner, p.prokind, p.provariadic, p.proargtypes, rn.nspowner
    from rebac.narrow_hook h
    left join pg_catalog.pg_proc p on p.oid = h.fn
    left join pg_catalog.pg_namespace n on n.oid = p.pronamespace
    cross join (select nspowner from pg_catalog.pg_namespace where nspname = 'rebac') rn
  loop
    if rec_h.proname is null or rec_h.proowner <> rec_h.nspowner
       or rec_h.prokind <> 'f' or rec_h.provariadic <> 0
       or rec_h.proargtypes <> '25 1009'::oidvector then
      raise exception 'rebac: narrow_hook "%" is missing, not (text, text[]), or not owned by schema rebac''s owner',
        rec_h.fn using errcode = '42501';
    end if;
    -- A membership removed narrows what its node holds, for that member.
    for rec_p in select x.tenant, array_agg(distinct x.container) as containers from (
                   select tenant, container from rebac_narrow_pairs
                   union select m.tenant, r.container from rebac_narrow_members m
                   join rebac.readable r on r.tenant = m.tenant and r.principal = m.node) x
                 group by x.tenant loop
      execute format('select %I.%I($1::text, $2::text[])', rec_h.nspname, rec_h.proname)
        using rec_p.tenant, rec_p.containers;
    end loop;
  end loop;
  perform pg_notify('rebac_narrowed', '');
  return removed;
end $$;

-- Narrow every revocation THIS transaction queued, once. Called by the deferred trigger at commit; calling it earlier
-- is allowed, and the trigger then skips what is done.
create or replace function rebac.narrow_pending() returns integer
language plpgsql volatile as $$
declare
  upto bigint := coalesce(nullif(current_setting('rebac._narrowed_upto', true), ''), '0')::bigint;
  seqs bigint[];
begin
  select array_agg(seq order by seq) into seqs
  from rebac.outbox where committed_xid = pg_current_xact_id() and seq > upto;
  if seqs is null then return 0; end if;
  perform rebac.storage_event('narrow');
  perform set_config('rebac._narrowed_upto', seqs[cardinality(seqs)]::text, true);
  return rebac.narrow_seqs(seqs);
end $$;

create or replace function rebac.narrow_trigger() returns trigger
language plpgsql as $$
begin
  if new.seq > coalesce(nullif(current_setting('rebac._narrowed_upto', true), ''), '0')::bigint then
    perform rebac.narrow_pending();
  end if;
  return null;
end $$;

-- The trigger narrows at commit whatever the caller does or forgets. It is not a defence against the writer itself: a
-- role that may write relationships can also set rebac._narrowed_upto or edit the outbox (docs/guarantees.md).
drop trigger if exists rebac_outbox_narrow on rebac.outbox;
create constraint trigger rebac_outbox_narrow
  after insert on rebac.outbox deferrable initially deferred
  for each row execute function rebac.narrow_trigger();

-- Wake the relay when a transaction commits outbox rows.
create or replace function rebac.notify_outbox() returns trigger
language plpgsql as $$
begin
  perform pg_notify('rebac_outbox', '');
  return null;
end $$;
drop trigger if exists rebac_outbox_notify on rebac.outbox;
create trigger rebac_outbox_notify after insert on rebac.outbox
  for each statement execute function rebac.notify_outbox();

-- -------------------------------------------------------------------------------------------------------------------
-- Status and RLS.
-- -------------------------------------------------------------------------------------------------------------------

-- What an operator watches. heartbeat_age_ms and stale are LIVENESS; oldest_lookup_ms and unfresh_principals are
-- Freshness (the read bound); relay_lag_ms and watch_age_ms are reported only (a slow relay only delays grants, and a
-- Watch that is not applying stops the heartbeat, which is what fails reads closed).
drop function if exists rebac.status();
create or replace function rebac.status() returns table (
  heartbeat_age_ms bigint, stale boolean, pending_outbox bigint, quarantined bigint, refresh_queue bigint,
  external_writes bigint, unavailable_principals bigint, relay_lag_ms bigint, watch_age_ms bigint,
  oldest_lookup_ms bigint, unfresh_principals bigint)
language sql stable as $$
  select
    (extract(epoch from (statement_timestamp() - (select max(heartbeat_at) from rebac.watch_state))) * 1000)::bigint,
    coalesce((select max(heartbeat_at) from rebac.watch_state) is null
      or statement_timestamp() - (select max(heartbeat_at) from rebac.watch_state)
         > rebac.setting('max_staleness_ms')::bigint * interval '1 millisecond', true)
      and rebac.setting('max_staleness_ms')::bigint > 0,
    (select count(*) from rebac.outbox where synced_at is null),
    (select count(*) from rebac.outbox where error is not null),
    (select count(*) from rebac.refresh),
    (select coalesce(sum(external_writes), 0)::bigint from rebac.watch_state),
    (select count(*) from rebac.principal_state where state = 'unavailable'),
    (select (extract(epoch from (statement_timestamp() - min(created_at))) * 1000)::bigint
     from rebac.outbox where synced_at is null),
    (select (extract(epoch from (statement_timestamp() - max(watched_at))) * 1000)::bigint from rebac.watch_state),
    (select (extract(epoch from (statement_timestamp() - min(looked_up_at))) * 1000)::bigint
     from rebac.principal_state where state = 'projected'),
    (select count(*) from rebac.principal_state where state = 'projected'
       and coalesce(rebac.setting('max_projection_age_ms'), '0')::bigint > 0
       and (looked_up_at is null or statement_timestamp() - looked_up_at
            > rebac.setting('max_projection_age_ms')::bigint * interval '1 millisecond'))
$$;

-- Freshness per tenant: the oldest lookup among its projected principals is the time through which the WHOLE tenant
-- reflects SpiceDB (a sweep's completion, in effect: it re-projects everyone). Counts only.
create or replace function rebac.freshness() returns table (
  tenant text, principals bigint, oldest_lookup_at timestamptz, unknown bigint, unfresh bigint, refresh_queue bigint,
  relay_oldest_pending timestamptz)
language sql stable as $$
  select s.tenant, count(*), min(s.looked_up_at), count(*) filter (where s.looked_up_at is null),
    count(*) filter (where coalesce(rebac.setting('max_projection_age_ms'), '0')::bigint > 0
      and (s.looked_up_at is null or statement_timestamp() - s.looked_up_at
           > rebac.setting('max_projection_age_ms')::bigint * interval '1 millisecond')),
    (select count(*) from rebac.refresh r where r.tenant = s.tenant),
    (select min(o.created_at) from rebac.outbox o where o.tenant = s.tenant and o.synced_at is null)
  from rebac.principal_state s where s.state = 'projected'
  group by s.tenant
$$;

-- The principal, bound by a trusted role. `rebac.principal` is an ordinary setting: any role that can run SQL can set
-- it to anyone. Where a role that is NOT trusted can query a fenced table (an analyst, a BI tool, SQL an agent wrote),
-- bind the principal instead with rebac.set_principal, which only roles granted EXECUTE can call, and fence with
-- `principal_source => 'session'`. The binding is held in a table no other role can write, keyed by this backend and
-- this transaction, so it ends with the transaction.
create unlogged table if not exists rebac.session_principal (
  pid       integer not null,
  xact      xid8 not null,
  tenant    text not null,
  principal text not null,
  primary key (pid, xact)
);
revoke all on rebac.session_principal from public;

create or replace function rebac.set_principal(t text, p text) returns void
language plpgsql volatile security definer set search_path = pg_catalog, pg_temp as $$
begin
  if t is null or t = '' or p is null or p = '' then
    raise exception 'rebac.set_principal: a tenant and a principal are required' using errcode = 'RB400';
  end if;
  delete from rebac.session_principal where pid = pg_backend_pid();
  insert into rebac.session_principal (pid, xact, tenant, principal)
  values (pg_backend_pid(), pg_current_xact_id(), t, p);
  perform set_config('rebac.tenant', t, true);
end $$;
revoke all on function rebac.set_principal(text, text) from public;

-- The bound principal's readable set, for a policy. Runs as its owner, so the querying role needs no access to
-- rebac.readable or rebac.readable_set (and must not have it: with it, it could read anyone's set directly).
-- Not inlined (a SECURITY DEFINER function never is): the policy evaluates it once per query, as a hashed subplan.
create or replace function rebac.session_readable_set() returns setof text
language plpgsql volatile security definer set search_path = pg_catalog, pg_temp as $$
declare b rebac.session_principal;
begin
  select * into b from rebac.session_principal
  where pid = pg_backend_pid() and xact = pg_current_xact_id_if_assigned();
  if not found then
    raise exception 'rebac: no principal is bound to this transaction' using errcode = 'RB400',
      hint = 'a trusted role calls rebac.set_principal(tenant, principal) first';
  end if;
  if coalesce(current_setting('rebac.tenant', true), '') <> b.tenant then
    raise exception 'rebac: rebac.tenant was changed after the principal was bound' using errcode = 'RB422';
  end if;
  return query select * from rebac.readable_set(b.principal);
end $$;
revoke all on function rebac.session_readable_set() from public;

-- Who reads `tbl` WITHOUT THE FENCE. Row-level security does not apply to: a superuser; a role with BYPASSRLS; the
-- table's owner, unless FORCE ROW LEVEL SECURITY; and anything that runs with such a role's rights, notably a view
-- (planned with its OWNER's rights unless it has security_invoker, Postgres 15+) and a materialized view (its rows
-- were read once, by its owner). rebac.enable_rls warns about each; call this to audit a table at any time.
-- SECURITY DEFINER functions owned by such a role are not listed (Postgres records no dependency on what a
-- function's body reads); audit those by hand.
create or replace function rebac.rls_bypasses(tbl regclass)
returns table (kind text, name text, why text)
language sql stable as $$
  with t as (select c.oid, c.relowner, c.relforcerowsecurity from pg_class c where c.oid = tbl),
  bypass as (
    select r.oid, r.rolname,
           case when r.rolsuper then 'superuser' when r.rolbypassrls then 'BYPASSRLS'
                else 'owns the table, which is not FORCE ROW LEVEL SECURITY' end as why
    from pg_roles r, t
    where r.rolsuper or r.rolbypassrls or (r.oid = t.relowner and not t.relforcerowsecurity)
  )
  select 'role', b.rolname::text, b.why from bypass b
  where has_table_privilege(b.oid, tbl, 'SELECT')
  union all
  select case v.relkind when 'm' then 'materialized view' else 'view' end,
         v.oid::regclass::text,
         case v.relkind when 'm' then 'holds rows its owner read without the fence'
              else 'runs with the rights of its owner ' || o.rolname || ' (' || b.why || '); give it security_invoker'
         end
  from pg_depend d
  join pg_rewrite w on w.oid = d.objid and d.classid = 'pg_rewrite'::regclass
  join pg_class v on v.oid = w.ev_class and v.relkind in ('v', 'm') and v.oid <> tbl
  join pg_roles o on o.oid = v.relowner
  left join bypass b on b.oid = v.relowner
  where d.refobjid = tbl and d.refclassid = 'pg_class'::regclass
    and (v.relkind = 'm'
         or (b.oid is not null
             and not coalesce('security_invoker=true' = any(v.reloptions)
                              or 'security_invoker=on' = any(v.reloptions), false)))
  group by v.oid, v.relkind, o.rolname, b.why
$$;

-- Generate a row-level-security policy that fences reads of `tbl` on `container_column`.
--   * RESTRICTIVE: it is ANDed with every other policy on the table, so no permissive policy (an application's own,
--     added before or after) can widen it. Postgres returns nothing through restrictive policies alone, so when the
--     table has no permissive SELECT policy, a permissive `rebac_base` (true) is added beside it; with permissive
--     policies of your own, rows must pass one of them AND the fence.
--   * principal_source 'setting' (the default) reads the principal from `principal_setting` (rebac.principal): for
--     a role you trust to set it truthfully. 'session' reads the one bound by rebac.set_principal.
-- Refuses a table the current role owns (an owner bypasses RLS) unless force => true, which adds FORCE ROW LEVEL
-- Security. SELECT only: writes to `tbl` are governed by your own policies and grants.
drop function if exists rebac.enable_rls(regclass, text, text, boolean);
create or replace function rebac.enable_rls(tbl regclass, container_column text,
                                            principal_setting text default 'rebac.principal',
                                            force boolean default false,
                                            principal_source text default 'setting')
returns void
language plpgsql volatile as $$
declare owner_name name; b record;
begin
  if principal_source not in ('setting', 'session') then
    raise exception 'rebac.enable_rls: principal_source is setting or session' using errcode = 'RB422';
  end if;
  select pg_get_userbyid(relowner) into owner_name from pg_class where oid = tbl::regclass;
  if owner_name = current_user and not force then
    raise exception 'rebac.enable_rls: % is owned by %, which bypasses row-level security', tbl, owner_name
      using errcode = 'RB422', hint = 'pass force => true to add FORCE ROW LEVEL SECURITY';
  end if;
  execute format('alter table %s enable row level security', tbl);
  if force then execute format('alter table %s force row level security', tbl); end if;
  execute format('drop policy if exists rebac_read on %s', tbl);
  if principal_source = 'setting' then
    execute format(
      'create policy rebac_read on %s as restrictive for select using (%I in (select * from rebac.readable_set(current_setting(%L))))',
      tbl, container_column, principal_setting);
  else
    execute format(
      'create policy rebac_read on %s as restrictive for select using (%I in (select * from rebac.session_readable_set()))',
      tbl, container_column);
  end if;
  if not exists (select 1 from pg_policy where polrelid = tbl and polpermissive and polcmd in ('r', '*')
                   and polname <> 'rebac_base') then
    execute format('drop policy if exists rebac_base on %s', tbl);
    execute format('create policy rebac_base on %s as permissive for select using (true)', tbl);
  end if;
  for b in select * from rebac.rls_bypasses(tbl) loop
    raise warning 'rebac.enable_rls: % % reads % without the fence: %', b.kind, b.name, tbl, b.why;
  end loop;
end $$;

-- -------------------------------------------------------------------------------------------------------------------
-- The daemon's queues. Every daemon step is a SQL function, so its semantics are tested here and the daemon only
-- moves data between these functions and SpiceDB.
-- -------------------------------------------------------------------------------------------------------------------

-- Resources whose readers a delivered arrow tuple may have changed (a file hung under a space, a container moved to
-- a workspace). The daemon asks SpiceDB who can now view each one (LookupSubjects) and refreshes them.
create table if not exists rebac.refresh_resource (
  tenant      text not null,
  resource    text not null,   -- a full SpiceDB reference, 'container:acme/file-1'
  zedtoken    text,
  due_at      timestamptz not null default now(),
  attempts    integer not null default 0,
  leased_until timestamptz,
  generation  bigint not null default 0,
  primary key (tenant, resource)
);

-- One sweep per interval for the whole deployment, whichever replica claims it.
create table if not exists rebac.sweep_claim (
  id      boolean primary key default true check (id),
  last_at timestamptz not null
);

-- Wake the daemon's refresh workers when work is queued: a row inserted, or an existing row enqueued again (its
-- generation moves). A claim, a completion or a failure moves no generation, so the workers never wake themselves.
create or replace function rebac.notify_refresh() returns trigger
language plpgsql as $$
begin
  if tg_op = 'INSERT' then
    if exists (select 1 from new_rows) then perform pg_notify('rebac_refresh', ''); end if;
  elsif (select coalesce(sum(generation), 0) from new_rows) > (select coalesce(sum(generation), 0) from old_rows) then
    perform pg_notify('rebac_refresh', '');
  end if;
  return null;
end $$;
drop trigger if exists rebac_refresh_queued on rebac.refresh;
create trigger rebac_refresh_queued after insert on rebac.refresh
  referencing new table as new_rows for each statement execute function rebac.notify_refresh();
drop trigger if exists rebac_refresh_requeued on rebac.refresh;
create trigger rebac_refresh_requeued after update on rebac.refresh
  referencing new table as new_rows old table as old_rows for each statement execute function rebac.notify_refresh();
drop trigger if exists rebac_refresh_resource_queued on rebac.refresh_resource;
create trigger rebac_refresh_resource_queued after insert on rebac.refresh_resource
  referencing new table as new_rows for each statement execute function rebac.notify_refresh();
drop trigger if exists rebac_refresh_resource_requeued on rebac.refresh_resource;
create trigger rebac_refresh_resource_requeued after update on rebac.refresh_resource
  referencing new table as new_rows old table as old_rows for each statement execute function rebac.notify_refresh();

-- How long until either refresh queue has a row a worker could claim, in ms (0: now), or NULL when both are empty. A
-- row leased to a daemon that died is claimable when its lease runs out.
create or replace function rebac.refresh_due_ms() returns bigint
language sql stable as $$
  select greatest(0, ceil(extract(epoch from (min(at) - now())) * 1000))::bigint from (
    select greatest(due_at, leased_until) as at from rebac.refresh
    union all
    select greatest(due_at, leased_until) from rebac.refresh_resource) q
  having count(*) > 0
$$;

create or replace function rebac.enqueue_refresh(t text, p text, pri smallint, token text) returns void
language sql volatile as $$
  insert into rebac.refresh (tenant, principal, priority, zedtoken, due_at, generation)
  values (t, p, pri, token, now(), 1)
  on conflict (tenant, principal) do update
    set priority = least(rebac.refresh.priority, excluded.priority),
        -- '' is "fully consistent" (a change seen on Watch), and it sticks: a later enqueue at an older token
        -- must not let the refresh be served from a revision before that change.
        zedtoken = case when rebac.refresh.zedtoken = '' or excluded.zedtoken = '' then ''
                        else coalesce(excluded.zedtoken, rebac.refresh.zedtoken) end,
        due_at = least(rebac.refresh.due_at, now()),
        generation = rebac.refresh.generation + 1
$$;

-- Unlinking a subject from a principal (deleting or untrusting its row, or moving it) leaves what that subject was
-- granted among the principal's rows until its next lookup. So the principal is made unavailable at once (RB503,
-- `subject_unlinked`, whatever the freshness settings), its subjects_version moves so that a refresh already in flight
-- stores nothing, and it is refreshed first, fully consistent. Linking only widens what SpiceDB answers, so the next
-- refresh is soon enough. It only ever closes reads and queues work, so it runs as the owner, the application that
-- links identities needs no access to the projection, and nobody else may run it.
create or replace function rebac.subject_unlinked() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if old.trusted and (tg_op = 'DELETE' or not new.trusted or (new.tenant, new.principal, new.subject)
                                                              is distinct from (old.tenant, old.principal, old.subject)) then
    insert into rebac.principal_state (tenant, principal, state, reason, version, subjects_version)
    values (old.tenant, old.principal, 'unavailable', 'subject_unlinked', 1, 1)
    on conflict (tenant, principal) do update
      set state = 'unavailable', reason = 'subject_unlinked', version = rebac.principal_state.version + 1,
          subjects_version = rebac.principal_state.subjects_version + 1
      where rebac.principal_state.state <> 'retired';
    perform rebac.enqueue_refresh(old.tenant, old.principal, 0::smallint, '');
  end if;
  return null;
end $$;
revoke all on function rebac.subject_unlinked() from public;
drop trigger if exists rebac_subject_unlinked on rebac.subject;
create trigger rebac_subject_unlinked after update or delete on rebac.subject
  for each row execute function rebac.subject_unlinked();

-- A refresh begins: called under the principal's lock, before its subjects are read. Returns the subjects_version
-- rebac.project must still see, and makes sure the row exists, so an unlink that commits meanwhile has a row to move.
create or replace function rebac.begin_refresh(t text, p text) returns bigint
language sql volatile as $$
  insert into rebac.principal_state (tenant, principal, state) values (t, p, 'pending')
  on conflict (tenant, principal) do nothing;
  select subjects_version from rebac.principal_state where tenant = t and principal = p
$$;

-- Claim a relay pass: per tenant, revocations first, commit order within each, at most `per_tenant` from any one,
-- and never a row whose relationship has an earlier row still undelivered, so no two relays reorder one
-- relationship. The tenant walk is a loose index scan (one probe per tenant with pending work), and each tenant
-- offers only its oldest `win` rows, so a flood in one tenant costs the others nothing.
drop function if exists rebac.claim_relay(integer, integer, integer);
create or replace function rebac.claim_relay(lim integer, per_tenant integer, win integer)
returns table (seq bigint, tenant text, op text, resource text, relation text, subject text, age_ms bigint)
language plpgsql volatile as $$
begin
  return query
  with candidates as (
    with recursive tenants(t) as (
      (select o.tenant from rebac.outbox o where o.synced_at is null order by o.tenant limit 1)
      union all
      select (select o.tenant from rebac.outbox o where o.synced_at is null and o.tenant > tenants.t
              order by o.tenant limit 1)
      from tenants where tenants.t is not null
    )
    select c.seq, c.revoke_last, c.rank
    from tenants cross join lateral (
      select e.seq, e.revoke_last, row_number() over (order by e.revoke_last, e.seq) as rank
      from (
        select w.seq, (w.op <> 'delete') as revoke_last
        from (select o.seq, o.op, o.resource, o.relation, o.subject from rebac.outbox o
              where o.tenant = tenants.t and o.synced_at is null order by o.seq limit win) w
        where not exists (select 1 from rebac.outbox p
                          where p.resource = w.resource and p.relation = w.relation and p.subject = w.subject
                            and p.seq < w.seq and p.synced_at is null)
        order by (w.op <> 'delete'), w.seq
        limit per_tenant
      ) e
    ) c
    where tenants.t is not null
    order by c.revoke_last, c.rank, c.seq
    limit lim
  ), locked as (
    -- Locked here and re-checked under the lock: another relay may have claimed or delivered a candidate since.
    select o.seq, o.tenant, o.op, o.resource, o.relation, o.subject, o.created_at
    from rebac.outbox o
    where o.seq in (select candidates.seq from candidates) and o.synced_at is null
      and not exists (select 1 from rebac.outbox p
                      where p.resource = o.resource and p.relation = o.relation and p.subject = o.subject
                        and p.seq < o.seq and p.synced_at is null)
    for update of o skip locked
  )
  select l.seq, l.tenant, l.op, l.resource, l.relation, l.subject,
         (extract(epoch from (now() - l.created_at)) * 1000)::bigint
  from locked l join candidates c on c.seq = l.seq
  order by c.revoke_last, c.rank, c.seq;
end $$;

-- Delete outbox rows nothing reads any more, up to `lim` a call: delivered more than `older_than` ago, and superseded by
-- a later row of the same relationship. Every relationship's latest row stays (narrowing's "still held" rule reads
-- it), as do undelivered and quarantined rows. Run it from a scheduled job; it returns how many rows it deleted.
create or replace function rebac.prune_outbox(older_than interval default '7 days', lim integer default 10000)
returns bigint
language sql volatile as $$
  with gone as (
    delete from rebac.outbox o where o.seq in (
      select x.seq from rebac.outbox x
      where x.synced_at < now() - older_than and x.error is null
        and exists (select 1 from rebac.outbox l
                    where l.tenant = x.tenant and l.resource = x.resource and l.relation = x.relation
                      and l.subject = x.subject and l.seq > x.seq)
      order by x.seq limit lim)
    returning 1)
  select count(*) from gone
$$;

-- Whether writes have reached SpiceDB, from the ids rebac.write answered: true once none of them waits in this tenant's
-- outbox, false while one does. A write SpiceDB refused is an error (RB422, its reason in the detail), never a false
-- that stays false, and so is a NULL id or a NULL list. An id with no row of this tenant's waits for nothing: a write
-- delivered and since pruned (prune_outbox keeps every undelivered and every refused row), or one that never
-- committed. An empty list is true.
create or replace function rebac.relayed(writes bigint[]) returns boolean
language plpgsql stable as $$
declare
  t text := rebac.tenant();
  refused text;
begin
  if writes is null or array_position(writes, null) is not null then
    raise exception 'rebac.relayed: a write id is NULL' using errcode = 'RB422';
  end if;
  select o.error into refused from rebac.outbox o
  where o.seq = any(writes) and o.tenant = t and o.error is not null limit 1;
  if refused is not null then
    raise exception 'rebac.relayed: SpiceDB refused a write' using errcode = 'RB422', detail = refused;
  end if;
  return not exists (select 1 from rebac.outbox o where o.seq = any(writes) and o.tenant = t and o.synced_at is null);
end $$;

-- Record a delivery: rows delivered (with the token SpiceDB wrote them at), rows SpiceDB refused on their own
-- (quarantined: kept, with the reason, never deleted), and the refreshes the delivered rows require, all in the
-- caller's transaction, so a delivery recorded is a refresh recorded.
create or replace function rebac.record_delivery(delivered bigint[], token text, refused bigint[], reasons text[])
returns integer
language plpgsql volatile as $$
begin
  update rebac.outbox set synced_at = now(), zedtoken = token where seq = any(delivered);
  update rebac.outbox o set synced_at = now(), error = r.reason
  from unnest(refused, reasons) as r(seq, reason) where o.seq = r.seq;
  return rebac.queue_refreshes(delivered, token);
end $$;

-- The refreshes that SpiceDB-held outbox rows require, at `token` ('' is fully consistent).
create or replace function rebac.queue_refreshes(delivered bigint[], token text)
returns integer
language plpgsql volatile as $$
declare queued integer := 0; n integer;
begin
  -- Everyone a delivered revocation narrowed without naming them, at its token (see rebac.outbox.narrowed).
  select count(*) into n from (
    select distinct o.tenant, x.principal from rebac.outbox o cross join lateral unnest(o.narrowed) x(principal)
    where o.seq = any(delivered) and o.narrowed is not null
  ) w, lateral (select rebac.enqueue_refresh(w.tenant, w.principal, 0::smallint, token)) y;
  queued := queued + n;
  insert into rebac.refresh_resource (tenant, resource, zedtoken, due_at, generation)
  select distinct o.tenant, rebac.setting('resource_type') || ':' || rebac.prefix(o.tenant) || x, token, now(), 1
  from rebac.outbox o cross join lateral unnest(o.narrowed_containers) x
  where o.seq = any(delivered) and o.narrowed_containers is not null
  on conflict (tenant, resource) do update
    set zedtoken = case when rebac.refresh_resource.zedtoken = '' or excluded.zedtoken = '' then ''
                        else excluded.zedtoken end,
        due_at = least(rebac.refresh_resource.due_at, now()),
        generation = rebac.refresh_resource.generation + 1;

  -- Direct and via relations name their subject: refresh the principals it stands for. A revocation first.
  with rows as (
    select o.tenant, o.op, o.subject
    from rebac.outbox o join rebac.view_relation v
      on v.resource_type = rebac.obj_type(o.resource) and v.relation = o.relation and v.kind in ('direct', 'via', 'set')
    where o.seq = any(delivered)
  ), targets as (
    select distinct r.tenant, p.principal, min(case when r.op = 'delete' then 0 else 1 end)::smallint as pri
    from rows r cross join lateral rebac.principals_of(r.tenant, r.subject) as p(principal)
    group by r.tenant, p.principal
  )
  select count(*) into n from targets t, lateral (select rebac.enqueue_refresh(t.tenant, t.principal, t.pri, token)) x;
  queued := queued + n;

  -- Arrow tuples and grants to a subject set name no reader: queue their resource for a LookupSubjects. With node
  -- grants on, a grant to a set or a wildcard names its NODE (above), so only its removal needs the resource: who
  -- else still views it, directly or through another node, is re-projected.
  insert into rebac.refresh_resource (tenant, resource, zedtoken, due_at, generation)
  select distinct o.tenant, o.resource, token, now(), 1
  from rebac.outbox o join rebac.view_relation v
    on v.resource_type = rebac.obj_type(o.resource) and v.relation = o.relation
   and (v.kind = 'arrow' or (v.kind = 'direct' and (strpos(o.subject, '#') > 0 or rebac.obj_id(o.subject) = '*')
                             and (o.op = 'delete' or not rebac.nodes_on())))
  where o.seq = any(delivered)
  on conflict (tenant, resource) do update
    set zedtoken = case when rebac.refresh_resource.zedtoken = '' or excluded.zedtoken = '' then ''
                        else excluded.zedtoken end,
        due_at = least(rebac.refresh_resource.due_at, now()),
        generation = rebac.refresh_resource.generation + 1;
  get diagnostics n = row_count;
  queued := queued + n;

  -- A wildcard GRANTED (container#member@user:*) reaches every principal, and LookupSubjects names none of them: with
  -- node grants off, refresh everyone the tenant knows (on, its node was queued above, and everyone reads through it).
  -- (Removed, it narrowed every holder; the resource queued above restores who keeps it.)
  select count(*) into n from (
    select distinct o.tenant, x.principal
    from rebac.outbox o join rebac.view_relation v
      on v.resource_type = rebac.obj_type(o.resource) and v.relation = o.relation and v.kind = 'direct'
    cross join lateral (select ps.principal from rebac.principal_state ps where ps.tenant = o.tenant and ps.state <> 'retired'
                        union select su.principal from rebac.subject su where su.tenant = o.tenant) x
    where o.seq = any(delivered) and o.op = 'touch' and rebac.obj_id(o.subject) = '*' and not rebac.nodes_on()
  ) w, lateral (select rebac.enqueue_refresh(w.tenant, w.principal, 1::smallint, token)) y;
  return queued + n;
end $$;

-- Claim due refreshes under a lease; a lease that runs out is claimable again (a daemon that died mid-refresh).
create or replace function rebac.claim_refresh(lim integer, lease_ms integer)
returns table (tenant text, principal text, zedtoken text, attempts integer, generation bigint)
language sql volatile as $$
  update rebac.refresh r set leased_until = now() + lease_ms * interval '1 millisecond'
  from (select x.tenant, x.principal from rebac.refresh x
        where x.due_at <= now() and (x.leased_until is null or x.leased_until < now())
        order by x.priority, x.due_at limit lim for update skip locked) c
  where r.tenant = c.tenant and r.principal = c.principal
  returning r.tenant, r.principal, r.zedtoken, r.attempts, r.generation
$$;

-- Done: removed, unless it was enqueued again while it ran (then it stays, due now).
create or replace function rebac.complete_refresh(t text, p text, gen bigint) returns void
language sql volatile as $$
  delete from rebac.refresh where tenant = t and principal = p and generation = gen;
  update rebac.refresh set leased_until = null where tenant = t and principal = p
$$;

-- Failed: retried on a doubling ladder, capped at five minutes.
create or replace function rebac.fail_refresh(t text, p text, err text) returns void
language sql volatile as $$
  update rebac.refresh set attempts = attempts + 1, leased_until = null, last_error = left(err, 500),
    due_at = now() + least(power(2, least(attempts, 12)) * interval '1 second', interval '5 minutes')
  where tenant = t and principal = p
$$;

create or replace function rebac.claim_refresh_resource(lim integer, lease_ms integer)
returns table (tenant text, resource text, zedtoken text, generation bigint)
language sql volatile as $$
  update rebac.refresh_resource r set leased_until = now() + lease_ms * interval '1 millisecond'
  from (select x.tenant, x.resource from rebac.refresh_resource x
        where x.due_at <= now() and (x.leased_until is null or x.leased_until < now())
        order by x.due_at limit lim for update skip locked) c
  where r.tenant = c.tenant and r.resource = c.resource
  returning r.tenant, r.resource, r.zedtoken, r.generation
$$;

-- The subjects SpiceDB says can view a resource now: refresh the principals they stand for, and the resource is done.
-- `subjects` holds the subject sets SpiceDB names too (`group:acme/eng#member`), which stand for their nodes.
create or replace function rebac.complete_refresh_resource(t text, res text, gen bigint, subjects text[], token text)
returns integer
language plpgsql volatile as $$
declare n integer;
begin
  select count(*) into n from (
    select distinct p.principal from unnest(subjects) s cross join lateral rebac.principals_of(t, s) as p(principal)
    union
    -- A wildcard among them (user:*) names nobody: everyone the tenant knows may view it.
    select x.principal from (select ps.principal from rebac.principal_state ps where ps.tenant = t and ps.state <> 'retired'
                             union select su.principal from rebac.subject su where su.tenant = t) x
    where exists (select 1 from unnest(subjects) s where rebac.obj_id(s) = '*') and not rebac.nodes_on()
  ) x, lateral (select rebac.enqueue_refresh(t, x.principal, 1::smallint, token)) y;
  delete from rebac.refresh_resource where tenant = t and resource = res and generation = gen;
  update rebac.refresh_resource set leased_until = null where tenant = t and resource = res;
  return n;
end $$;

create or replace function rebac.fail_refresh_resource(t text, res text) returns void
language sql volatile as $$
  update rebac.refresh_resource set attempts = attempts + 1, leased_until = null,
    due_at = now() + least(power(2, least(attempts, 12)) * interval '1 second', interval '5 minutes')
  where tenant = t and resource = res
$$;

drop function if exists rebac.resend_revocations(bigint, bigint);

-- The slow backstop. Claimed by one replica per interval: re-projects every principal at sweep priority. Until 0.5 it
-- also re-sent every recent revocation once, blind, which could undo a grant made since by someone else; Watch now
-- re-sends only what a late write of ours undid (rebac.apply_watch). `settle_ms` and `requeue` are kept for 0.4 and
-- earlier daemons and ignored; `requeued` is always 0.
create or replace function rebac.sweep(interval_ms bigint, settle_ms bigint, requeue boolean default true)
returns table (requeued bigint, principals bigint)
language plpgsql volatile as $$
declare p bigint := 0;
begin
  insert into rebac.sweep_claim (id, last_at) values (true, now())
  on conflict (id) do update set last_at = now()
  where rebac.sweep_claim.last_at <= now() - interval_ms * interval '1 millisecond';
  if not found then return query select 0::bigint, 0::bigint; return; end if;
  with everyone as (
    select tenant, principal from rebac.principal_state where state <> 'retired'
    union select tenant, principal from rebac.subject
    -- every grant node the mirror names, projected or not yet
    union select tenant, '#' || subject_set from rebac.set_grant where rebac.nodes_on()
  ), q as (
    insert into rebac.refresh (tenant, principal, priority, due_at, generation)
    select tenant, principal, 2, now(), 1 from everyone
    on conflict (tenant, principal) do update set generation = rebac.refresh.generation + 1,
      due_at = least(rebac.refresh.due_at, now())
    returning 1)
  select count(*) into p from q;
  return query select 0::bigint, p;
end $$;

-- How long until the sweep is due, in ms (0: now). The leader sleeps until then, or until rebac_sweep is notified.
create or replace function rebac.sweep_due_ms(interval_ms bigint) returns bigint
language sql stable as $$
  select coalesce((select greatest(0, ceil(extract(epoch from (last_at - now())) * 1000) + interval_ms)::bigint
                   from rebac.sweep_claim), 0)
$$;

-- Liveness, as a lease: the daemon beats this while it can reach SpiceDB and Postgres, and each beat keeps reads open
-- for max_staleness_ms, which it returns so the daemon can renew at a third of it. A daemon that stops beating (down,
-- or cut off from either) lets it run out, and reads fail closed.
drop function if exists rebac.heartbeat(text);
create or replace function rebac.heartbeat(sc text default '*') returns bigint
language sql volatile as $$
  insert into rebac.watch_state (scope, heartbeat_at) values (sc, now())
  on conflict (scope) do update set heartbeat_at = now();
  select coalesce(rebac.setting('max_staleness_ms'), '0')::bigint
$$;

-- Watch, applied. One Watch message: the relationship changes SpiceDB committed at `token`, as parallel arrays.
-- Changes to the closure's relations that did not come through rebac.write are applied as if they had: recorded in
-- the outbox as origin 'watch' (already in SpiceDB, so never relayed or re-sent), mirrored into edge and set_grant,
-- and their revocations narrowed now by narrow_seqs, under the same lock order as a commit (the tenant held
-- exclusively for an arrow or a set grant). Every principal narrowed, and every principal or resource the changes
-- name, is refreshed FULLY CONSISTENT, so no refresh can be served from a revision before them. Runs in the caller's
-- transaction with the applied position, so a message is applied exactly when its position is recorded. If narrowing
-- cannot take a lock within narrow_lock_timeout_ms this raises and nothing is recorded: the daemon stops beating and
-- retries from the same position. `apply` false only counts (a shadow daemon owns no live projection).
-- A change is OURS, and skipped, when the outbox holds the same operation on the same relationship either undelivered
-- (the relay has it in hand; a revocation among them narrowed at its commit) or delivered at this very token.
-- `ours` says rebacd signed the revision (its writes carry this deployment's id as transaction metadata). A signed
-- change no outbox row recorded is a relay's write SpiceDB committed late, after another relay delivered the same row
-- and whatever followed it. If our latest word on that relationship says otherwise (a grant landing after our
-- revocation), it is written again, through the outbox: narrowed at commit, then relayed. A change anyone else made
-- is never undone, whenever it was made.
drop function if exists rebac.apply_watch(text[], text[], text[], text[], text, boolean);
create or replace function rebac.apply_watch(ops text[], resources text[], relations text[], subjects text[],
                                             token text, apply boolean default true, ours boolean default false)
returns table (external integer, narrowed integer)
language plpgsql volatile as $$
declare
  sep text := coalesce(rebac.setting('tenant_separator'), '');
  n_ext integer := 0;
  n_narrowed integer := 0;
  seqs bigint[] := '{}';
  new_seq bigint;
  i integer;
  t text;
  tenants text[];
begin
  for i in 1 .. coalesce(cardinality(ops), 0) loop
    continue when ops[i] not in ('touch', 'delete');
    continue when not exists (select 1 from rebac.view_relation v
                              where v.resource_type = rebac.obj_type(resources[i]) and v.relation = relations[i]);
    continue when exists (select 1 from rebac.outbox o
                          where o.resource = resources[i] and o.relation = relations[i] and o.subject = subjects[i]
                            and o.op = ops[i] and (o.synced_at is null or o.zedtoken = token));
    if ours then
      if apply then
        insert into rebac.outbox (tenant, op, resource, relation, subject)
        select o.tenant, o.op, o.resource, o.relation, o.subject from rebac.outbox o
        where o.resource = resources[i] and o.relation = relations[i] and o.subject = subjects[i]
          and o.origin = 'write' and o.op <> ops[i] and o.synced_at is not null and o.error is null
          and not exists (select 1 from rebac.outbox n where n.tenant = o.tenant and n.resource = o.resource
                            and n.relation = o.relation and n.subject = o.subject and n.seq > o.seq);
      end if;
      continue;
    end if;
    if sep = '' then
      -- Ids carry no tenant: the change applies in every tenant this database knows.
      select coalesce(array_agg(x), '{}') into tenants from (
        select tenant from rebac.principal_state union select tenant from rebac.subject
        union select tenant from rebac.edge union select tenant from rebac.set_grant) k(x);
    else
      continue when strpos(rebac.obj_id(resources[i]), sep) = 0;
      tenants := array[split_part(rebac.obj_id(resources[i]), sep, 1)];
    end if;
    n_ext := n_ext + 1;
    continue when not apply;
    foreach t in array tenants loop
      -- A tuple whose ids carry another tenant's prefix maps to nobody (G5).
      continue when rebac.strip(t, rebac.obj_id(resources[i])) is null
                 or (rebac.strip(t, split_part(rebac.obj_id(subjects[i]), '#', 1)) is null
                     and rebac.obj_id(subjects[i]) <> '*');
      insert into rebac.outbox (tenant, op, resource, relation, subject, synced_at, zedtoken, requeued_at, origin)
      values (t, ops[i], resources[i], relations[i], subjects[i], now(), token, now(), 'watch')
      returning seq into new_seq;
      seqs := seqs || new_seq;
      perform rebac.mirror(t, ops[i], resources[i], relations[i], subjects[i]);
    end loop;
  end loop;
  if cardinality(seqs) > 0 then
    n_narrowed := rebac.narrow_pending();
    -- Everyone narrowed (an arrow's or a set grant's holders included, whom the change does not name) is refreshed,
    -- fully consistent: an over-narrowed one comes back, and none can regrow from an older revision.
    if to_regclass('pg_temp.rebac_narrow_pairs') is not null then
      execute 'select count(*) from (select distinct tenant, principal from pg_temp.rebac_narrow_pairs) n,
                 lateral (select rebac.enqueue_refresh(n.tenant, n.principal, 0::smallint, '''')) x';
    end if;
    perform rebac.queue_refreshes(seqs, '');
  end if;
  -- A shadow daemon keeps its own position, so it can never move (or keep fresh) the one the live daemon applies.
  insert into rebac.watch_state (scope, zedtoken, external_writes, watched_at)
  values (case when apply then 'watch_applied' else 'watch_shadow' end, token, n_ext, now())
  on conflict (scope) do update set zedtoken = coalesce(excluded.zedtoken, rebac.watch_state.zedtoken),
    external_writes = rebac.watch_state.external_writes + excluded.external_writes, watched_at = now();
  return query select n_ext, n_narrowed;
end $$;

-- Watch restarted from SpiceDB's head at `token`, its earlier position lost: every set looked up before now fails
-- closed until it is re-projected (rebac.checked), and the next sweep check runs the sweep to re-project them.
create or replace function rebac.watch_restarted(token text) returns void
language sql volatile as $$
  insert into rebac.watch_state (scope, zedtoken, watched_at, gap_at)
  values ('watch_applied', token, now(), clock_timestamp())
  on conflict (scope) do update set zedtoken = excluded.zedtoken, watched_at = now(), gap_at = clock_timestamp();
  select rebac.storage_event('watch_gap');
  update rebac.sweep_claim set last_at = now() - interval '1 year';
  select pg_notify('rebac_sweep', '');
  -- A refresh already queued at a token could be served from before the gap: every one runs fully consistent, and one
  -- in flight runs again.
  update rebac.refresh set zedtoken = '', generation = generation + 1;
$$;

-- The stream is connected and every change it delivered is applied: the applied position is current as of `at` (the
-- time the daemon read SpiceDB's head when it confirms a catch-up, else now). When `leased` is true (only a daemon
-- that ends the lease on drop via rebac.watch_lost and on reopen via rebac.watch_opening asks for one), the daemon
-- vouches that the stream stays current for max_staleness_ms unless it says otherwise. Called without `leased` (as a
-- 0.4 or earlier daemon does), no lease is set and any standing lease is cleared, so Watch grace stays strict.
drop function if exists rebac.watch_alive();
drop function if exists rebac.watch_alive(timestamptz);
create or replace function rebac.watch_alive(at timestamptz default null, leased boolean default false) returns void
language sql volatile as $$
  update rebac.watch_state set watched_at = now(),
    current_at = greatest(current_at, least(coalesce(at, now()), now())),
    current_until = case when leased and coalesce(rebac.setting('max_staleness_ms'), '0')::bigint > 0
                         then now() + rebac.setting('max_staleness_ms')::bigint * interval '1 millisecond'
                         else null end
  where scope = 'watch_applied'
$$;

-- The stream stopped being current (it ended, failed to apply a message, or lost the leader lock): end the lease.
-- `at` is the last moment the daemon knew the stream was current, which the grace then runs from: not now, since a
-- stream can fall behind before it drops. Without one, currency stays where it was. A stream that never caught up holds
-- no lease, and its replay never counts as currency.
drop function if exists rebac.watch_lost();
create or replace function rebac.watch_lost(at timestamptz default null) returns void
language sql volatile as $$
  update rebac.watch_state set current_at = case when at is null then current_at else greatest(current_at, least(at, now())) end,
    current_until = null
  where scope = 'watch_applied' and current_until is not null
$$;

-- A stream opens and is not caught up yet: whatever lease is standing (a leader's that died, or this daemon's before
-- a restart) ends now, and currency does not move, so reads are judged by the grace while the replay runs.
create or replace function rebac.watch_opening() returns void
language plpgsql volatile as $$
begin
  perform rebac.storage_event('watch_opening');
  update rebac.watch_state set current_until = null where scope = 'watch_applied';
end $$;

-- The leader fence. Among several daemons, only the one holding the session advisory lock (1919050596, 1) applies
-- Watch (a shadow daemon's lock is (1919050596, 2), so a shadow never displaces the live leader); every Watch write runs in a transaction that calls this first with the lock connection's backend pid. It
-- locks the applied position's row (so two appliers' writes never interleave) and raises unless that backend still
-- holds the lock, so a daemon whose lock connection died cannot commit one more write. pid 0: leader election is off.
create or replace function rebac.assert_leader(pid integer, lock_key integer default 1) returns void
language plpgsql volatile as $$
declare sc text := case when lock_key = 1 then 'watch_applied' else 'watch_shadow' end;
begin
  if pid = 0 then return; end if;
  insert into rebac.watch_state (scope) values (sc) on conflict (scope) do nothing;
  perform 1 from rebac.watch_state where scope = sc for update;
  if not exists (select 1 from pg_locks l
                 where l.locktype = 'advisory' and l.classid = 1919050596 and l.objid = lock_key and l.objsubid = 2
                   and l.granted and l.pid = assert_leader.pid) then
    raise exception 'rebac: this daemon no longer holds the leader lock' using errcode = 'RB503',
      hint = 'rebac_not_leader: another rebacd took over; this one stops applying Watch';
  end if;
end $$;

-- A live daemon says whether reads depend on its Watch stream: true with Watch on, false with `watch = false`.
create or replace function rebac.watch_required(required boolean) returns void
language sql volatile as $$
  insert into rebac.watch_state (scope, watch_required) values ('watch_applied', required)
  on conflict (scope) do update set watch_required = excluded.watch_required
$$;

-- May a set looked up at `looked_up_at` be read, as far as Watch goes? Raises RB503, else returns.
--   * THE GAP: Watch restarted from head, so changes made outside rebac.write before `gap_at` were never applied; a
--     set looked up before it (or of unknown age) is not read until re-projected.
--   * THE GRACE: with Watch required, a change made outside rebac.write is applied only once the caught-up stream
--     delivers it. A set is exact as of the later of its own lookup and the last time Watch was current; it is read
--     while that is within `watch_grace_ms` (0 turns the grace check off). So a dropped stream fails closed only the
--     principals not looked up since, and only after the grace; POST /lookup re-projects one at once. While the
--     daemon's lease on currency (`current_until`) runs, the stream is current now.
create or replace function rebac.watch_ok(t text, looked_up_at timestamptz) returns void
language plpgsql stable parallel safe as $$
declare
  w rebac.watch_state;
  grace bigint := coalesce(rebac.setting('watch_grace_ms'), '0')::bigint;
begin
  select * into w from rebac.watch_state where scope = 'watch_applied';
  if not found then return; end if;
  if w.gap_at is not null and (looked_up_at is null or looked_up_at < w.gap_at) then
    raise exception 'rebac: this principal was projected before Watch last lost its position'
      using errcode = 'RB503', hint = 'rebac_watch_gap: the sweep the daemon forced, or POST /lookup, re-projects it';
  end if;
  if w.watch_required and grace > 0
     and coalesce(w.current_until, '-infinity') <= statement_timestamp()
     and coalesce(greatest(w.current_at, looked_up_at), '-infinity')
         < statement_timestamp() - grace * interval '1 millisecond' then
    raise exception 'rebac: the Watch stream has not been current within % ms, and this principal was looked up before', grace
      using errcode = 'RB503',
            hint = 'rebac_watch: rebacd reconnects Watch; POST /lookup re-projects this principal now';
  end if;
end $$;

-- The daemon's closure transitions. INVALIDATE: reads fail closed from now on. ACCEPT: the rebuild is done; the
-- principals projected before `changed_at` still fail closed one by one until each is re-projected.
create or replace function rebac.invalidate_closure(why text) returns void
language plpgsql volatile as $$
begin
  insert into rebac.closure_state (id, state, reason, changed_at) values (true, 'invalid', why, now())
  on conflict (id) do update set state = 'invalid', reason = excluded.reason, changed_at = now();
  perform rebac.storage_event('closure_changed');
  -- The leader re-checks the closure at once rather than at its next timer.
  perform pg_notify('rebac_closure', '');
end $$;

create or replace function rebac.accept_closure() returns void
language sql volatile as $$
  insert into rebac.closure_state (id, state, reason, changed_at) values (true, 'valid', null, '-infinity')
  on conflict (id) do update set state = 'valid', reason = null
$$;
-- UPGRADING FROM 0.2: rows already projected hold every grant expanded per principal, and no membership has been
-- recorded, so a grant to a set reaches those principals only once each is re-projected. The first install of this
-- version forces the sweep to do that (reads stay correct meanwhile: the expanded rows are still read).
-- 0.2's mirrors also lack grants to sets through a via relation, and wildcard grants: `remirror_pending` makes rebacd
-- re-read every tenant's relationships once at its next start (rebacd backfill does the same for one tenant).
do $$
begin
  if not exists (select 1 from rebac.config where key = 'node_grants_installed') then
    update rebac.sweep_claim set last_at = now() - interval '1 year';
    insert into rebac.config (key, value) values ('node_grants_installed', now()::text);
    if exists (select 1 from rebac.principal_state) then
      insert into rebac.config (key, value) values ('remirror_pending', now()::text) on conflict (key) do nothing;
    end if;
  end if;
end $$;

-- The read functions follow the stored storage, so re-running this file (the upgrade path) never puts the projection's
-- bodies in front of a tenant that reads from another storage.
select rebac.apply_storage(coalesce(rebac.setting('storage'), 'projection'));
