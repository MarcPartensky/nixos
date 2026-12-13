-- Personal Vault schema. Idempotent: replayed at every deployment.
--
-- Nothing in this file may ever hold plaintext personal data. Names, labels and
-- vault titles are ciphertext; only metadata the server must act on is readable
-- (roles, scopes, key prefixes, audit actions).

-- Hashing for the audit chain. Trusted in PostgreSQL 13+, so the database owner
-- creates it without superuser.
create extension if not exists pgcrypto;

create table if not exists account (
    id           uuid primary key,
    oidc_sub     text unique not null,
    -- sha256 of the lowercased address, the only trace of it the server keeps.
    -- It exists so an invitation can find its account; the address itself is
    -- never stored, displayed or logged.
    email_hash   bytea,
    created_at   timestamptz not null default now()
);
alter table account add column if not exists email_hash bytea;
drop index if exists account_email;
create unique index if not exists account_email_hash
    on account (email_hash) where email_hash is not null;

-- A vault is one independently encrypted dataset. A person can hold several and
-- share each one differently.
create table if not exists vault (
    id           uuid primary key,
    owner_id     uuid not null references account(id) on delete cascade,
    -- Encrypted title: the server cannot read "work", "family", "money".
    name_ct      bytea not null default '\x',
    -- Next free sync cursor. Bumped once per push instead of scanning item rows.
    next_rev     bigint not null default 0,
    created_at   timestamptz not null default now(),
    archived_at  timestamptz
);
alter table vault add column if not exists next_rev bigint not null default 0;
create index if not exists vault_owner on vault (owner_id);

-- Roles: owner > manager > writer > reader.
create table if not exists vault_member (
    vault_id    uuid not null references vault(id) on delete cascade,
    account_id  uuid not null references account(id) on delete cascade,
    role        text not null check (role in ('owner', 'manager', 'writer', 'reader')),
    created_at  timestamptz not null default now(),
    primary key (vault_id, account_id)
);
create index if not exists vault_member_account on vault_member (account_id);

-- An invitation for someone who has no account yet. The token is single use.
create table if not exists invite (
    id           uuid primary key,
    vault_id     uuid not null references vault(id) on delete cascade,
    -- Kept only until the invitation is claimed, then dropped: the address is
    -- needed to recognise the person, never to remember them.
    email        text,
    role         text not null check (role in ('manager', 'writer', 'reader')),
    token_hash   bytea not null,
    created_by   uuid references account(id) on delete set null,
    expires_at   timestamptz not null,
    accepted_at  timestamptz,
    created_at   timestamptz not null default now()
);
alter table invite alter column email drop not null;
create unique index if not exists invite_pending on invite (vault_id, lower(email))
    where accepted_at is null;

create table if not exists device (
    id          uuid primary key,
    account_id  uuid not null references account(id) on delete cascade,
    -- Encrypted device label: the server must not learn "marc's laptop".
    label_ct    bytea not null default '\x',
    sign_pk     bytea not null,
    kem_pk      bytea not null,
    revoked_at  timestamptz,
    created_at  timestamptz not null default now()
);
create index if not exists device_account on device (account_id);

-- One row per category, per vault. `enabled` is what the server enforces;
-- `key_epoch` is only a hint to clients (rotation happens client side).
create table if not exists collection (
    vault_id    uuid not null references vault(id) on delete cascade,
    category    text not null,
    key_epoch   integer not null default 1,
    enabled     boolean not null default true,
    primary key (vault_id, category)
);

-- Client-generated ids: the same logical item may be pushed into two vaults, so
-- identity is (vault, id), never id alone.
create table if not exists item (
    id           uuid not null,
    vault_id     uuid not null references vault(id) on delete cascade,
    category     text not null,
    key_epoch    integer not null default 1,
    -- Server-assigned, monotonic per vault: the sync cursor.
    rev          bigint not null,
    deleted      boolean not null default false,
    ciphertext   bytea not null,
    blind_index  bytea[] not null default '{}',
    updated_at   timestamptz not null default now(),
    primary key (vault_id, id)
);
create index if not exists item_vault_rev on item (vault_id, rev);
create index if not exists item_blind on item using gin (blind_index);
create index if not exists item_category on item (vault_id, category);

-- The principal key of an account. Presented by an agent that must act as the
-- person: mint vault keys, add members. It carries no data key, so the server
-- still cannot decrypt a single item with it.
create table if not exists account_key (
    id           uuid primary key,
    account_id   uuid not null references account(id) on delete cascade,
    name         text not null,
    prefix       text not null,
    key_hash     bytea not null,
    created_by   uuid references account(id) on delete set null,
    created_at   timestamptz not null default now(),
    last_used_at timestamptz,
    revoked_at   timestamptz,
    expires_at   timestamptz
);
create unique index if not exists account_key_prefix on account_key (prefix);
create index if not exists account_key_account on account_key (account_id);

-- API keys are the agent-side IAM. One key per agent per vault, with the
-- categories it may read or write. Only a hash is stored; the plaintext is
-- shown once at creation and never again.
create table if not exists api_key (
    id           uuid primary key,
    vault_id     uuid not null references vault(id) on delete cascade,
    -- Agent name, e.g. "hermes" or "claude-code". Not personal data.
    name         text not null,
    -- First 12 characters, only to let the UI identify a key in a list.
    prefix       text not null,
    key_hash     bytea not null,
    scopes       text[] not null default '{}',
    can_write    boolean not null default false,
    created_by   uuid references account(id) on delete set null,
    created_at   timestamptz not null default now(),
    last_used_at timestamptz,
    revoked_at   timestamptz,
    expires_at   timestamptz
);
create unique index if not exists api_key_prefix on api_key (prefix);
create index if not exists api_key_vault on api_key (vault_id);

