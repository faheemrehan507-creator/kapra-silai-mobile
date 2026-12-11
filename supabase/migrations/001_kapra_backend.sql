-- =============================================================================
-- Kapra Silai backend (Supabase free plan)
-- Run once in Supabase Dashboard -> SQL Editor. Safe to re-run.
--
-- What this gives you:
--   * profiles, tailors, orders, chat, reviews, notifications
--   * phone + password accounts (no paid SMS), customer / tailor / admin roles
--   * automatic tailor matching, accept timeout, reassignment
--   * platform commission computed on the server, tailor balance (owed / due)
--   * automation every 5 minutes (pg_cron): accept timeouts, late orders,
--     reminders, auto-pause for unpaid commission or low ratings, probation
--   * delivery confirmed with the customer's OTP (no fake "delivered")
-- All writes go through the functions below; tables are read-only to the app.
-- =============================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------------
-- Settings (change values here, no code change needed)
-- ---------------------------------------------------------------------------
create table if not exists public.app_settings (
  key   text primary key,
  value numeric not null,
  note  text
);
alter table public.app_settings add column if not exists text_value text;

insert into public.app_settings (key, value, note) values
  ('default_commission_rate', 0.15, 'Platform share of the stitching price (0.15 = 15%)'),
  ('women_commission_rate',   0.15, 'Commission for women-run workshops'),
  ('founding_rate',           0.10, 'Commission for founding tailors'),
  ('founding_slots',            30, 'How many tailors get the founding rate'),
  ('founding_until',      20270228, 'Founding rate ends after this date (YYYYMMDD)'),
  ('referral_tailor_rate',    0.05, 'Commission for a tailor who referred another tailor'),
  ('referral_tailor_orders',    10, 'How many orders get the referral rate'),
  ('booking_fee',               99, 'PKR fee added to each order, kept by the platform'),
  ('require_prepay',             1, '1 = customer must pay upfront (JazzCash/EasyPaisa + transaction ID), 0 = cash on delivery allowed'),
  ('min_city_tailors',           5, 'A city takes bookings only when it has this many active tailors'),
  ('owed_limit',              5000, 'Tailor is paused when unpaid commission (PKR) goes above this'),
  ('accept_minutes',            15, 'Minutes a tailor has to accept a new order'),
  ('broadcast_after_misses',     3, 'After this many tailors miss/decline, offer the order to every tailor in the city'),
  ('admin_alert_hours',          2, 'Alert admin if a broadcast order is still not accepted after this many hours'),
  ('unassigned_cancel_hours',   24, 'Cancel an order nobody accepted after this many hours'),
  ('late_credit',              200, 'PKR credit given to the customer when an order is late'),
  ('late_pause_count',           2, 'Pause tailor after this many late orders'),
  ('reminder_hours',            12, 'Remind the tailor this many hours before the deadline'),
  ('low_rating',               3.5, 'Pause tailor when average rating falls below this'),
  ('low_rating_min_reviews',     3, 'Only apply low_rating after this many reviews'),
  ('probation_max_active',       2, 'Open orders allowed for a new tailor'),
  ('normal_max_active',         10, 'Open orders allowed after probation'),
  ('probation_good_reviews',     3, 'Ratings of 4+ stars needed to finish probation'),
  ('payout_hold_hours',         48, 'Prepaid payout is released this long after delivery unless the customer reports a problem'),
  ('referral_credit',          100, 'PKR credit to both customers when a referred customer completes a first order'),
  ('max_credit_share',         0.5, 'Max share of an order that customer credit can pay'),
  ('platform_wallet',            0, 'Put your JazzCash/EasyPaisa number in text_value; customers and tailors send money here')
on conflict (key) do nothing;

create or replace function public.setting(k text) returns numeric
language sql stable security definer set search_path = public as $$
  select value from public.app_settings where key = k
$$;

-- ---------------------------------------------------------------------------
-- Profiles (one per login)
-- ---------------------------------------------------------------------------
create table if not exists public.profiles (
  id         uuid primary key references auth.users (id) on delete cascade,
  role       text not null default 'customer' check (role in ('customer','tailor','rider','admin')),
  name       text not null default '',
  phone      text,
  city       text,
  address    text,
  credit     numeric not null default 0,
  referral_code text unique,
  referred_by uuid references public.profiles (id),
  referral_rewarded boolean not null default false,
  created_at timestamptz not null default now()
);

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, role, name, phone, city, address, referral_code, referred_by)
  values (
    new.id,
    'customer',                                   -- never trust a role from the client
    coalesce(new.raw_user_meta_data->>'name', ''),
    new.raw_user_meta_data->>'phone',
    new.raw_user_meta_data->>'city',
    new.raw_user_meta_data->>'address',
    upper(substr(md5(new.id::text), 1, 6)),
    (select id from public.profiles where referral_code = upper(nullif(new.raw_user_meta_data->>'ref', '')))
  )
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'admin')
$$;

-- ---------------------------------------------------------------------------
-- Tailors
-- ---------------------------------------------------------------------------
create sequence if not exists public.tailor_seq start 101;

create table if not exists public.tailors (
  id               text primary key default ('TLR-' || nextval('public.tailor_seq')),
  owner_id         uuid unique references public.profiles (id) on delete set null,
  name             text not null,
  city             text not null,
  area             text,
  category         text not null default 'Men' check (category in ('Men','Women','Both')),
  phone            text,
  whatsapp         text,
  base_price       numeric not null default 1500 check (base_price > 0),
  express_fee      numeric not null default 450,
  turnaround_days  int not null default 3 check (turnaround_days between 1 and 30),
  women_empowerment boolean not null default false,
  commission_rate  numeric not null default 0.15 check (commission_rate between 0 and 0.5),
  status           text not null default 'active' check (status in ('active','paused')),
  pause_reason     text,
  max_active       int not null default 2,
  rating           numeric not null default 0,
  reviews_count    int not null default 0,
  completed_orders int not null default 0,
  balance          numeric not null default 0,  -- > 0 tailor owes platform, < 0 platform owes tailor
  good_reviews     int not null default 0,
  late_count       int not null default 0,
  flagged          boolean not null default false,   -- needs an admin look
  founding         boolean not null default false,
  promo_rate       numeric,
  promo_orders_left int not null default 0,
  referred_by      text references public.tailors (id),
  wallet_number    text,                             -- JazzCash/EasyPaisa/Raast number for payouts
  cnic_photo_url   text,
  shop_photo_url   text,
  data             jsonb not null default '{}'::jsonb,  -- extra fields the app shows (specialty, badges, ...)
  created_at       timestamptz not null default now()
);

