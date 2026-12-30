-- That's Not a Hat: proteção das cartas secretas e ações validadas no servidor
-- Execute este arquivo inteiro no SQL Editor do Supabase.

create or replace function public.pass_hat_card(
  p_room_id uuid,
  p_card_id text,
  p_claim text
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_player players%rowtype;
  v_next players%rowtype;
  v_state jsonb;
  v_cards jsonb;
  v_card jsonb;
  v_step integer;
  v_target_seat integer;
begin
  select * into v_player from players
   where room_id = p_room_id and user_id = auth.uid()
   limit 1;
  if not found then raise exception 'Você não está nesta sala.'; end if;

  select state into v_state from game_state where room_id = p_room_id for update;
  if v_state is null or v_state->>'status' <> 'playing' then raise exception 'A partida não está em andamento.'; end if;
  if v_state ? 'pending' and v_state->'pending' <> 'null'::jsonb then raise exception 'Já existe um presente aguardando resposta.'; end if;
  if (v_state->>'turn')::integer <> v_player.seat then raise exception 'Ainda não é sua vez.'; end if;

  select cards into v_cards from private_hands where player_id = v_player.id for update;
  select value into v_card from jsonb_array_elements(coalesce(v_cards,'[]'::jsonb)) where value->>'id' = p_card_id limit 1;
  if v_card is null then raise exception 'Esta carta não está na sua mão.'; end if;
  if coalesce(v_card->>'reserved','false') = 'true' then raise exception 'Esta carta já foi passada.'; end if;

  v_step := case when v_card->>'direction' = 'left' then -1 else 1 end;
  v_target_seat := mod(v_player.seat + v_step + 4, 4);
  select * into v_next from players where room_id = p_room_id and seat = v_target_seat;
  if not found then raise exception 'Não foi possível encontrar o próximo jogador.'; end if;

  update private_hands
     set cards = (select jsonb_agg(case when value->>'id'=p_card_id then value || jsonb_build_object('reserved',true) else value end)
                  from jsonb_array_elements(v_cards))
   where player_id = v_player.id;

  v_state := jsonb_set(v_state, '{pending}', jsonb_build_object(
    'from',v_player.id,'to',v_next.id,'card_id',p_card_id,
    'claim',left(trim(p_claim),80),'direction',v_card->>'direction'
  ), true);
  v_state := jsonb_set(v_state, '{message}', to_jsonb(v_player.player_name || ' passou um presente.'), true);
  update game_state set state=v_state, updated_at=now() where room_id=p_room_id;
  return v_state;
end;
$$;

create or replace function public.resolve_hat_card(
  p_room_id uuid,
  p_accept boolean
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_recipient players%rowtype;
  v_sender players%rowtype;
  v_pending jsonb;
  v_state jsonb;
  v_cards jsonb;
  v_card jsonb;
  v_mistakes jsonb;
  v_correct boolean;
  v_penalized uuid;
  v_name text;
begin
  select * into v_recipient from players
   where room_id=p_room_id and user_id=auth.uid() limit 1;
  if not found then raise exception 'Você não está nesta sala.'; end if;

  select state into v_state from game_state where room_id=p_room_id for update;
  v_pending := v_state->'pending';
  if v_pending is null or v_pending='null'::jsonb then raise exception 'Não há presente aguardando resposta.'; end if;
  if (v_pending->>'to')::uuid <> v_recipient.id then raise exception 'Este presente não foi passado para você.'; end if;

  select * into v_sender from players where id=(v_pending->>'from')::uuid and room_id=p_room_id;
  if not found then raise exception 'Jogador que passou a carta não foi encontrado.'; end if;
  select cards into v_cards from private_hands where player_id=v_sender.id for update;
  select value into v_card from jsonb_array_elements(coalesce(v_cards,'[]'::jsonb))
   where value->>'id'=v_pending->>'card_id' and coalesce(value->>'reserved','false')='true' limit 1;
  if v_card is null then raise exception 'A carta reservada não foi encontrada.'; end if;

  v_name := v_card->>'name';
  v_mistakes := coalesce(v_state->'mistakes','{}'::jsonb);
  if p_accept then
    update private_hands set cards =
      (select coalesce(jsonb_agg(value),'[]'::jsonb) from jsonb_array_elements(v_cards) where value->>'id' <> v_pending->>'card_id')
      where player_id=v_sender.id;
    select cards into v_cards from private_hands where player_id=v_recipient.id for update;
    update private_hands set cards=coalesce(v_cards,'[]'::jsonb) || jsonb_build_array(v_card - 'reserved')
      where player_id=v_recipient.id;
    v_state := jsonb_set(v_state,'{turn}',to_jsonb(v_recipient.seat),true);
    v_state := jsonb_set(v_state,'{message}',to_jsonb(v_recipient.player_name || ' aceitou o presente.'),true);
  else
    v_correct := lower(trim(coalesce(v_pending->>'claim',''))) <> lower(trim(v_name));
    v_penalized := case when v_correct then v_sender.id else v_recipient.id end;
    v_mistakes := jsonb_set(v_mistakes, array[v_penalized::text],
      to_jsonb(coalesce((v_mistakes->>v_penalized::text)::integer,0)+1), true);
    -- A carta volta para a mão de quem a passou; ninguém recebe a carta por desafiar.
    update private_hands set cards =
      (select coalesce(jsonb_agg(value),'[]'::jsonb) from jsonb_array_elements(v_cards)
       where value->>'id' <> v_pending->>'card_id')
      || jsonb_build_array(v_card - 'reserved')
      where player_id=v_sender.id;
    v_state := jsonb_set(v_state,'{turn}',to_jsonb(v_sender.seat),true);
    v_state := jsonb_set(v_state,'{message}',to_jsonb('O presente era '||v_name||'. '||
      case when v_correct then v_sender.player_name||' recebeu um erro: o blefe foi descoberto.'
           else v_recipient.player_name||' recebeu um erro: o desafio falhou.' end),true);
  end if;
  v_state := jsonb_set(v_state,'{mistakes}',v_mistakes,true);
  v_state := jsonb_set(v_state,'{pending}','null'::jsonb,true);
  update game_state set state=v_state,updated_at=now() where room_id=p_room_id;
  return v_state;
end;
$$;

-- As ações da partida passam a ser feitas apenas pelas funções acima.
drop policy if exists "Update game state" on game_state;
drop policy if exists "Create game state" on game_state;
drop policy if exists "Update own hand" on private_hands;

revoke all on function public.pass_hat_card(uuid,text,text) from public;
revoke all on function public.resolve_hat_card(uuid,boolean) from public;
grant execute on function public.pass_hat_card(uuid,text,text) to authenticated;
grant execute on function public.resolve_hat_card(uuid,boolean) to authenticated;
