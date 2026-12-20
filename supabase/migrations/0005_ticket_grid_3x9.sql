-- Daberna Varesh 3x9 ticket layout: 27 cells, 15 numbers, 12 blanks.
alter table public.tickets drop constraint if exists tickets_numbers_check;
alter table public.tickets
  add constraint tickets_numbers_grid_check
  check (
    cardinality(numbers)=27
    and (select count(*) from unnest(numbers) n where n is not null)=15
  );

create or replace function public.varesh_buy_random_tickets(
  p_room_id smallint,
  p_ticket_count integer,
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
  v_existing public.round_purchase_requests%rowtype;
  v_total bigint;
  v_i integer;
  v_row integer;
  v_slot integer;
  v_card smallint[];
  v_nums smallint[];
  v_positions integer[];
  v_num_index integer;
begin
  if v_user is null then raise exception 'AUTH_REQUIRED'; end if;
  if p_request_key is null or length(trim(p_request_key)) < 12 then
    raise exception 'INVALID_REQUEST_KEY';
  end if;

  select * into v_existing from public.round_purchase_requests where request_key=p_request_key;
  if found then
    if v_existing.user_id <> v_user or v_existing.room_id <> p_room_id
       or v_existing.ticket_count <> p_ticket_count then
      raise exception 'IDEMPOTENCY_KEY_CONFLICT';
    end if;
    return jsonb_build_object('round_id',v_existing.round_id,'ticket_count',v_existing.ticket_count,'replayed',true);
  end if;

  select * into v_room from public.rooms where id=p_room_id and is_enabled for update;
  if not found then raise exception 'ROOM_NOT_AVAILABLE'; end if;
  if p_ticket_count < v_room.min_cards_per_purchase or p_ticket_count > v_room.max_cards_per_purchase then
    raise exception 'INVALID_TICKET_COUNT';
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

  if v_round.sold_cards + p_ticket_count > v_room.capacity then
    raise exception 'ROOM_CAPACITY_EXCEEDED';
  end if;

  v_total := v_room.card_price_toman * p_ticket_count;
  update public.profiles set balance_toman=balance_toman-v_total
   where id=v_user and balance_toman >= v_total;
  if not found then raise exception 'INSUFFICIENT_BALANCE'; end if;

  insert into public.round_purchase_requests(request_key,user_id,room_id,round_id,ticket_count)
  values(p_request_key,v_user,p_room_id,v_round.id,p_ticket_count);

  for v_i in 1..p_ticket_count loop
    v_card := array_fill(null::smallint, ARRAY[27]);
    select array_agg(n::smallint order by n)
      into v_nums
      from (select n from generate_series(1,90) n order by random() limit 15) picked;

    v_num_index := 1;
    for v_row in 0..2 loop
      select array_agg(pos order by random())
        into v_positions
        from generate_series(v_row*9+1,v_row*9+9) pos
        order by random() limit 5;

      foreach v_slot in array v_positions loop
        v_card[v_slot] := v_nums[v_num_index];
        v_num_index := v_num_index+1;
      end loop;
    end loop;

    insert into public.tickets(round_id,user_id,ticket_number,numbers,purchase_price_toman,is_free)
    values(v_round.id,v_user,v_round.sold_cards+v_i,v_card,v_room.card_price_toman,false);
  end loop;

  insert into public.wallet_transactions(user_id,kind,amount_toman,status,related_round_id,request_key,confirmed_at)
  values(v_user,'ticket_purchase',v_total,'confirmed',v_round.id,'buy:'||p_request_key,now());

  update public.rounds set sold_cards=sold_cards+p_ticket_count where id=v_round.id returning * into v_round;

  if v_round.sold_cards >= v_room.capacity then
    update public.rounds
       set status='running',started_at=now(),
           draw_sequence=(select array_agg(n::smallint order by random()) from generate_series(1,90) n),
           next_draw_at=now()+interval '1 second'
     where id=v_round.id;
  end if;

  return jsonb_build_object('round_id',v_round.id,'sold_cards',v_round.sold_cards,
    'capacity',v_room.capacity,'charged_toman',v_total,'replayed',false);
end;
$$;

revoke all on function public.varesh_buy_random_tickets(smallint,integer,text) from public, anon;
grant execute on function public.varesh_buy_random_tickets(smallint,integer,text) to authenticated;
