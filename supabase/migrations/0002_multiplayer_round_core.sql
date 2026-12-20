-- Daberna Varesh: transactional multiplayer round core
-- Apply after supabase/schema.sql. All money-changing functions are service-role only.

create extension if not exists pgcrypto;

alter table public.rounds
  add column if not exists selling_deadline timestamptz,
  add column if not exists draw_sequence smallint[],
  add column if not exists next_draw_at timestamptz;

alter table public.tickets
  add column if not exists refunded_at timestamptz;

alter table public.wallet_transactions
  add column if not exists request_key text;

create unique index if not exists wallet_transactions_request_key_uidx
  on public.wallet_transactions(request_key) where request_key is not null;

create table if not exists public.round_purchase_requests (
  request_key text primary key,
  user_id uuid not null references public.profiles(id),
  room_id smallint not null references public.rooms(id),
  round_id uuid references public.rounds(id),
  ticket_count integer not null,
  created_at timestamptz not null default now()
);

alter table public.round_purchase_requests enable row level security;

create or replace function public.varesh_buy_tickets(
  p_room_id smallint,
  p_numbers smallint[][],
  p_request_key text
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_user uuid := auth.uid();
  v_room public.rooms%rowtype;
  v_round public.rounds%rowtype;
  v_count integer;
  v_total bigint;
  v_existing public.round_purchase_requests%rowtype;
  v_ticket_no integer;
  v_card smallint[];
begin
  if v_user is null then raise exception 'AUTH_REQUIRED'; end if;
  if p_request_key is null or length(trim(p_request_key)) < 12 then
    raise exception 'INVALID_REQUEST_KEY';
  end if;
  v_count := coalesce(array_length(p_numbers,1),0);
  select * into v_room from public.rooms where id=p_room_id and is_enabled for update;
  if not found then raise exception 'ROOM_NOT_AVAILABLE'; end if;
  if v_count < v_room.min_cards_per_purchase or v_count > v_room.max_cards_per_purchase then
    raise exception 'INVALID_TICKET_COUNT';
  end if;
  if exists (
    select 1 from unnest(p_numbers) c
    where cardinality(c) <> 15
       or (select count(distinct n) from unnest(c) n) <> 15
       or exists (select 1 from unnest(c) n where n < 1 or n > 90)
  ) then raise exception 'INVALID_TICKET_NUMBERS'; end if;

  select * into v_existing from public.round_purchase_requests where request_key=p_request_key;
  if found then
    if v_existing.user_id <> v_user or v_existing.room_id <> p_room_id then
      raise exception 'IDEMPOTENCY_KEY_CONFLICT';
    end if;
    return jsonb_build_object('round_id',v_existing.round_id,'ticket_count',v_existing.ticket_count,'replayed',true);
  end if;

  select * into v_round from public.rounds
   where room_id=p_room_id and status='selling'
   order by created_at desc limit 1 for update;

  if not found then
    insert into public.rounds(room_id,status,sold_cards,timer_attempt,selling_started_at,selling_deadline)
    values(p_room_id,'selling',0,1,now(),now()+make_interval(secs=>v_room.timer_seconds))
    returning * into v_round;
  elsif v_round.selling_deadline is not null and v_round.selling_deadline <= now() then
    raise exception 'ROUND_TIMER_EXPIRED_RETRY';
  end if;

  if v_round.sold_cards + v_count > v_room.capacity then
    raise exception 'ROOM_CAPACITY_EXCEEDED';
  end if;

  v_total := v_room.card_price_toman * v_count;
  update public.profiles set balance_toman=balance_toman-v_total
   where id=v_user and balance_toman >= v_total;
  if not found then raise exception 'INSUFFICIENT_BALANCE'; end if;

  insert into public.round_purchase_requests(request_key,user_id,room_id,round_id,ticket_count)
  values(p_request_key,v_user,p_room_id,v_round.id,v_count);

  for v_ticket_no in 1..v_count loop
    v_card := p_numbers[v_ticket_no];
    insert into public.tickets(round_id,user_id,ticket_number,numbers,purchase_price_toman,is_free)
    values(v_round.id,v_user,v_round.sold_cards+v_ticket_no,v_card,v_room.card_price_toman,false);
  end loop;

  insert into public.wallet_transactions(user_id,kind,amount_toman,status,related_round_id,request_key,confirmed_at)
  values(v_user,'ticket_purchase',v_total,'confirmed',v_round.id,'buy:'||p_request_key,now());

  update public.rounds set sold_cards=sold_cards+v_count where id=v_round.id returning * into v_round;

  if v_round.sold_cards >= v_room.capacity then
    update public.rounds
       set status='running', started_at=now(), draw_sequence=(
         select array_agg(n order by random())::smallint[] from generate_series(1,90) n
       ), next_draw_at=now()+interval '1 second'
     where id=v_round.id;
  end if;

  return jsonb_build_object(
    'round_id',v_round.id,
    'sold_cards',v_round.sold_cards,
    'capacity',v_room.capacity,
    'status',case when v_round.sold_cards >= v_room.capacity then 'running' else 'selling' end,
    'charged_toman',v_total,
    'replayed',false
  );
end;
$$;

create or replace function public.varesh_tick_room(p_room_id smallint)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_room public.rooms%rowtype;
  v_round public.rounds%rowtype;
  v_refund record;
  v_next_attempt integer;
begin
  select * into v_room from public.rooms where id=p_room_id for update;
  if not found then raise exception 'ROOM_NOT_FOUND'; end if;

  select * into v_round from public.rounds
   where room_id=p_room_id and status='selling'
   order by created_at desc limit 1 for update;
  if not found then return jsonb_build_object('status','idle'); end if;
  if v_round.selling_deadline is null or v_round.selling_deadline > now() then
    return jsonb_build_object('status','selling','round_id',v_round.id,'sold_cards',v_round.sold_cards);
  end if;

  if v_round.sold_cards >= v_room.minimum_to_start then
    update public.rounds
       set status='running',started_at=now(),
           draw_sequence=(select array_agg(n order by random())::smallint[] from generate_series(1,90) n),
           next_draw_at=now()+interval '1 second'
     where id=v_round.id;
    return jsonb_build_object('status','running','round_id',v_round.id);
  end if;

  if v_round.timer_attempt < 3 then
    v_next_attempt := v_round.timer_attempt+1;
    update public.rounds
       set timer_attempt=v_next_attempt,
           selling_started_at=now(),
           selling_deadline=now()+make_interval(secs=>v_room.timer_seconds)
     where id=v_round.id;
    return jsonb_build_object('status','selling','attempt',v_next_attempt,'round_id',v_round.id);
  end if;

  for v_refund in
    select user_id, sum(purchase_price_toman)::bigint as amount
      from public.tickets
     where round_id=v_round.id and refunded_at is null and not is_free
     group by user_id
  loop
    update public.profiles set balance_toman=balance_toman+v_refund.amount where id=v_refund.user_id;
    insert into public.wallet_transactions(user_id,kind,amount_toman,status,related_round_id,request_key,confirmed_at)
    values(v_refund.user_id,'refund',v_refund.amount,'refunded',v_round.id,
           'refund:'||v_round.id::text||':'||v_refund.user_id::text,now())
    on conflict (request_key) where request_key is not null do nothing;
  end loop;

  update public.tickets set refunded_at=now() where round_id=v_round.id and refunded_at is null;
  update public.rounds set status='cancelled',completed_at=now() where id=v_round.id;
  return jsonb_build_object('status','cancelled','round_id',v_round.id);
end;
$$;

create or replace function public.varesh_draw_next(p_round_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_round public.rounds%rowtype;
  v_count integer;
  v_number smallint;
begin
  select * into v_round from public.rounds where id=p_round_id and status='running' for update;
  if not found then raise exception 'ROUND_NOT_RUNNING'; end if;
  if v_round.next_draw_at is not null and v_round.next_draw_at > now() then
    return jsonb_build_object('status','waiting');
  end if;

  select count(*) into v_count from public.drawn_numbers where round_id=p_round_id;
  if v_count >= 90 then
    update public.rounds set completed_at=now(),status='completed' where id=p_round_id;
    return jsonb_build_object('status','completed');
  end if;

  v_number := v_round.draw_sequence[v_count+1];
  insert into public.drawn_numbers(round_id,draw_order,number,drawn_at)
  values(p_round_id,v_count+1,v_number,now())
  on conflict (round_id,draw_order) do nothing;

  update public.rounds set next_draw_at=now()+interval '1 second' where id=p_round_id;
  return jsonb_build_object('status','drawn','draw_order',v_count+1,'number',v_number);
end;
$$;

revoke all on function public.varesh_buy_tickets(smallint,smallint[],text) from public, anon, authenticated;
revoke all on function public.varesh_tick_room(smallint) from public, anon, authenticated;
revoke all on function public.varesh_draw_next(uuid) from public, anon, authenticated;
grant execute on function public.varesh_buy_tickets(smallint,smallint[],text) to authenticated;
grant execute on function public.varesh_tick_room(smallint) to service_role;
grant execute on function public.varesh_draw_next(uuid) to service_role;

-- NOTE: Round completion/payout evaluation is intentionally not exposed to clients.
-- It must be added as a server-only settlement function after the product's card-grid
-- layout (27 vs 29 cells) is confirmed and fully tested.