-- Public listing without money fields
create or replace view public.public_tailors as
  select id, name, city, area, category, phone, whatsapp, base_price, express_fee,
         turnaround_days, women_empowerment, rating, reviews_count, completed_orders,
         (status = 'active') as available, founding, data
  from public.tailors;

-- ---------------------------------------------------------------------------
-- Orders
-- ---------------------------------------------------------------------------
create sequence if not exists public.order_seq start 10001;

create table if not exists public.orders (
  id                  text primary key default ('KS-' || nextval('public.order_seq')),
  customer_id         uuid not null references public.profiles (id),
  tailor_id           text references public.tailors (id),
  state               text not null default 'pending_accept'
                        check (state in ('pending_accept','active','delivered','cancelled','unassigned')),
  status_index        int not null default 0 check (status_index between 0 and 6),
  city                text not null,
  category            text,
  garment_type        text,
  express             boolean not null default false,
  payment_method      text not null default 'Cash on Delivery (COD)',
  prepaid             boolean not null default false,   -- paid to platform account (JazzCash/EasyPaisa)
  payment_ref         text,                             -- transaction id typed by customer
  total_price         numeric not null check (total_price >= 0),  -- what the customer pays (incl. booking fee, minus credit)
  credit_used         numeric not null default 0,
  booking_fee         numeric not null default 0,
  commission_rate     numeric not null default 0,
  platform_commission numeric not null default 0,
  tailor_payout       numeric not null default 0,
  accept_by           timestamptz,
  accepted_at         timestamptz,
  deadline            timestamptz,
  declined_tailors    text[] not null default '{}',
  broadcast           boolean not null default false,
  broadcast_at        timestamptz,
  admin_alerted       boolean not null default false,
  delivered_at        timestamptz,
  customer_confirmed  boolean not null default false,
  dispute             text,
  payout_released     boolean not null default false,
  reminder_sent       boolean not null default false,
  late_flagged        boolean not null default false,
  refund_due          numeric not null default 0,
  cancel_reason       text,
  reviewed            boolean not null default false,
  data                jsonb not null default '{}'::jsonb,  -- full order object from the app
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now()
);
-- Delivery code lives in its own table so only the customer can read it
create table if not exists public.order_secrets (
  order_id text primary key references public.orders (id) on delete cascade,
  otp_code text not null default lpad((floor(random() * 10000))::int::text, 4, '0')
);
create index if not exists orders_customer_idx on public.orders (customer_id);
create index if not exists orders_tailor_idx on public.orders (tailor_id, state);
create index if not exists orders_state_idx on public.orders (state);

create table if not exists public.chat_messages (
  id          bigserial primary key,
  order_id    text not null references public.orders (id) on delete cascade,
  sender_id   uuid references public.profiles (id),
  sender_role text not null check (sender_role in ('customer','tailor','system','admin')),
  sender_name text,
  body        text not null check (length(body) between 1 and 2000),
  created_at  timestamptz not null default now()
);
create index if not exists chat_order_idx on public.chat_messages (order_id);

create table if not exists public.reviews (
  id          bigserial primary key,
  order_id    text not null unique references public.orders (id) on delete cascade,
  tailor_id   text not null references public.tailors (id),
  customer_id uuid not null references public.profiles (id),
  stars       int not null check (stars between 1 and 5),
  tag         text,
  comment     text,
  created_at  timestamptz not null default now()
);

