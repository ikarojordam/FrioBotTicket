-- Run once in the shared integration Supabase project, as database administrator.
begin;
create table if not exists frio_products (product text primary key check(product in ('security','tickets')), client_id text not null check(client_id ~ '^[0-9]{17,22}$'), price_cents integer not null check(price_cents>0), days integer not null check(days between 1 and 3650), enabled boolean not null default true);
create table if not exists frio_payment_config (id integer primary key check(id=1), enabled boolean not null default false, collector_id text not null, updated_at timestamptz default now());
create table if not exists frio_orders (id uuid primary key, buyer_id text not null, product text not null references frio_products(product), guild_id text not null, price_cents integer not null, days integer not null, collector_id text not null, status text not null default 'created', preference_id text, checkout_url text, payment_id text unique, created_at timestamptz not null default now(), paid_at timestamptz, notified_at timestamptz);
create table if not exists frio_licenses (id uuid primary key default gen_random_uuid(), order_id uuid unique not null references frio_orders(id), owner_id text not null, guild_id text not null, product text not null references frio_products(product), state text not null default 'pending' check(state in ('pending','active','paused','revoked')), plan text not null default 'premium', expires_at timestamptz not null, revision bigint not null default 1, heartbeat_at timestamptz, activated_at timestamptz, created_at timestamptz default now());
create unique index if not exists frio_one_installation on frio_licenses(product,guild_id) where state <> 'revoked';
create index if not exists frio_license_owner on frio_licenses(owner_id);
create table if not exists frio_audit (id bigint generated always as identity primary key, actor_id text, action text not null, owner_id text, guild_id text, product text, order_id uuid, license_id uuid, detail jsonb not null default '{}', created_at timestamptz not null default now());
create table if not exists frio_dm (message_id text primary key, channel_id text not null, recipient_id text not null, kind text not null, protected boolean not null default true, deleted_at timestamptz, created_at timestamptz default now());
create index if not exists frio_order_pending on frio_orders(status,created_at);
create unique index if not exists frio_order_open_guild on frio_orders(product,guild_id) where status in ('created','checkout','pending');
-- Row locking + unique payment/order: retries cannot create another license.
create or replace function frio_confirm_payment(p_order uuid,p_payment text,p_cents integer,p_collector text) returns text language plpgsql security invoker set search_path=public as $$
declare o frio_orders%rowtype; existing uuid;
begin
 select * into o from frio_orders where id=p_order for update;
 if not found then return 'unknown'; end if;
 if o.price_cents<>p_cents or o.collector_id<>p_collector then return 'mismatch'; end if;
 if o.status='paid' then return case when o.payment_id=p_payment then 'already_paid' else 'duplicate_payment' end; end if;
 if o.status not in ('created','checkout','pending') then return 'not_payable'; end if;
 select id into existing from frio_licenses where product=o.product and guild_id=o.guild_id and state<>'revoked';
 if found then return 'installation_conflict'; end if;
 insert into frio_licenses(order_id,owner_id,guild_id,product,expires_at) values(o.id,o.buyer_id,o.guild_id,o.product,now()+make_interval(days=>o.days));
 update frio_orders set status='paid',payment_id=p_payment,paid_at=now() where id=o.id;
 insert into frio_audit(actor_id,action,owner_id,guild_id,product,order_id,detail) values(null,'PAYMENT_APPROVED',o.buyer_id,o.guild_id,o.product,o.id,jsonb_build_object('payment_id',p_payment,'amount_cents',p_cents));
 return 'paid';
exception when unique_violation then return 'conflict'; end $$;
-- RLS prevents public Discord clients from reading billing or administrative records.
alter table frio_products enable row level security;
alter table frio_payment_config enable row level security;
alter table frio_orders enable row level security;
alter table frio_licenses enable row level security;
alter table frio_audit enable row level security;
alter table frio_dm enable row level security;
revoke all on frio_products,frio_payment_config,frio_orders,frio_licenses,frio_audit,frio_dm from anon,authenticated;
revoke all on function frio_confirm_payment(uuid,text,integer,text) from public,anon,authenticated;
grant execute on function frio_confirm_payment(uuid,text,integer,text) to service_role;
grant all on frio_products,frio_payment_config,frio_orders,frio_licenses,frio_audit,frio_dm to service_role;
grant usage,select on sequence frio_audit_id_seq to service_role;
alter table frio_licenses add column if not exists transfer_to text;
alter table frio_licenses add column if not exists transfer_until timestamptz;
commit;
