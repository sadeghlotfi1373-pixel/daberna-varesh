-- Normalize all monetary values to toman and expose anonymous cards for live rounds.
-- The client must never receive another player's profile or wallet data.

update public.rooms
set card_price_toman = case id
  when 1 then 5000 when 2 then 10000 when 3 then 20000 when 4 then 30000
  when 5 then 50000 when 6 then 100000 when 7 then 150000 when 8 then 200000
end,
daily_prize_toman = case id
  when 1 then 300000 when 2 then 400000 when 3 then 500000 when 4 then 800000
  when 5 then 2000000 when 6 then 5000000 when 7 then 6000000 when 8 then 7000000
end
where id between 1 and 8;

create or replace view public.round_public_tickets
with (security_barrier = true)
as
select
  t.id as ticket_id,
  t.round_id,
  t.ticket_number,
  t.numbers,
  t.is_free
from public.tickets t
join public.rounds r on r.id=t.round_id
where r.status in ('selling','running','completed')
  and t.refunded_at is null;

grant select on public.round_public_tickets to authenticated;

-- Keep the owner/admin-only data out of public views.
-- Do not add a SELECT policy on tickets that exposes user_id or purchase metadata.