create table if not exists public.notifications (
  id         bigserial primary key,
  user_id    uuid not null references public.profiles (id) on delete cascade,
  order_id   text references public.orders (id) on delete cascade,
  kind       text not null,
  title      text not null,
  body       text,
  read       boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists notif_user_idx on public.notifications (user_id, read);

-- Tailor says "I sent X PKR commission by JazzCash, txn 123"; admin confirms.
create table if not exists public.commission_payments (
  id         bigserial primary key,
  tailor_id  text not null references public.tailors (id),
  amount     numeric not null check (amount > 0),
  method     text not null default 'JazzCash',
  txn_ref    text not null,
  status     text not null default 'pending' check (status in ('pending','confirmed','rejected')),
  created_at timestamptz not null default now(),
  decided_at timestamptz
);

-- Platform pays tailor (for prepaid orders)
create table if not exists public.payouts (
  id         bigserial primary key,
  tailor_id  text not null references public.tailors (id),
  amount     numeric not null check (amount > 0),
  method     text not null default 'JazzCash',
  txn_ref    text,
  created_at timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- Row level security: read your own data, write only through functions
-- ---------------------------------------------------------------------------
alter table public.app_settings        enable row level security;
alter table public.profiles            enable row level security;
alter table public.tailors             enable row level security;
alter table public.orders              enable row level security;
alter table public.chat_messages       enable row level security;
alter table public.reviews             enable row level security;
alter table public.notifications       enable row level security;
alter table public.commission_payments enable row level security;
alter table public.payouts             enable row level security;
alter table public.order_secrets       enable row level security;

create or replace function public.my_tailor_id() returns text
language sql stable security definer set search_path = public as $$
  select id from public.tailors where owner_id = auth.uid()
$$;

drop policy if exists settings_read on public.app_settings;
create policy settings_read on public.app_settings for select using (true);

drop policy if exists profiles_self on public.profiles;
create policy profiles_self on public.profiles for select
  using (id = auth.uid() or public.is_admin());

drop policy if exists tailors_owner on public.tailors;
create policy tailors_owner on public.tailors for select
  using (owner_id = auth.uid() or public.is_admin());

drop policy if exists orders_parties on public.orders;
create policy orders_parties on public.orders for select
  using (customer_id = auth.uid() or tailor_id = public.my_tailor_id() or public.is_admin()
         or (broadcast and tailor_id is null and state = 'pending_accept'
             and lower(city) = lower((select t.city from public.tailors t where t.owner_id = auth.uid() and t.status = 'active'))));

drop policy if exists secrets_customer on public.order_secrets;
create policy secrets_customer on public.order_secrets for select
  using (exists (select 1 from public.orders o where o.id = order_id and o.customer_id = auth.uid()));

drop policy if exists chat_parties on public.chat_messages;
create policy chat_parties on public.chat_messages for select
  using (exists (select 1 from public.orders o where o.id = order_id
                 and (o.customer_id = auth.uid() or o.tailor_id = public.my_tailor_id() or public.is_admin())));

drop policy if exists reviews_public on public.reviews;
create policy reviews_public on public.reviews for select using (true);

drop policy if exists notif_own on public.notifications;
create policy notif_own on public.notifications for select using (user_id = auth.uid());
drop policy if exists notif_mark_read on public.notifications;
create policy notif_mark_read on public.notifications for update
  using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists commpay_parties on public.commission_payments;
create policy commpay_parties on public.commission_payments for select
  using (tailor_id = public.my_tailor_id() or public.is_admin());

drop policy if exists payouts_parties on public.payouts;
create policy payouts_parties on public.payouts for select
  using (tailor_id = public.my_tailor_id() or public.is_admin());

revoke insert, update, delete on all tables in schema public from anon, authenticated;
grant select on all tables in schema public to anon, authenticated;
grant update (read) on public.notifications to authenticated;
grant select on public.public_tailors to anon, authenticated;

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------
create or replace function public.notify(p_user uuid, p_order text, p_kind text, p_title text, p_body text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_user is not null then
    insert into public.notifications (user_id, order_id, kind, title, body)
    values (p_user, p_order, p_kind, p_title, p_body);
  end if;
end $$;

create or replace function public.notify_admins(p_order text, p_kind text, p_title text, p_body text)
returns void language sql security definer set search_path = public as $$
  insert into public.notifications (user_id, order_id, kind, title, body)
  select id, p_order, p_kind, p_title, p_body from public.profiles where role = 'admin'
$$;

-- Pause a tailor and flag them for an admin look
create or replace function public.pause_tailor(p_tailor text, p_reason text, p_msg text)
returns void language plpgsql security definer set search_path = public as $$
declare t public.tailors;
begin
  update public.tailors set status = 'paused', pause_reason = p_reason, flagged = (p_reason <> 'commission_due')
  where id = p_tailor and status = 'active' returning * into t;
  if t.id is null then return; end if;
  perform public.notify(t.owner_id, null, 'paused', 'Your shop is paused', p_msg);
  if p_reason <> 'commission_due' then
    perform public.notify_admins(null, 'tailor_flagged', 'Tailor paused: ' || t.name || ' (' || t.id || ')', p_msg);
  end if;
end $$;

create or replace function public.tailor_owner(p_tailor text) returns uuid
language sql stable security definer set search_path = public as $$
  select owner_id from public.tailors where id = p_tailor
$$;

create or replace function public.system_chat(p_order text, p_text text) returns void
language sql security definer set search_path = public as $$
  insert into public.chat_messages (order_id, sender_role, sender_name, body)
  values (p_order, 'system', 'Kapra Silai', p_text)
$$;

-- Open orders a tailor is working on or deciding on
create or replace function public.tailor_load(p_tailor text) returns int
language sql stable security definer set search_path = public as $$
  select count(*)::int from public.orders
  where tailor_id = p_tailor and state in ('pending_accept','active')
$$;

-- Best available tailor: same city, right category, has capacity,
-- lowest workload first, then best rating (new tailors count as 4.5).
create or replace function public.match_tailor(p_city text, p_category text, p_exclude text[])
returns text language sql stable security definer set search_path = public as $$
  select t.id
  from public.tailors t
  where t.status = 'active'
    and lower(t.city) = lower(p_city)
    and (p_category is null or t.category = 'Both' or t.category = p_category)
    and not (t.id = any (coalesce(p_exclude, '{}')))
    and public.tailor_load(t.id) < t.max_active
  order by public.tailor_load(t.id) asc,
           case when t.reviews_count = 0 then 4.5 else t.rating end desc,
           random()
  limit 1
$$;

create or replace function public.tailor_available(p_tailor text, p_exclude text[]) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.tailors t
    where t.id = p_tailor and t.status = 'active'
      and not (t.id = any (coalesce(p_exclude, '{}')))
      and public.tailor_load(t.id) < t.max_active)
$$;

-- Recompute commission + payout from the tailor's rate
-- Commission is on the stitching price only; the booking fee goes to the platform.
create or replace function public.price_order(p_order text) returns void
language plpgsql security definer set search_path = public as $$
declare r numeric;
begin
  select case when t.promo_orders_left > 0 and t.promo_rate is not null then least(t.promo_rate, t.commission_rate)
              else t.commission_rate end into r
  from public.orders o left join public.tailors t on t.id = o.tailor_id where o.id = p_order;
  r := coalesce(r, public.setting('default_commission_rate'));
  update public.orders set
    commission_rate     = r,
    platform_commission = round((total_price + credit_used - booking_fee) * r) + booking_fee,
    tailor_payout       = (total_price + credit_used - booking_fee) - round((total_price + credit_used - booking_fee) * r),
    updated_at          = now()
  where id = p_order;
end $$;

-- Give the order to a tailor (preferred one if free, otherwise best match)
create or replace function public.assign_order(p_order text, p_preferred text default null)
returns text language plpgsql security definer set search_path = public as $$
declare
  o public.orders;
  chosen text;
begin
  select * into o from public.orders where id = p_order for update;

  -- Too many misses: offer to every free tailor in the city, first to accept wins
  if coalesce(array_length(o.declined_tailors, 1), 0) >= public.setting('broadcast_after_misses')
     and public.match_tailor(o.city, o.category, '{}') is not null then
    update public.orders set tailor_id = null, state = 'pending_accept', broadcast = true,
      broadcast_at = coalesce(broadcast_at, now()), accept_by = null, updated_at = now()
    where id = p_order;
    if not o.broadcast then
      perform public.notify(t.owner_id, p_order, 'new_order', 'Open order ' || p_order || ' - first to accept gets it',
        coalesce(o.garment_type, 'Stitching') || ' in ' || o.city || ', PKR ' || o.total_price)
      from public.tailors t
      where t.status = 'active' and lower(t.city) = lower(o.city)
        and (o.category is null or t.category in ('Both', o.category));
    end if;
    return null;
  end if;

  if p_preferred is not null and public.tailor_available(p_preferred, o.declined_tailors) then
    chosen := p_preferred;
  else
    chosen := public.match_tailor(o.city, o.category, o.declined_tailors);
  end if;

  if chosen is null then
    update public.orders set tailor_id = null, state = 'unassigned', accept_by = null, updated_at = now()
    where id = p_order;
    if o.state = 'unassigned' then return null; end if;  -- already told the customer
    perform public.notify(o.customer_id, p_order, 'searching',
      'Finding a tailor for ' || p_order,
      'All tailors in ' || o.city || ' are busy. We will assign one automatically as soon as one is free.');
    return null;
  end if;

  update public.orders set tailor_id = chosen, state = 'pending_accept',
    accept_by = now() + make_interval(mins => public.setting('accept_minutes')::int), updated_at = now()
  where id = p_order;
  perform public.price_order(p_order);
  perform public.notify(public.tailor_owner(chosen), p_order, 'new_order',
    'New order ' || p_order || ' - please accept',
    coalesce(o.garment_type, 'Stitching') || ', PKR ' || o.total_price || '. Accept within '
      || public.setting('accept_minutes')::int || ' minutes or it goes to another tailor.');
  return chosen;
end $$;

-- ---------------------------------------------------------------------------
-- App functions (called with supabase.rpc)
-- ---------------------------------------------------------------------------

-- Customer places an order. p = the app's order object.
create or replace function public.place_order(p jsonb) returns public.orders
language plpgsql security definer set search_path = public as $$
declare
  me public.profiles;
  pref text := nullif(nullif(p->>'tailorId', ''), 'AUTO');
  cat text := p->>'category';
  total numeric := greatest(0, coalesce((p->>'totalPrice')::numeric, 0));
  v_credit numeric;
  v_city text;
  fee numeric;
  pm text := coalesce(p->>'paymentMethod', 'Cash on Delivery (COD)');
  new_id text;
  result public.orders;
begin
  select * into me from public.profiles where id = auth.uid();
  if me.id is null then raise exception 'Please log in first'; end if;
  if total <= 0 then raise exception 'Order total must be more than 0'; end if;
  v_city := coalesce(nullif(p->>'city', ''), me.city, 'Multan');
  if (select count(*) from public.tailors where status = 'active' and lower(city) = lower(v_city))
       < public.setting('min_city_tailors') then
    raise exception 'Kapra Silai is coming soon to %. We are signing up tailors there now.', v_city;
  end if;
  if public.setting('require_prepay') = 1 then
    if pm ~* '^(cod|cash)|cash on delivery' then raise exception 'Please pay upfront with JazzCash or EasyPaisa.'; end if;
    if coalesce(p->>'paymentRef', '') = '' then raise exception 'Please enter the JazzCash/EasyPaisa transaction ID.'; end if;
  end if;
  fee := public.setting('booking_fee');
  total := total + fee;

  if cat is null and pref is not null then
    select case when category = 'Both' then null else category end into cat from public.tailors where id = pref;
  end if;

  v_credit := least(me.credit, round(total * public.setting('max_credit_share')));
  if v_credit > 0 then
    update public.profiles set credit = credit - v_credit where id = me.id;
  end if;

  insert into public.orders (customer_id, city, category, garment_type, express, payment_method,
                             prepaid, payment_ref, total_price, credit_used, booking_fee, data)
  values (
    me.id,
    v_city,
    cat,
    p->>'garmentType',
    coalesce((p->>'expressDelivery')::boolean, false),
    pm,
    pm !~* '^(cod|cash)|cash on delivery',
    nullif(p->>'paymentRef', ''),
    total - v_credit,
    v_credit,
    fee,
    p - 'otpCode' - 'platformCommission' - 'tailorPayout' - 'chatMessages'
  ) returning id into new_id;
  insert into public.order_secrets (order_id) values (new_id);

  perform public.assign_order(new_id, pref);
  perform public.notify(me.id, new_id, 'placed', 'Order ' || new_id || ' placed',
    'Your delivery code is shown in the order screen. Give it to the tailor only when you receive your clothes.');
  select * into result from public.orders where id = new_id;
  return result;
end $$;

-- Tailor accepts or declines an order offered to them
create or replace function public.tailor_respond(p_order text, p_accept boolean) returns public.orders
language plpgsql security definer set search_path = public as $$
declare
  o public.orders;
  t public.tailors;
  v_days int;
begin
  select * into o from public.orders where id = p_order for update;
  select * into t from public.tailors where owner_id = auth.uid();
  if o.id is not null and t.id is not null and o.state = 'pending_accept' and o.broadcast and o.tailor_id is null then
    -- open order: first tailor in the city to accept gets it
    if not p_accept then return o; end if;
    if t.status <> 'active' or lower(t.city) <> lower(o.city) or public.tailor_load(t.id) >= t.max_active then
      raise exception 'You cannot take more orders right now';
    end if;
    update public.orders set tailor_id = t.id where id = p_order;
    perform public.price_order(p_order);
    select * into o from public.orders where id = p_order;
  end if;
  if o.id is null or t.id is null or o.tailor_id is distinct from t.id or o.state <> 'pending_accept' then
    raise exception 'This order is not waiting for you (another tailor may have taken it)';
  end if;

  if p_accept then
    v_days := case when o.express then greatest(1, t.turnaround_days / 2) else t.turnaround_days end;
    update public.orders set state = 'active', accepted_at = now(),
      deadline = now() + make_interval(days => v_days), updated_at = now()
    where id = p_order;
    perform public.system_chat(p_order, t.name || ' accepted your order. Expected ready in ' || v_days || ' day(s).');
    perform public.notify(o.customer_id, p_order, 'accepted', 'Order ' || p_order || ' accepted',
      t.name || ' will stitch your order. WhatsApp: ' || coalesce(t.whatsapp, t.phone, '-'));
  else
    update public.orders set declined_tailors = array_append(declined_tailors, t.id) where id = p_order;
    perform public.assign_order(p_order, null);
  end if;
  select * into o from public.orders where id = p_order;
  return o;
end $$;

-- Tailor moves the order to the next stage. Delivery (stage 6) needs the customer's OTP.
create or replace function public.advance_order(p_order text, p_otp text default null) returns public.orders
language plpgsql security definer set search_path = public as $$
declare
  o public.orders;
  t public.tailors;
  next_idx int;
  stages text[] := array['Pickup Assigned','Fabric Picked Up','Cutting & Naap','Stitching',
                         'QC & Pressing','Out for Delivery','Delivered'];
begin
  select * into o from public.orders where id = p_order for update;
  select * into t from public.tailors where id = o.tailor_id;
  if o.id is null or o.state <> 'active' then raise exception 'Order is not in progress'; end if;
  if not (t.owner_id = auth.uid() or public.is_admin()) then raise exception 'Not your order'; end if;

  next_idx := o.status_index + 1;
  if next_idx = 6 then
    if p_otp is null or p_otp is distinct from (select otp_code from public.order_secrets where order_id = p_order) then
      raise exception 'Wrong delivery code. Ask the customer for the 4-digit code in their app.';
    end if;
    update public.orders set status_index = 6, state = 'delivered', delivered_at = now(),
      payout_released = not o.prepaid, updated_at = now() where id = p_order;
    -- Cash orders: tailor collected the money and owes the platform its share now.
    -- Prepaid orders: the payout is released later (customer confirms, or after the hold time).
    update public.tailors set
      balance = balance + case when o.prepaid then 0 else o.total_price - o.tailor_payout end,
      completed_orders = completed_orders + 1,
      promo_orders_left = greatest(0, promo_orders_left - 1)
    where id = t.id;
    perform public.reward_referrals(p_order);
    perform public.notify(o.customer_id, p_order, 'delivered', 'Order ' || p_order || ' delivered',
      'Please rate ' || t.name || '. Something wrong? Report it within '
      || public.setting('payout_hold_hours')::int || ' hours in My Account.');
  else
    update public.orders set status_index = next_idx, updated_at = now() where id = p_order;
    perform public.notify(o.customer_id, p_order, 'status', 'Order ' || p_order || ': ' || stages[next_idx + 1], null);
  end if;
  perform public.system_chat(p_order, 'Status: ' || stages[next_idx + 1]);
  select * into o from public.orders where id = p_order;
  return o;
end $$;

-- Customer cancels. Allowed before cutting starts (stage < 2).
create or replace function public.cancel_order(p_order text, p_reason text default null) returns public.orders
language plpgsql security definer set search_path = public as $$
declare o public.orders;
begin
  select * into o from public.orders where id = p_order for update;
  if o.id is null or (o.customer_id <> auth.uid() and not public.is_admin()) then raise exception 'Not your order'; end if;
  if o.state in ('delivered','cancelled') then raise exception 'Order already closed'; end if;
  if o.status_index >= 2 and not public.is_admin() then
    raise exception 'Cutting has started, so this order can no longer be cancelled. Please chat with your tailor.';
  end if;
  update public.orders set state = 'cancelled', cancel_reason = coalesce(p_reason, 'Cancelled by customer'),
    refund_due = case when prepaid then total_price else 0 end, updated_at = now()
  where id = p_order;
  update public.profiles set credit = credit + o.credit_used where id = o.customer_id;
  perform public.notify(public.tailor_owner(o.tailor_id), p_order, 'cancelled', 'Order ' || p_order || ' cancelled', p_reason);
  select * into o from public.orders where id = p_order;
  return o;
end $$;

create or replace function public.send_chat(p_order text, p_text text) returns public.chat_messages
language plpgsql security definer set search_path = public as $$
declare
  o public.orders;
  role text;
  nm text;
  m public.chat_messages;
begin
  select * into o from public.orders where id = p_order;
  if o.customer_id = auth.uid() then
    role := 'customer'; select name into nm from public.profiles where id = auth.uid();
  elsif o.tailor_id = public.my_tailor_id() then
    role := 'tailor'; select name into nm from public.tailors where id = o.tailor_id;
  elsif public.is_admin() then
    role := 'admin'; nm := 'Kapra Silai Support';
  else
    raise exception 'Not your order';
  end if;
  insert into public.chat_messages (order_id, sender_id, sender_role, sender_name, body)
  values (p_order, auth.uid(), role, nm, p_text) returning * into m;
  perform public.notify(case when role = 'customer' then public.tailor_owner(o.tailor_id) else o.customer_id end,
    p_order, 'chat', 'Message on ' || p_order, left(p_text, 140));
  return m;
end $$;

-- Customer reviews a delivered order. Low average rating pauses the tailor automatically.
create or replace function public.submit_review(p_order text, p_stars int, p_tag text, p_comment text)
returns void language plpgsql security definer set search_path = public as $$
declare o public.orders; t public.tailors;
begin
  select * into o from public.orders where id = p_order;
  if o.customer_id is distinct from auth.uid() then raise exception 'Not your order'; end if;
  if o.state <> 'delivered' then raise exception 'You can review after delivery'; end if;
  insert into public.reviews (order_id, tailor_id, customer_id, stars, tag, comment)
  values (p_order, o.tailor_id, o.customer_id, p_stars, p_tag, p_comment);
  update public.orders set reviewed = true where id = p_order;
  update public.tailors set
    rating = round(((rating * reviews_count) + p_stars)::numeric / (reviews_count + 1), 2),
    reviews_count = reviews_count + 1,
    good_reviews = good_reviews + case when p_stars >= 4 then 1 else 0 end
  where id = o.tailor_id returning * into t;
  if t.reviews_count >= public.setting('low_rating_min_reviews') and t.rating < public.setting('low_rating') then
    perform public.pause_tailor(t.id, 'low_rating',
      'Your rating fell below ' || public.setting('low_rating') || '. Kapra Silai will contact you.');
  end if;
end $$;

-- Any logged-in user can open a tailor shop (self-serve, starts on probation)
create or replace function public.register_tailor(p jsonb) returns public.tailors
language plpgsql security definer set search_path = public as $$
declare
  t public.tailors;
  women boolean := coalesce((p->>'womenEmpowerment')::boolean, false);
  is_founding boolean;
begin
  if auth.uid() is null then raise exception 'Please log in first'; end if;
  is_founding := (now() at time zone 'Asia/Karachi')::date <= to_date(public.setting('founding_until')::bigint::text, 'YYYYMMDD')
                 and (select count(*) from public.tailors where founding) < public.setting('founding_slots');
  if exists (select 1 from public.tailors where owner_id = auth.uid()) then
    raise exception 'You already have a tailor shop';
  end if;
  if coalesce(p->>'name', '') = '' or coalesce(p->>'city', '') = '' then
    raise exception 'Shop name and city are required';
  end if;
  insert into public.tailors (owner_id, name, city, area, category, phone, whatsapp, base_price, express_fee,
                              turnaround_days, women_empowerment, commission_rate, max_active,
                              founding, referred_by, wallet_number,
                              cnic_photo_url, shop_photo_url, data)
  values (
    auth.uid(), p->>'name', p->>'city', p->>'area',
    coalesce(nullif(p->>'category', ''), 'Men'),
    p->>'phone', regexp_replace(coalesce(p->>'whatsapp', p->>'phone', ''), '[^0-9]', '', 'g'),
    coalesce((p->>'basePrice')::numeric, 1500),
    coalesce((p->>'expressFee')::numeric, 450),
    coalesce((p->>'turnaroundDays')::int, 3),
    women,
    case when is_founding then public.setting('founding_rate')
         when women then public.setting('women_commission_rate')
         else public.setting('default_commission_rate') end,
    public.setting('probation_max_active')::int,
    is_founding,
    (select id from public.tailors where id = upper(nullif(p->>'referralTailorId', ''))),
    nullif(regexp_replace(coalesce(p->>'walletNumber', p->>'whatsapp', p->>'phone', ''), '[^0-9]', '', 'g'), ''),
    p->>'cnicPhotoUrl', p->>'shopPhotoUrl',
    coalesce(p->'data', '{}'::jsonb)
  ) returning * into t;
  update public.profiles set role = 'tailor' where id = auth.uid() and role = 'customer';
  return t;
end $$;

-- Tailor edits their own shop (prices, phone, photos). Money and status fields stay server-only.
create or replace function public.update_my_shop(p jsonb) returns public.tailors
language plpgsql security definer set search_path = public as $$
declare t public.tailors;
begin
  update public.tailors set
    name            = coalesce(nullif(p->>'name', ''), name),
    area            = coalesce(p->>'area', area),
    phone           = coalesce(p->>'phone', phone),
    whatsapp        = coalesce(regexp_replace(p->>'whatsapp', '[^0-9]', '', 'g'), whatsapp),
    base_price      = coalesce((p->>'basePrice')::numeric, base_price),
    express_fee     = coalesce((p->>'expressFee')::numeric, express_fee),
    turnaround_days = coalesce((p->>'turnaroundDays')::int, turnaround_days),
    cnic_photo_url  = coalesce(p->>'cnicPhotoUrl', cnic_photo_url),
    shop_photo_url  = coalesce(p->>'shopPhotoUrl', shop_photo_url),
    wallet_number   = coalesce(regexp_replace(p->>'walletNumber', '[^0-9]', '', 'g'), wallet_number),
    data            = data || coalesce(p->'data', '{}'::jsonb)
  where owner_id = auth.uid() returning * into t;
  if t.id is null then raise exception 'You do not have a tailor shop'; end if;
  return t;
end $$;

create or replace function public.update_my_profile(p jsonb) returns public.profiles
language plpgsql security definer set search_path = public as $$
declare me public.profiles;
begin
  update public.profiles set
    name = coalesce(nullif(p->>'name', ''), name),
    city = coalesce(p->>'city', city),
    address = coalesce(p->>'address', address)
  where id = auth.uid() returning * into me;
  return me;
end $$;

-- Tailor reports paying their commission (JazzCash / EasyPaisa to the platform number)
create or replace function public.report_commission_payment(p_amount numeric, p_method text, p_txn text)
returns public.commission_payments language plpgsql security definer set search_path = public as $$
declare tid text := public.my_tailor_id(); r public.commission_payments;
begin
  if tid is null then raise exception 'You do not have a tailor shop'; end if;
  insert into public.commission_payments (tailor_id, amount, method, txn_ref)
  values (tid, p_amount, coalesce(p_method, 'JazzCash'), p_txn) returning * into r;
  return r;
end $$;

-- Admin: confirm or reject a commission payment after checking the JazzCash/EasyPaisa SMS
create or replace function public.admin_decide_commission_payment(p_id bigint, p_confirm boolean)
returns void language plpgsql security definer set search_path = public as $$
declare r public.commission_payments;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  update public.commission_payments set status = case when p_confirm then 'confirmed' else 'rejected' end,
    decided_at = now() where id = p_id and status = 'pending' returning * into r;
  if r.id is not null and p_confirm then
    update public.tailors set balance = balance - r.amount where id = r.tailor_id;
  end if;
  perform public.run_automation();  -- unpauses the tailor right away if now under the limit
end $$;

-- Admin: record money sent to a tailor
create or replace function public.admin_record_payout(p_tailor text, p_amount numeric, p_method text, p_txn text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  insert into public.payouts (tailor_id, amount, method, txn_ref) values (p_tailor, p_amount, p_method, p_txn);
  update public.tailors set balance = balance + p_amount where id = p_tailor;
  perform public.notify(public.tailor_owner(p_tailor), null, 'payout', 'Payout sent: PKR ' || p_amount,
    coalesce(p_method, '') || ' ' || coalesce(p_txn, ''));
end $$;

-- Tailor earnings for a month (default: this month, Pakistan time)
create or replace function public.my_earnings(p_month date default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  tid text := public.my_tailor_id();
  m date := date_trunc('month', coalesce(p_month, (now() at time zone 'Asia/Karachi')::date));
  res jsonb;
begin
  if tid is null then raise exception 'You do not have a tailor shop'; end if;
  select jsonb_build_object(
    'month', to_char(m, 'YYYY-MM'),
    'delivered_orders', count(*),
    'sales', coalesce(sum(total_price + credit_used), 0),
    'commission', coalesce(sum(platform_commission), 0),
    'your_earnings', coalesce(sum(tailor_payout), 0),
    'balance', (select balance from public.tailors where id = tid),
    'status', (select status from public.tailors where id = tid),
    'pause_reason', (select pause_reason from public.tailors where id = tid),
    'open_orders', public.tailor_load(tid)
  ) into res
  from public.orders
  where tailor_id = tid and state = 'delivered'
    and (updated_at at time zone 'Asia/Karachi')::date >= m
    and (updated_at at time zone 'Asia/Karachi')::date < (m + interval '1 month');
  return res;
end $$;

-- Admin dashboard numbers for a month
create or replace function public.admin_summary(p_month date default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  m date := date_trunc('month', coalesce(p_month, (now() at time zone 'Asia/Karachi')::date));
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  return jsonb_build_object(
    'month', to_char(m, 'YYYY-MM'),
    'orders', (select count(*) from public.orders where created_at >= m and created_at < m + interval '1 month'),
    'delivered', (select count(*) from public.orders where state = 'delivered' and updated_at >= m and updated_at < m + interval '1 month'),
    'sales', (select coalesce(sum(total_price + credit_used), 0) from public.orders where state = 'delivered' and updated_at >= m and updated_at < m + interval '1 month'),
    'commission_earned', (select coalesce(sum(platform_commission), 0) from public.orders where state = 'delivered' and updated_at >= m and updated_at < m + interval '1 month'),
    'commission_owed_by_tailors', (select coalesce(sum(balance), 0) from public.tailors where balance > 0),
    'payouts_due_to_tailors', (select coalesce(-sum(balance), 0) from public.tailors where balance < 0),
    'refunds_due', (select coalesce(sum(refund_due), 0) from public.orders where refund_due > 0),
    'pending_commission_payments', (select count(*) from public.commission_payments where status = 'pending'),
    'tailors_active', (select count(*) from public.tailors where status = 'active'),
    'tailors_paused', (select count(*) from public.tailors where status = 'paused'),
    'unassigned_orders', (select count(*) from public.orders where state = 'unassigned' or (broadcast and tailor_id is null and state = 'pending_accept')),
    'open_disputes', (select count(*) from public.orders where dispute is not null and not payout_released),
    'tailors_flagged', (select count(*) from public.tailors where flagged),
    'booking_fees', (select coalesce(sum(booking_fee), 0) from public.orders where state = 'delivered' and updated_at >= m and updated_at < m + interval '1 month')
  );
end $$;

-- Referral rewards after a first delivered order (stops fake signups)
create or replace function public.reward_referrals(p_order text) returns void
language plpgsql security definer set search_path = public as $$
declare o public.orders; c public.profiles; t public.tailors;
begin
  select * into o from public.orders where id = p_order;
  -- customer referral: both get credit
  select * into c from public.profiles where id = o.customer_id;
  if c.referred_by is not null and not c.referral_rewarded then
    update public.profiles set credit = credit + public.setting('referral_credit') where id in (c.id, c.referred_by);
    update public.profiles set referral_rewarded = true where id = c.id;
    perform public.notify(c.referred_by, null, 'referral', 'You earned PKR ' || public.setting('referral_credit'),
      c.name || ' completed their first order. Credit added for your next order.');
    perform public.notify(c.id, null, 'referral', 'You earned PKR ' || public.setting('referral_credit'),
      'Referral credit added for your next order.');
  end if;
  -- tailor referral: referrer gets a lower rate for some orders after the new tailor's first delivery
  select * into t from public.tailors where id = o.tailor_id;
  if t.referred_by is not null and t.completed_orders = 1 then
    update public.tailors set promo_rate = public.setting('referral_tailor_rate'),
      promo_orders_left = promo_orders_left + public.setting('referral_tailor_orders')::int
    where id = t.referred_by;
    perform public.notify(public.tailor_owner(t.referred_by), null, 'referral', 'Referral bonus unlocked',
      'Your next ' || public.setting('referral_tailor_orders')::int || ' orders have '
      || round(public.setting('referral_tailor_rate') * 100) || '% commission.');
  end if;
end $$;

-- Customer: "I got my clothes, all good" (releases the tailor's payout now)
create or replace function public.confirm_received(p_order text) returns void
language plpgsql security definer set search_path = public as $$
declare o public.orders;
begin
  select * into o from public.orders where id = p_order for update;
  if o.customer_id is distinct from auth.uid() then raise exception 'Not your order'; end if;
  if o.state <> 'delivered' then raise exception 'Order is not delivered yet'; end if;
  update public.orders set customer_confirmed = true, dispute = null where id = p_order;
  perform public.release_payout(p_order);
end $$;

-- Customer: report a problem after delivery (holds the payout for admin)
create or replace function public.report_problem(p_order text, p_text text) returns void
language plpgsql security definer set search_path = public as $$
declare o public.orders;
begin
  select * into o from public.orders where id = p_order for update;
  if o.customer_id is distinct from auth.uid() then raise exception 'Not your order'; end if;
  if o.payout_released and o.prepaid then raise exception 'Too late to report. Please chat with your tailor for alteration.'; end if;
  update public.orders set dispute = coalesce(nullif(p_text, ''), 'Problem reported') where id = p_order;
  perform public.notify(public.tailor_owner(o.tailor_id), p_order, 'dispute', 'Customer reported a problem on ' || p_order, p_text);
  perform public.notify_admins(p_order, 'dispute', 'Dispute on ' || p_order, p_text);
end $$;

create or replace function public.release_payout(p_order text) returns void
language plpgsql security definer set search_path = public as $$
declare o public.orders;
begin
  update public.orders set payout_released = true
  where id = p_order and state = 'delivered' and prepaid and not payout_released
  returning * into o;
  if o.id is not null then
    update public.tailors set balance = balance - o.tailor_payout where id = o.tailor_id;
    perform public.notify(public.tailor_owner(o.tailor_id), p_order, 'payout_ready',
      'PKR ' || o.tailor_payout || ' added to your payout', 'It will be in the next daily payout.');
  end if;
end $$;

-- Admin: close a dispute (release = pay the tailor, refund = give the money back to the customer)
create or replace function public.admin_resolve_dispute(p_order text, p_release boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  if p_release then
    update public.orders set dispute = null where id = p_order;
    perform public.release_payout(p_order);
  else
    update public.orders set dispute = dispute || ' [refunded]', refund_due = total_price, payout_released = true
    where id = p_order;
  end if;
end $$;

-- Admin: today's payout list for Raast / JazzCash transfers
create or replace function public.admin_payout_list() returns table (tailor_id text, name text, wallet_number text, amount numeric)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  return query select t.id, t.name, coalesce(nullif(t.wallet_number, ''), t.whatsapp, t.phone), -t.balance
               from public.tailors t where t.balance < 0 order by t.balance;
end $$;

-- Admin: reopen a paused tailor after review
create or replace function public.admin_reopen_tailor(p_tailor text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  update public.tailors set status = 'active', pause_reason = null, flagged = false, late_count = 0 where id = p_tailor;
  perform public.notify(public.tailor_owner(p_tailor), null, 'reopened', 'Shop reopened', 'You will receive new orders again.');
end $$;

-- ---------------------------------------------------------------------------
-- Automation (runs every 5 minutes)
-- ---------------------------------------------------------------------------
create or replace function public.run_automation() returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  r record;
  n_timeouts int := 0; n_retried int := 0; n_late int := 0; n_reminders int := 0; n_auto_cancel int := 0;
begin
  -- 1. Tailor did not accept in time -> next tailor
  for r in select id, tailor_id from public.orders
           where state = 'pending_accept' and not broadcast and accept_by < now() for update skip locked loop
    update public.orders set declined_tailors = array_append(declined_tailors, r.tailor_id) where id = r.id;
    perform public.notify(public.tailor_owner(r.tailor_id), r.id, 'missed', 'Missed order ' || r.id,
      'You did not accept in time, so it went to another tailor.');
    perform public.assign_order(r.id, null);
    n_timeouts := n_timeouts + 1;
  end loop;

  -- 2. Waiting orders: try again, or cancel after the limit
  for r in select id, customer_id, created_at from public.orders where state = 'unassigned' for update skip locked loop
    if r.created_at < now() - make_interval(hours => public.setting('unassigned_cancel_hours')::int) then
      update public.orders set state = 'cancelled', cancel_reason = 'No tailor available',
        refund_due = case when prepaid then total_price else 0 end, updated_at = now() where id = r.id;
      update public.profiles p set credit = p.credit + o.credit_used from public.orders o
        where o.id = r.id and p.id = o.customer_id;
      perform public.notify(r.customer_id, r.id, 'cancelled', 'Order ' || r.id || ' cancelled',
        'Sorry, no tailor was free. Any payment will be refunded.');
      n_auto_cancel := n_auto_cancel + 1;
    elsif public.assign_order(r.id, null) is not null then
      n_retried := n_retried + 1;
    end if;
  end loop;

  -- 2b. Open (broadcast) orders nobody took: tell admin once
  for r in select id, city from public.orders
           where state = 'pending_accept' and broadcast and tailor_id is null and not admin_alerted
             and broadcast_at < now() - make_interval(hours => public.setting('admin_alert_hours')::int) loop
    update public.orders set admin_alerted = true where id = r.id;
    perform public.notify_admins(r.id, 'stuck_order', 'No tailor took ' || r.id,
      'Open to all tailors in ' || r.city || ' for ' || public.setting('admin_alert_hours')::int || ' hours.');
  end loop;
  for r in select id, customer_id from public.orders
           where state = 'pending_accept' and broadcast and tailor_id is null
             and created_at < now() - make_interval(hours => public.setting('unassigned_cancel_hours')::int) loop
    update public.orders set state = 'cancelled', cancel_reason = 'No tailor available',
      refund_due = case when prepaid then total_price else 0 end, updated_at = now() where id = r.id;
    perform public.notify(r.customer_id, r.id, 'cancelled', 'Order ' || r.id || ' cancelled',
      'Sorry, no tailor was free. Any payment will be refunded.');
    n_auto_cancel := n_auto_cancel + 1;
  end loop;

  -- 3. Reminder before deadline
  for r in select id, tailor_id from public.orders
           where state = 'active' and not reminder_sent
             and deadline < now() + make_interval(hours => public.setting('reminder_hours')::int) loop
    update public.orders set reminder_sent = true where id = r.id;
    perform public.notify(public.tailor_owner(r.tailor_id), r.id, 'reminder', 'Order ' || r.id || ' is due soon',
      'Deadline in less than ' || public.setting('reminder_hours')::int || ' hours.');
    n_reminders := n_reminders + 1;
  end loop;

  -- 4. Late orders: credit the customer; if fabric was never picked up, give it to another tailor
  for r in select id, customer_id, tailor_id, status_index from public.orders
           where state = 'active' and deadline < now() and not late_flagged for update skip locked loop
    update public.orders set late_flagged = true where id = r.id;
    update public.profiles set credit = credit + public.setting('late_credit') where id = r.customer_id;
    update public.tailors set late_count = late_count + 1 where id = r.tailor_id;
    if (select late_count from public.tailors where id = r.tailor_id) >= public.setting('late_pause_count') then
      perform public.pause_tailor(r.tailor_id, 'late_orders',
        'You were late on ' || public.setting('late_pause_count')::int || ' orders. Kapra Silai will contact you.');
    end if;
    perform public.notify(r.customer_id, r.id, 'late', 'Order ' || r.id || ' is late',
      'Sorry! PKR ' || public.setting('late_credit') || ' credit was added to your account for your next order.');
    if r.status_index = 0 then
      update public.orders set declined_tailors = array_append(declined_tailors, r.tailor_id),
        state = 'pending_accept', accepted_at = null, deadline = null, reminder_sent = false, late_flagged = false
      where id = r.id;
      perform public.notify(public.tailor_owner(r.tailor_id), r.id, 'reassigned', 'Order ' || r.id || ' moved',
        'You did not start this order before the deadline, so it was given to another tailor.');
      perform public.assign_order(r.id, null);
    end if;
    n_late := n_late + 1;
  end loop;

  -- 5. Unpaid commission: pause above the limit, reopen when paid
  for r in select id, owner_id, balance from public.tailors
           where status = 'active' and balance > public.setting('owed_limit') loop
    perform public.pause_tailor(r.id, 'commission_due',
      'You owe PKR ' || r.balance || '. Send it by JazzCash/EasyPaisa and enter the transaction ID in the app to reopen.');
  end loop;
  for r in select id, owner_id from public.tailors
           where status = 'paused' and pause_reason = 'commission_due' and balance <= public.setting('owed_limit') loop
    update public.tailors set status = 'active', pause_reason = null where id = r.id;
    perform public.notify(r.owner_id, null, 'reopened', 'Shop reopened', 'Thank you. You will receive new orders again.');
  end loop;

  -- 6. Probation finished -> more open orders allowed
  update public.tailors set max_active = public.setting('normal_max_active')::int
  where max_active < public.setting('normal_max_active')
    and good_reviews >= public.setting('probation_good_reviews');

  -- 7. Prepaid payouts: release after the hold time unless there is a dispute
  for r in select id from public.orders
           where state = 'delivered' and prepaid and not payout_released and dispute is null
             and delivered_at < now() - make_interval(hours => public.setting('payout_hold_hours')::int) loop
    perform public.release_payout(r.id);
  end loop;

  -- 8. Founding rate ends
  update public.tailors set commission_rate = public.setting('default_commission_rate')
  where founding and commission_rate = public.setting('founding_rate')
    and (now() at time zone 'Asia/Karachi')::date > to_date(public.setting('founding_until')::bigint::text, 'YYYYMMDD');

  return jsonb_build_object('timeouts', n_timeouts, 'retried', n_retried, 'late', n_late,
                            'reminders', n_reminders, 'auto_cancelled', n_auto_cancel);
end $$;

-- ---------------------------------------------------------------------------
-- Permissions on functions
-- ---------------------------------------------------------------------------
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function
  public.place_order(jsonb),
  public.tailor_respond(text, boolean),
  public.advance_order(text, text),
  public.cancel_order(text, text),
  public.send_chat(text, text),
  public.submit_review(text, int, text, text),
  public.register_tailor(jsonb),
  public.update_my_shop(jsonb),
  public.update_my_profile(jsonb),
  public.report_commission_payment(numeric, text, text),
  public.admin_decide_commission_payment(bigint, boolean),
  public.admin_record_payout(text, numeric, text, text),
  public.my_earnings(date),
  public.confirm_received(text),
  public.report_problem(text, text),
  public.admin_resolve_dispute(text, boolean),
  public.admin_payout_list(),
  public.admin_reopen_tailor(text),
  public.admin_summary(date),
  public.my_tailor_id(),
  public.is_admin()
to authenticated;
-- RLS policies call these internally
grant execute on function public.my_tailor_id(), public.is_admin(), public.setting(text) to anon, authenticated;

-- ---------------------------------------------------------------------------
-- Live updates for the app
-- ---------------------------------------------------------------------------
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    begin alter publication supabase_realtime add table public.orders; exception when duplicate_object then null; end;
    begin alter publication supabase_realtime add table public.notifications; exception when duplicate_object then null; end;
    begin alter publication supabase_realtime add table public.chat_messages; exception when duplicate_object then null; end;
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- Schedule automation every 5 minutes (pg_cron is free on Supabase)
-- ---------------------------------------------------------------------------
do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'kapra-automation';
  perform cron.schedule('kapra-automation', '*/5 * * * *', 'select public.run_automation()');
exception when others then
  raise notice 'pg_cron not available (%). Enable it under Database -> Extensions, then re-run this block.', sqlerrm;
end $$;
