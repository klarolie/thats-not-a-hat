-- Segurança das cartas: execute este arquivo inteiro no SQL Editor do Supabase.
-- As cartas verdadeiras ficam em private_hands; game_state guarda apenas informação pública.

create or replace function public.start_hat_game(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_room rooms%rowtype;
  v_count integer;
begin
  select * into v_room from rooms where id = p_room_id;
  if not found or v_room.host_id <> auth.uid() then
    raise exception 'Somente o anfitrião pode iniciar a partida.';
  end if;

  select count(*) into v_count from players where room_id = p_room_id;
  if v_count <> 4 then raise exception 'A sala precisa ter 4 jogadores.'; end if;

  insert into game_state(room_id, state, updated_at)
  values (p_room_id, jsonb_build_object('status','playing','turn',0,'mistakes','{}'::jsonb,'pending',null,'message','Partida iniciada!'), now())
  on conflict (room_id) do update
    set state = excluded.state, updated_at = now();

  update rooms set status = 'playing' where id = p_room_id;
  return (select state from game_state where room_id = p_room_id);
end;
$$;

create or replace function public.pass_hat_gift(p_room_id uuid, p_card_index integer, p_claim text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_state jsonb;
  v_sender players%rowtype;
  v_recipient players%rowtype;
  v_players uuid[];
  v_sender_index integer;
  v_next_index integer;
  v_hand jsonb;
  v_card jsonb;
  v_new_hand jsonb;
  v_direction text;
  v_id text;
begin
  if auth.uid() is null then raise exception 'É necessário entrar na sala.'; end if;
  select state into v_state from game_state where room_id = p_room_id for update;
  if v_state is null or v_state->>'status' <> 'playing' then raise exception 'A partida não está ativa.'; end if;
  if v_state->'pending' is not null and v_state->'pending' <> 'null'::jsonb then raise exception 'Já existe um presente pendente.'; end if;

  select array_agg(id order by seat) into v_players from players where room_id = p_room_id;
  select * into v_sender from players where room_id = p_room_id and user_id = auth.uid();
  if v_sender.id is null then raise exception 'Você não está nesta sala.'; end if;

  v_sender_index := array_position(v_players, v_sender.id) - 1;
  if (v_state->>'turn')::integer <> v_sender_index then raise exception 'Ainda não é sua vez.'; end if;

  select cards into v_hand from private_hands where player_id = v_sender.id for update;
  if v_hand is null or p_card_index < 0 or p_card_index >= jsonb_array_length(v_hand) then raise exception 'Carta não encontrada.'; end if;
  v_card := v_hand->p_card_index;
  if coalesce((v_card->>'reserved')::boolean,false) then raise exception 'Essa carta já está em uso.'; end if;

  v_direction := case when v_card->>'direction' = 'left' then 'left' else 'right' end;
  v_next_index := mod(v_sender_index + case when v_direction='left' then 3 else 1 end, array_length(v_players,1));
  select * into v_recipient from players where id = v_players[v_next_index+1];

  v_id := gen_random_uuid()::text;
  v_card := v_card || jsonb_build_object('card_id',v_id,'reserved',true);
  select coalesce(jsonb_agg(case when ord-1=p_card_index then v_card else value end order by ord),'[]'::jsonb)
    into v_new_hand from jsonb_array_elements(v_hand) with ordinality as x(value,ord);
  update private_hands set cards=v_new_hand where player_id=v_sender.id;

  v_state := jsonb_set(v_state,'{pending}',jsonb_build_object(
    'from',v_sender.id,'to',v_recipient.id,'card_id',v_id,
    'emoji',v_card->>'emoji','claim',trim(p_claim),'direction',v_direction
  ));
  v_state := jsonb_set(v_state,'{message}',to_jsonb(v_sender.player_name || ' passou um presente.'));
  update game_state set state=v_state, updated_at=now() where room_id=p_room_id;
  return v_state;
end;
$$;

create or replace function public.resolve_hat_gift(p_room_id uuid, p_accept boolean)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_state jsonb;
  v_pending jsonb;
  v_sender players%rowtype;
  v_recipient players%rowtype;
  v_hand jsonb;
  v_card jsonb;
  v_new_hand jsonb;
  v_target_hand jsonb;
  v_mistakes jsonb;
  v_truth text;
  v_correct boolean;
  v_penalized uuid;
  v_next_turn integer;
begin
  if auth.uid() is null then raise exception 'É necessário entrar na sala.'; end if;
  select state into v_state from game_state where room_id=p_room_id for update;
  v_pending := v_state->'pending';
  if v_pending is null or v_pending='null'::jsonb then raise exception 'Não há presente pendente.'; end if;
  select * into v_recipient from players where id=(v_pending->>'to')::uuid and room_id=p_room_id;
  select * into v_sender from players where id=(v_pending->>'from')::uuid and room_id=p_room_id;
  if v_recipient.user_id <> auth.uid() then raise exception 'Somente quem recebeu o presente pode responder.'; end if;

  select cards into v_hand from private_hands where player_id=v_sender.id for update;
  select value into v_card from jsonb_array_elements(v_hand) where value->>'card_id'=v_pending->>'card_id' and coalesce((value->>'reserved')::boolean,false);
  if v_card is null then raise exception 'A carta reservada não foi encontrada.'; end if;
  v_truth := v_card->>'name';

  if p_accept then
    select coalesce(jsonb_agg(value order by ord),'[]'::jsonb) into v_new_hand
      from jsonb_array_elements(v_hand) with ordinality x(value,ord)
      where value->>'card_id' is distinct from v_pending->>'card_id';
    update private_hands set cards=v_new_hand where player_id=v_sender.id;
    select cards into v_target_hand from private_hands where player_id=v_recipient.id for update;
    update private_hands set cards=coalesce(v_target_hand,'[]'::jsonb) || jsonb_build_array(v_card-'reserved'-'card_id')
      where player_id=v_recipient.id;
    v_next_turn := array_position((select array_agg(id order by seat) from players where room_id=p_room_id),v_recipient.id)-1;
    v_state := jsonb_set(v_state,'{message}',to_jsonb(v_recipient.player_name || ' aceitou o presente.'));
  else
    v_correct := lower(trim(coalesce(v_pending->>'claim',''))) = lower(trim(coalesce(v_truth,'')));
    v_penalized := case when v_correct then v_recipient.id else v_sender.id end;
    v_mistakes := coalesce(v_state->'mistakes','{}'::jsonb);
    v_mistakes := jsonb_set(v_mistakes,array[v_penalized::text],to_jsonb(coalesce((v_mistakes->>v_penalized::text)::integer,0)+1),true);
    select coalesce(jsonb_agg(case when value->>'card_id'=v_pending->>'card_id' then value-'reserved'-'card_id' else value end order by ord),'[]'::jsonb)
      into v_new_hand from jsonb_array_elements(v_hand) with ordinality x(value,ord);
    update private_hands set cards=v_new_hand where player_id=v_sender.id;
    v_next_turn := array_position((select array_agg(id order by seat) from players where room_id=p_room_id),v_sender.id)-1;
    v_state := jsonb_set(v_state,'{mistakes}',v_mistakes);
    v_state := jsonb_set(v_state,'{message}',to_jsonb('O presente era '||v_truth||'. '||
      case when v_correct then 'O blefe foi descoberto.' else 'O desafio falhou.' end||
      ' '||coalesce((select player_name from players where id=v_penalized),'O jogador')||' recebeu um erro.'));
  end if;

  v_state := jsonb_set(v_state,'{pending}','null'::jsonb);
  v_state := jsonb_set(v_state,'{turn}',to_jsonb(v_next_turn));
  update game_state set state=v_state,updated_at=now() where room_id=p_room_id;
  return v_state;
end;
$$;

-- O navegador não pode mais alterar o estado público nem as mãos diretamente.
drop policy if exists "Update game state" on game_state;
drop policy if exists "Update own hand" on private_hands;

revoke all on function public.start_hat_game(uuid) from public;
revoke all on function public.pass_hat_gift(uuid,integer,text) from public;
revoke all on function public.resolve_hat_gift(uuid,boolean) from public;
grant execute on function public.start_hat_game(uuid) to authenticated;
grant execute on function public.pass_hat_gift(uuid,integer,text) to authenticated;
grant execute on function public.resolve_hat_gift(uuid,boolean) to authenticated;