-- Agent access granted by name, kept for the local MCP daemon: the server only
-- knows which categories were granted, never the scope text.
create table if not exists grant_ (
    id          uuid primary key,
    vault_id    uuid not null references vault(id) on delete cascade,
    label_ct    bytea not null default '\x',
    agent_pk    bytea not null,
    category    text not null,
    key_epoch   integer not null default 1,
    sealed_key  bytea not null,
    expires_at  timestamptz,
    revoked_at  timestamptz,
    created_at  timestamptz not null default now()
);
create index if not exists grant_vault on grant_ (vault_id);

-- Who fetched what, never the content. Rows are hash-chained per vault, so a
-- server that rewrites or drops history cannot also rewrite the chain without
-- changing the head a client has already seen.
create table if not exists audit (
    id        bigserial primary key,
    vault_id  uuid not null,
    actor     text not null,
    action    text not null,
    object    uuid,
    at        timestamptz not null default now(),
    prev      bytea not null default '\x',
    hash      bytea not null default '\x'
);
alter table audit add column if not exists prev bytea not null default '\x';
alter table audit add column if not exists hash bytea not null default '\x';
create index if not exists audit_vault_at on audit (vault_id, at desc);
create index if not exists audit_vault_id on audit (vault_id, id);

create or replace function audit_chain() returns trigger as $$
declare prev_hash bytea;
begin
    -- Two writers must not chain onto the same predecessor.
    perform pg_advisory_xact_lock(hashtext('audit:' || new.vault_id::text));
    select hash into prev_hash from audit
     where vault_id = new.vault_id order by id desc limit 1;
    new.prev := coalesce(prev_hash, '\x');
    new.hash := digest(
        new.prev
        || new.vault_id::text
        || new.actor
        || new.action
        || to_char(new.at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
        'sha256'
    );
    return new;
end;
$$ language plpgsql;

drop trigger if exists audit_chain on audit;
create trigger audit_chain before insert on audit
    for each row execute function audit_chain();

-- Recomputes a vault's chain. Returns 0 when intact, else the id of the first
-- row whose hash does not follow from its predecessor.
create or replace function audit_verify(v uuid) returns bigint as $$
declare r record;
        prev_hash bytea := '\x';
        expect bytea;
begin
    for r in select id, actor, action, at, prev, hash
               from audit where vault_id = v order by id loop
        if r.prev <> prev_hash then
            return r.id;
        end if;
        expect := digest(
            prev_hash || v::text || r.actor || r.action
            || to_char(r.at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
            'sha256');
        if expect <> r.hash then
            return r.id;
        end if;
        prev_hash := r.hash;
    end loop;
    return 0;
end;
$$ language plpgsql;

-- ---------------------------------------------------------------------------
-- Apps: a client that asks for a slice of a vault, OAuth style.
--
-- An app has a public identity (client_id), an optional hashed secret for
-- confidential clients, and nothing else. It holds no key of its own: what it
-- gets is a consent, then a code, then one ordinary api_key limited to the
-- vault, categories and lifetime the person approved. Nothing here can decrypt.
-- ---------------------------------------------------------------------------
create table if not exists app (
    id            uuid primary key,
    client_id     text not null unique,
    name          text not null,
    redirect_uris text[] not null default '{}',
    secret_hash   bytea,
    created_by    uuid references account(id) on delete set null,
    created_at    timestamptz not null default now(),
    revoked_at    timestamptz
);

-- A one-time authorization code: the record of what was displayed on the
-- consent screen, so the token can never be wider than what the person read.
create table if not exists app_code (
    code_hash   bytea primary key,
    app_id      uuid not null references app(id) on delete cascade,
    account_id  uuid not null references account(id) on delete cascade,
    vault_id    uuid not null references vault(id) on delete cascade,
    categories  text[] not null,
    can_write   boolean not null default false,
    days        integer not null default 30,
    created_at  timestamptz not null default now(),
    expires_at  timestamptz not null,
    used_at     timestamptz
);

create index if not exists app_owner on app (created_by);
create index if not exists app_code_expiry on app_code (expires_at);

-- A key minted from a consent is an api_key like any other, so it inherits
-- revocation, expiry and category filtering. This only records where it came
-- from, so the UI can say "app:chat" instead of "agent".
alter table api_key add column if not exists app_id uuid references app(id) on delete set null;

-- A random collection key sealed to a recipient, one row per (category, epoch,
-- recipient). When a row exists the epoch's key is that random key instead of
-- the HKDF derivation, and rows written before the row existed keep opening with
-- the derivation: deploying this table changes nothing until a rotation runs.
create table if not exists collection_key (
    vault_id   uuid not null references vault(id) on delete cascade,
    category   text not null,
    key_epoch  integer not null,
    -- 'root' for the owner's wrapping, or 'device:<uuid>' / 'grant:<uuid>'.
    recipient  text not null default 'root',
    wrapped    bytea not null,
    created_at timestamptz not null default now(),
    primary key (vault_id, category, key_epoch, recipient)
);
create index if not exists collection_key_vault on collection_key (vault_id, category);

-- Usage limits for agent keys: a hard cap on authenticated requests, and an
-- optional single-item scope (a credential handed to one agent for one item).
alter table api_key add column if not exists max_uses integer;
alter table api_key add column if not exists uses integer not null default 0;
alter table api_key add column if not exists item_scope uuid;

-- Soft delete carries a timestamp so purging is a decision with a retention
-- window, not a guess about how old a tombstone is.
alter table item add column if not exists deleted_at timestamptz;

