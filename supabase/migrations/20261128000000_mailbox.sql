-- The mailbox: where the phone leaves recordings for the Mac.
--
-- Everything in it is encrypted on the phone with a key this project never
-- sees. What the project can see is how many items there are, how big, and
-- when they arrived.
--
-- Nothing here is readable or writable with the project's public key: row
-- level security is on with no policies, and the bucket is private. The only
-- way in is the `mailbox` function, which checks a token.

create table public.mailboxes (
  id uuid primary key default gen_random_uuid(),
  -- SHA-256, in hex, of the token both devices derive from the pairing code.
  token_hash text not null unique,
  created_at timestamptz not null default now()
);

create table public.mailbox_items (
  id uuid primary key,
  mailbox_id uuid not null references public.mailboxes (id) on delete cascade,
  bytes bigint not null check (bytes > 0),
  -- An item is stored as this many objects, `<mailbox>/<item>/<n>`.
  parts integer not null check (parts between 1 and 512),
  -- sending: the phone is uploading. ready: whole, waiting for the Mac.
  -- taken: the Mac has it and was asked to leave the cloud's copy.
  state text not null default 'sending' check (state in ('sending', 'ready', 'taken')),
  created_at timestamptz not null default now(),
  ready_at timestamptz,
  taken_at timestamptz
);

create index mailbox_items_waiting on public.mailbox_items (mailbox_id, state, created_at);

-- Small encrypted notes the two devices leave each other: the pendant's
-- state, the settings one of them wants changed.
create table public.mailbox_docs (
  mailbox_id uuid not null references public.mailboxes (id) on delete cascade,
  name text not null check (name ~ '^[a-z][a-z0-9-]{0,31}$'),
  body text not null check (length(body) <= 65536),
  updated_at timestamptz not null default now(),
  primary key (mailbox_id, name)
);

alter table public.mailboxes enable row level security;
alter table public.mailbox_items enable row level security;
alter table public.mailbox_docs enable row level security;

revoke all on public.mailboxes, public.mailbox_items, public.mailbox_docs from anon, authenticated;

insert into storage.buckets (id, name, public)
values ('mailbox', 'mailbox', false)
on conflict (id) do nothing;
