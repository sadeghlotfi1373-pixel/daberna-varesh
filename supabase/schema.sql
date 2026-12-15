-- Daberna Varesh: initial Supabase database foundation
-- Apply this file in Supabase SQL Editor only after creating a project.
-- Monetary balances are integer toman amounts. Never trust client-side balance values.

create extension if not exists pgcrypto;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text not null unique,
  phone text,
  balance_toman bigint not null default 0 check (balance_toman >= 0),
  created_at timestamptz not null default now()
);

create table if not exists public.rooms (
  id smallint primary key check (id between 1 and 8),
  name text not null,
  room_type text not null check (room_type in ('normal','special')),
  card_price_toman bigint not null check (card_price_toman > 0),
  capacity integer not null check (capacity > 0),
  min_cards_per_purchase integer not null,
  max_cards_per_purchase integer not null,
  timer_seconds integer not null default 180 check (timer_seconds > 0),
  minimum_to_start integer not null check (minimum_to_start > 0),
  daily_target integer not null check (daily_target > 0),
  daily_prize_toman bigint not null default 0 check (daily_prize_toman >= 0),
  is_enabled boolean not null default true,
  check (min_cards_per_purchase > 0 and max_cards_per_purchase >= min_cards_per_purchase),
  check (minimum_to_start <= capacity)
);

insert into public.rooms
(id,name,room_type,card_price_toman,capacity,min_cards_per_purchase,max_cards_per_purchase,minimum_to_start,daily_target,daily_prize_toman)
values
(1,'عادی ۵ تومانی','normal',5,30,1,5,20,35,300),
(2,'عادی ۱۰ تومانی','normal',10,30,1,5,20,45,400),
(3,'عادی ۲۰ تومانی','normal',20,30,1,5,20,60,500),
(4,'عادی ۳۰ تومانی','normal',30,30,1,5,20,80,800),
(5,'ویژه ۵۰ تومانی','special',50,120,5,20,60,100,2000000),
(6,'ویژه ۱۰۰ تومانی','special',100,120,5,20,60,100,5000000),
(7,'ویژه ۱۵۰ تومانی','special',150,120,5,20,60,100,6000000),
(8,'ویژه ۲۰۰ تومانی','special',200,120,5,20,60,100,7000000)
on conflict (id) do update set
 name=excluded.name, room_type=excluded.room_type,
 card_price_toman=excluded.card_price_toman, capacity=excluded.capacity,
 min_cards_per_purchase=excluded.min_cards_per_purchase,
 max_cards_per_purchase=excluded.max_cards_per_purchase,
 minimum_to_start=excluded.minimum_to_start,
 daily_target=excluded.daily_target,
 daily_prize_toman=excluded.daily_prize_toman;

create table if not exists public.rounds (
  id uuid primary key default gen_random_uuid(),
  room_id smallint not null references public.rooms(id),
  round_number bigint generated always as identity,
  status text not null default 'selling'
    check (status in ('selling','running','completed','cancelled')),
  sold_cards integer not null default 0 check (sold_cards >= 0),
  timer_attempt integer not null default 1 check (timer_attempt between 1 and 3),
  selling_started_at timestamptz not null default now(),
  started_at timestamptz,
  completed_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists rounds_room_status_idx on public.rounds(room_id,status);
create unique index if not exists one_selling_round_per_room
  on public.rounds(room_id) where status='selling';

create table if not exists public.tickets (
  id uuid primary key default gen_random_uuid(),
  round_id uuid not null references public.rounds(id),
  user_id uuid not null references public.profiles(id),
  ticket_number integer not null,
  numbers smallint[] not null,
  purchase_price_toman bigint not null check (purchase_price_toman > 0),
  is_free boolean not null default false,
  created_at timestamptz not null default now(),
  unique(round_id,ticket_number),
  check (cardinality(numbers)=15)
);
create index if not exists tickets_user_round_idx on public.tickets(user_id,round_id);

create table if not exists public.drawn_numbers (
  round_id uuid not null references public.rounds(id),
  draw_order smallint not null check (draw_order between 1 and 90),
  number smallint not null check (number between 1 and 90),
  drawn_at timestamptz not null default now(),
  primary key(round_id,draw_order),
  unique(round_id,number)
);

create table if not exists public.wallet_transactions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id),
  kind text not null check (kind in ('deposit','withdrawal','ticket_purchase','prize','refund','referral','admin_share')),
  amount_toman bigint not null check (amount_toman > 0),
  status text not null default 'pending'
    check (status in ('pending','confirmed','rejected','paid','refunded')),
  currency text,
  network text,
  tx_hash text,
  wallet_address text,
  related_round_id uuid references public.rounds(id),
  created_at timestamptz not null default now(),
  confirmed_at timestamptz
);
create index if not exists wallet_transactions_user_idx
  on public.wallet_transactions(user_id,created_at desc);

create table if not exists public.round_prizes (
  id uuid primary key default gen_random_uuid(),
  round_id uuid not null references public.rounds(id),
  user_id uuid not null references public.profiles(id),
  prize_type text not null check (prize_type in ('line','two_line','full')),
  amount_toman bigint not null check (amount_toman >= 0),
  created_at timestamptz not null default now()
);

create table if not exists public.daily_awards (
  id uuid primary key default gen_random_uuid(),
  room_id smallint not null references public.rooms(id),
  award_date date not null,
  user_id uuid not null references public.profiles(id),
  rank smallint not null check (rank between 1 and 3),
  amount_toman bigint not null check (amount_toman >= 0),
  created_at timestamptz not null default now(),
  unique(room_id,award_date,user_id)
);

create table if not exists public.support_messages (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id),
  sender_role text not null check (sender_role in ('user','support')),
  message text not null,
  created_at timestamptz not null default now()
);

-- Enable row-level security. Policies intentionally expose only a user's own private records.
alter table public.profiles enable row level security;
alter table public.rooms enable row level security;
alter table public.rounds enable row level security;
alter table public.tickets enable row level security;
alter table public.drawn_numbers enable row level security;
alter table public.wallet_transactions enable row level security;
alter table public.round_prizes enable row level security;
alter table public.daily_awards enable row level security;
alter table public.support_messages enable row level security;

drop policy if exists "profiles read own" on public.profiles;
create policy "profiles read own" on public.profiles for select to authenticated using (id=auth.uid());
drop policy if exists "rooms readable" on public.rooms;
create policy "rooms readable" on public.rooms for select to authenticated using (true);
drop policy if exists "rounds readable" on public.rounds;
create policy "rounds readable" on public.rounds for select to authenticated using (true);
drop policy if exists "tickets read own" on public.tickets;
create policy "tickets read own" on public.tickets for select to authenticated using (user_id=auth.uid());
drop policy if exists "drawn numbers readable" on public.drawn_numbers;
create policy "drawn numbers readable" on public.drawn_numbers for select to authenticated using (true);
drop policy if exists "wallet read own" on public.wallet_transactions;
create policy "wallet read own" on public.wallet_transactions for select to authenticated using (user_id=auth.uid());
drop policy if exists "prizes read own" on public.round_prizes;
create policy "prizes read own" on public.round_prizes for select to authenticated using (user_id=auth.uid());
drop policy if exists "daily awards read own" on public.daily_awards;
create policy "daily awards read own" on public.daily_awards for select to authenticated using (user_id=auth.uid());
drop policy if exists "support read own" on public.support_messages;
create policy "support read own" on public.support_messages for select to authenticated using (user_id=auth.uid());

-- No client INSERT/UPDATE/DELETE policies are granted here.
-- Purchases, refunds, draws, prizes, deposits and withdrawals must be implemented
-- as audited server-side functions after authentication and concurrency tests.
