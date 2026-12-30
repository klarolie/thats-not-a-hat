-- That's Not a Hat: proteção dos presentes secretos
-- Execute no SQL Editor do Supabase depois de conferir que as tabelas existentes
-- correspondem ao esquema descrito no projeto.

create table if not exists public.pending_transfers (
  room_id uuid primary key references public.rooms(id) on delete cascade,
  from_player uuid not null references public.players(id) on delete cascade,
  to_player uuid not null references public.players(id) on delete cascade,
  card jsonb not null,
  claim text not null,
  direction text not null check (direction in ('left','right')),
  created_at timestamptz not null default now()
);

alter table public.pending_transfers enable row level security;
revoke all on public.pending_transfers from anon, authenticated;

create or replace function public.pass_secret_card(
  p_room_id uuid,
  p_card_index integer,
  p_claim text
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_me uuid;
  v_state jsonb;
  v_cards jsonb;
  v_card jsonb;
  v_players uuid[];
  v_seats integer[];
  v_current integer;
  v_step integer;
  v_next uuid;
  v_from uuid;
  v_direction text;
begin
  select id into v_me from public.players
   where room_id = p_room_id and user_id = auth.uid();
  if v_me is null then raise exception 'Você não está nesta sala.'; end if;

  select state into v_state from public.game_state
   where room_id = p_room_id for update;
  if v_state is null or v_state->>'status' <> 'playing' then
    raise exception 'A partida não está em andamento.';
  end if;
  if v_state ? 'pending' and v_state->'pending' <> 'null'::jsonb then
    raise exception 'Já existe um presente aguardando resposta.';
  end if;

  select array_agg(id order by seat), array_agg(seat order by seat)
    into v_players, v_seats from public.players where room_id = p_room_id;
  v_current := coalesce((v_state->>'turn')::integer,0);
  if v_current < 0 or v_current >= array_length(v_players,1) or v_players[v_current+1] <> v_me then
    raise exception 'Ainda não é sua vez.';
  end if;

  select cards into v_cards from public.private_hands where player_id = v_me for update;
  if v_cards is null or p_card_index < 0 or p_card_index >= jsonb_array_length(v_cards) then
    raise exception 'Carta não encontrada.';
  end if;
  v_card := v_cards->p_card_index;
  v_direction := coalesce(v_card->>'direction','right');
  if v_direction not in ('left','right') then raise exception 'Direção inválida.'; end if;
  v_step := case when v_direction='left' then -1 else 1 end;
  v_next := v_players[((v_current + v_step + array_length(v_players,1)) % array_length(v_players,1))+1];

  if nullif(trim(p_claim),'') is null then raise exception 'Informe o presente anunciado.'; end if;
  update public.private_hands
     set cards = (select coalesce(jsonb_agg(value order by ord), '[]'::jsonb)
                    from jsonb_array_elements(v_cards) with ordinality as x(value,ord)
                   where ord <> p_card_index+1)
   where player_id = v_me;

  insert into public.pending_transfers(room_id,from_player,to_player,card,claim,direction)
  values(p_room_id,v_me,v_next,v_card,trim(p_claim),v_direction)
  on conflict(room_id) do update set from_player=excluded.from_player,
    to_player=excluded.to_player, card=excluded.card, claim=excluded.claim,
    direction=excluded.direction, created_at=now();

  update public.game_state set state = jsonb_set(
    jsonb_set(v_state,'{pending}',jsonb_build_object(
      'from',v_me,'to',v_next,'claim',trim(p_claim),
      'emoji',coalesce(v_card->>'emoji','🎁'),'direction',v_direction
    )),
    '{message}',to_jsonb('Um presente está sendo oferecido.'::text)
  ), updated_at=now() where room_id=p_room_id;

  return jsonb_build_object('ok',true,'to_player',v_next);
end;
$$;

create or replace function public.resolve_secret_card(
  p_room_id uuid,
  p_accept boolean
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_me uuid;
  v_transfer public.pending_transfers%rowtype;
  v_state jsonb;
  v_cards jsonb;
  v_mistakes jsonb;
  v_wrong boolean;
  v_penalized uuid;
  v_truth text;
  v_idx integer;
  v_players uuid[];
begin
  select id into v_me from public.players
   where room_id=p_room_id and user_id=auth.uid();
  if v_me is null then raise exception 'Você não está nesta sala.'; end if;

  select * into v_transfer from public.pending_transfers
   where room_id=p_room_id for update;
  if not found then raise exception 'Não há presente aguardando resposta.'; end if;
  if v_transfer.to_player <> v_me then raise exception 'Este presente não foi oferecido a você.'; end if;

  select state into v_state from public.game_state where room_id=p_room_id for update;
  v_truth := coalesce(v_transfer.card->>'name','Presente');
  v_mistakes := coalesce(v_state->'mistakes','{}'::jsonb);

  if p_accept then
    select cards into v_cards from public.private_hands where player_id=v_me for update;
    if v_cards is null then raise exception 'Sua mão não foi encontrada.'; end if;
    update public.private_hands set cards=v_cards || jsonb_build_array(v_transfer.card)
      where player_id=v_me;
    v_idx := (select seat from public.players where id=v_me);
    update public.game_state set state=jsonb_set(
      jsonb_set(jsonb_set(v_state,'{pending}','null'::jsonb),'{turn}',to_jsonb(v_idx)),
      '{message}',to_jsonb('Presente aceito. Agora é sua vez.'::text)
    ), updated_at=now() where room_id=p_room_id;
  else
    v_wrong := lower(trim(v_transfer.claim)) <> lower(trim(v_truth));
    v_penalized := case when v_wrong then v_transfer.from_player else v_me end;
    v_mistakes := jsonb_set(v_mistakes, array[v_penalized::text],
      to_jsonb(coalesce((v_mistakes->>(v_penalized::text))::integer,0)+1), true);

    -- Em um desafio, a carta volta para quem a ofereceu.
    select cards into v_cards from public.private_hands where player_id=v_transfer.from_player for update;
    update public.private_hands set cards=coalesce(v_cards,'[]'::jsonb) || jsonb_build_array(v_transfer.card)
      where player_id=v_transfer.from_player;

    select array_agg(id order by seat) into v_players from public.players where room_id=p_room_id;
    v_idx := array_position(v_players,v_transfer.from_player)-1;
    update public.game_state set state=jsonb_set(
      jsonb_set(jsonb_set(jsonb_set(v_state,'{pending}','null'::jsonb),'{turn}',to_jsonb(v_idx)),
        '{mistakes}',v_mistakes),
      '{message}',to_jsonb(('O presente era '||v_truth||'. '||
        case when v_wrong then 'O blefe foi descoberto.' else 'O desafio falhou.' end)::text)
    ), updated_at=now() where room_id=p_room_id;
  end if;

  delete from public.pending_transfers where room_id=p_room_id;
  return jsonb_build_object('ok',true,'revealed',case when p_accept then null else v_truth end);
end;
$$;

revoke all on function public.pass_secret_card(uuid,integer,text) from public, anon;
revoke all on function public.resolve_secret_card(uuid,boolean) from public, anon;
grant execute on function public.pass_secret_card(uuid,integer,text) to authenticated;
grant execute on function public.resolve_secret_card(uuid,boolean) to authenticated;

-- As políticas de escrita existentes são mantidas nesta etapa para não quebrar
-- a criação de salas e mãos pelo frontend atual. O segredo da carta, porém,
-- fica exclusivamente em pending_transfers e só é acessado pelas funções acima.


-- Baralho único por sala: evita que jogadores recebam presentes repetidos.
create table if not exists public.room_decks (
  room_id uuid primary key references public.rooms(id) on delete cascade,
  cards jsonb not null,
  next_index integer not null default 0
);
alter table public.room_decks enable row level security;
revoke all on public.room_decks from anon, authenticated;

create or replace function public.deal_initial_hand(p_room_id uuid, p_player_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_me uuid;
  v_cards jsonb;
  v_hand jsonb;
  v_next integer;
begin
  select id into v_me from public.players
   where id=p_player_id and room_id=p_room_id and user_id=auth.uid();
  if v_me is null then raise exception 'Jogador inválido.'; end if;

  if exists(select 1 from public.private_hands where player_id=v_me) then
    raise exception 'Este jogador já recebeu cartas.';
  end if;

  insert into public.room_decks(room_id,cards,next_index)
  values(p_room_id,(
    select jsonb_agg(jsonb_build_object('emoji',g.emoji,'name',g.name) order by random())
    from (values
      ('🧦','Meias'),('🕯️','Vela'),('🪴','Planta'),('🧸','Ursinho'),
      ('🎸','Violão'),('🧁','Cupcake'),('🪞','Espelho'),('🧢','Boné'),
      ('⌚','Relógio'),('📚','Livros'),('🦆','Patinho'),('🎲','Dado'),
      ('🧤','Luvas'),('🍍','Abacaxi'),('🪇','Chocalho'),('🧩','Quebra-cabeça')
    ) as g(emoji,name)
  ),0)
  on conflict(room_id) do nothing;

  select cards,next_index into v_cards,v_next
    from public.room_decks where room_id=p_room_id for update;
  if v_next+3 > jsonb_array_length(v_cards) then
    raise exception 'Não há cartas suficientes no baralho.';
  end if;

  select jsonb_agg(
    value || jsonb_build_object('direction',case when random()<0.5 then 'left' else 'right' end)
    order by ord
  ) into v_hand
  from jsonb_array_elements(v_cards) with ordinality as x(value,ord)
  where ord > v_next and ord <= v_next+3;

  insert into public.private_hands(player_id,cards) values(v_me,v_hand);
  update public.room_decks set next_index=v_next+3 where room_id=p_room_id;
  return jsonb_build_object('ok',true,'count',jsonb_array_length(v_hand));
end;
$$;

revoke all on function public.deal_initial_hand(uuid,uuid) from public, anon;
grant execute on function public.deal_initial_hand(uuid,uuid) to authenticated;


-- NOVO FLUXO: comprar uma carta, manter essa carta e passar uma carta antiga.
create or replace function public.deal_initial_hand(p_room_id uuid, p_player_id uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_me uuid; v_cards jsonb; v_next integer; v_card jsonb;
begin
  select id into v_me from public.players where id=p_player_id and room_id=p_room_id and user_id=auth.uid();
  if v_me is null then raise exception 'Jogador inválido.'; end if;
  if exists(select 1 from public.private_hands where player_id=v_me) then
    raise exception 'Este jogador já recebeu cartas.';
  end if;
  insert into public.room_decks(room_id,cards,next_index)
  values(p_room_id,(
    select jsonb_agg(jsonb_build_object('emoji',g.emoji,'name',g.name) order by random())
    from (values
      ('🧦','Meias'),('🕯️','Vela'),('🪴','Planta'),('🧸','Ursinho'),('🎸','Violão'),('🧁','Cupcake'),('🪞','Espelho'),('🧢','Boné'),
      ('⌚','Relógio'),('📚','Livros'),('🦆','Patinho'),('🎲','Dado'),('🧤','Luvas'),('🍍','Abacaxi'),('🪇','Chocalho'),('🧩','Quebra-cabeça'),
      ('🪁','Pipa'),('🧺','Cesta'),('🪭','Leque'),('🪄','Varinha'),('🧸','Boneca'),('🪙','Moeda'),('🧼','Sabonete'),('🪥','Escova'),
      ('🎺','Trompete'),('🧯','Extintor'),('🪑','Cadeira'),('🧵','Novelo'),('🪆','Matriosca'),('🛎️','Campainha'),('🪅','Piñata'),('🧿','Amuleto')
    ) as g(emoji,name)
  ),0) on conflict(room_id) do nothing;
  select cards,next_index into v_cards,v_next from public.room_decks where room_id=p_room_id for update;
  if v_next+1>jsonb_array_length(v_cards) then raise exception 'O baralho acabou.'; end if;
  v_card := (v_cards->v_next) || jsonb_build_object('direction',case when random()<0.5 then 'left' else 'right' end);
  insert into public.private_hands(player_id,cards) values(v_me,jsonb_build_array(v_card));
  update public.room_decks set next_index=v_next+1 where room_id=p_room_id;
  return jsonb_build_object('ok',true,'count',1);
end $$;

create or replace function public.draw_turn_card(p_room_id uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_me uuid; v_state jsonb; v_players uuid[]; v_turn integer; v_cards jsonb; v_card jsonb; v_deck jsonb; v_next integer;
begin
  select id into v_me from public.players where room_id=p_room_id and user_id=auth.uid();
  if v_me is null then raise exception 'Você não está nesta sala.'; end if;
  select state into v_state from public.game_state where room_id=p_room_id for update;
  if v_state->>'status'<>'playing' then raise exception 'A partida não está em andamento.'; end if;
  if v_state ? 'pending' and v_state->'pending'<>'null'::jsonb then raise exception 'Há um presente aguardando resposta.'; end if;
  if v_state ? 'drawn' and v_state->'drawn'<>'null'::jsonb then raise exception 'Você já comprou uma carta nesta vez.'; end if;
  select array_agg(id order by seat) into v_players from public.players where room_id=p_room_id;
  v_turn:=coalesce((v_state->>'turn')::integer,0);
  if v_players[v_turn+1]<>v_me then raise exception 'Ainda não é sua vez.'; end if;
  select cards into v_cards from public.private_hands where player_id=v_me for update;
  select cards,next_index into v_deck,v_next from public.room_decks where room_id=p_room_id for update;
  if v_next>=jsonb_array_length(v_deck) then raise exception 'O baralho acabou. É preciso reiniciar a partida.'; end if;
  v_card := (v_deck->v_next) || jsonb_build_object('direction',case when random()<0.5 then 'left' else 'right' end);
  update public.private_hands set cards=v_cards||jsonb_build_array(v_card) where player_id=v_me;
  update public.room_decks set next_index=v_next+1 where room_id=p_room_id;
  update public.game_state set state=jsonb_set(jsonb_set(jsonb_set(v_state,'{initial_cards}','null'::jsonb,true),'{drawn}',jsonb_build_object('player',v_me,'emoji',v_card->>'emoji','name',v_card->>'name','direction',v_card->>'direction')),'{message}',to_jsonb('Carta comprada! Agora passe uma carta que já estava na sua mão.'::text)),updated_at=now() where room_id=p_room_id;
  return jsonb_build_object('ok',true,'emoji',v_card->>'emoji','name',v_card->>'name','direction',v_card->>'direction');
end $$;

create or replace function public.pass_old_card(p_room_id uuid,p_card_index integer,p_claim text)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_me uuid; v_state jsonb; v_cards jsonb; v_card jsonb; v_drawn jsonb; v_players uuid[]; v_turn integer; v_step integer; v_next uuid; v_direction text; v_n integer;
begin
  select id into v_me from public.players where room_id=p_room_id and user_id=auth.uid();
  select state into v_state from public.game_state where room_id=p_room_id for update;
  if v_me is null or v_state->>'status'<>'playing' then raise exception 'Jogador ou partida inválida.'; end if;
  if v_state->'drawn'->>'player' is distinct from v_me::text then raise exception 'Compre uma carta antes de passar.'; end if;
  select array_agg(id order by seat) into v_players from public.players where room_id=p_room_id;
  v_turn:=coalesce((v_state->>'turn')::integer,0);
  if v_players[v_turn+1]<>v_me then raise exception 'Ainda não é sua vez.'; end if;
  select cards into v_cards from public.private_hands where player_id=v_me for update;
  v_n:=jsonb_array_length(v_cards);
  if p_card_index<0 or p_card_index>=v_n-1 then raise exception 'Você só pode passar uma carta que já tinha antes da compra.'; end if;
  v_card:=v_cards->p_card_index;
  v_drawn:=v_state->'drawn';
  v_direction:=v_drawn->>'direction';
  v_step:=case when v_direction='left' then -1 else 1 end;
  v_next:=v_players[((v_turn+v_step+array_length(v_players,1))%array_length(v_players,1))+1];
  if nullif(trim(p_claim),'') is null then raise exception 'Informe o presente anunciado.'; end if;
  update public.private_hands set cards=(select coalesce(jsonb_agg(value order by ord),'[]'::jsonb) from jsonb_array_elements(v_cards) with ordinality x(value,ord) where ord<>p_card_index+1) where player_id=v_me;
  insert into public.pending_transfers(room_id,from_player,to_player,card,claim,direction) values(p_room_id,v_me,v_next,v_card,trim(p_claim),v_direction)
  on conflict(room_id) do update set from_player=excluded.from_player,to_player=excluded.to_player,card=excluded.card,claim=excluded.claim,direction=excluded.direction,created_at=now();
  update public.game_state set state=jsonb_set(jsonb_set(v_state,'{pending}',jsonb_build_object('from',v_me,'to',v_next,'claim',trim(p_claim),'direction',v_direction)),'{message}',to_jsonb('Um presente está sendo oferecido.'::text)),updated_at=now() where room_id=p_room_id;
  return jsonb_build_object('ok',true,'to_player',v_next);
end $$;

create or replace function public.resolve_transfer_v2(p_room_id uuid,p_accept boolean)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_me uuid; v_t public.pending_transfers%rowtype; v_state jsonb; v_cards jsonb; v_mistakes jsonb; v_wrong boolean; v_penalized uuid; v_truth text; v_players uuid[]; v_idx integer; v_score integer;
begin
  select id into v_me from public.players where room_id=p_room_id and user_id=auth.uid();
  select * into v_t from public.pending_transfers where room_id=p_room_id for update;
  if not found or v_t.to_player<>v_me then raise exception 'Este presente não está aguardando sua resposta.'; end if;
  select state into v_state from public.game_state where room_id=p_room_id for update;
  v_truth:=coalesce(v_t.card->>'name','Presente');
  if p_accept then
    select cards into v_cards from public.private_hands where player_id=v_me for update;
    update public.private_hands set cards=coalesce(v_cards,'[]'::jsonb)||jsonb_build_array(v_t.card) where player_id=v_me;
    select seat into v_idx from public.players where id=v_me;
    update public.game_state set state=jsonb_set(jsonb_set(jsonb_set(v_state,'{pending}','null'::jsonb),'{drawn}',jsonb_build_object('player',v_me,'emoji',v_t.card->>'emoji','name',v_t.card->>'name','direction',coalesce(v_t.card->>'direction',v_t.direction))),'{turn}',to_jsonb(v_idx)) || jsonb_build_object('message','Presente aceito! Passe a carta que você já tinha; fique com a recebida.'),updated_at=now() where room_id=p_room_id;
  else
    v_wrong:=lower(trim(v_t.claim))<>lower(trim(v_truth));
    v_penalized:=case when v_wrong then v_t.from_player else v_me end;
    v_mistakes:=coalesce(v_state->'mistakes','{}'::jsonb);
    v_score:=coalesce((v_mistakes->>v_penalized::text)::integer,0)+1;
    v_mistakes:=jsonb_set(v_mistakes,array[v_penalized::text],to_jsonb(v_score),true);
    select array_agg(id order by seat) into v_players from public.players where room_id=p_room_id;
    v_idx:=array_position(v_players,v_penalized)-1;
    if v_score>=3 then
      perform public.reset_room_game(p_room_id);
      delete from public.pending_transfers where room_id=p_room_id;
      return jsonb_build_object('ok',true,'revealed',v_truth,'restarted',true);
    end if;
    update public.game_state set state=jsonb_set(jsonb_set(jsonb_set(jsonb_set(v_state,'{pending}','null'::jsonb),'{drawn}','null'::jsonb),'{turn}',to_jsonb(v_idx)),'{mistakes}',v_mistakes) || jsonb_build_object('message','O presente era '||v_truth||'. '||case when v_wrong then 'O blefe foi descoberto.' else 'O desafio falhou.' end||' O jogador penalizado joga agora.'),updated_at=now() where room_id=p_room_id;
  end if;
  delete from public.pending_transfers where room_id=p_room_id;
  return jsonb_build_object('ok',true,'revealed',case when p_accept then null else v_truth end,'restarted',false);
end $$;

revoke all on function public.draw_turn_card(uuid) from public,anon;
revoke all on function public.pass_old_card(uuid,integer,text) from public,anon;
revoke all on function public.resolve_transfer_v2(uuid,boolean) from public,anon;
grant execute on function public.draw_turn_card(uuid) to authenticated;
grant execute on function public.pass_old_card(uuid,integer,text) to authenticated;
grant execute on function public.resolve_transfer_v2(uuid,boolean) to authenticated;


-- Reinício automático da sala quando alguém chega a 3 erros.
create or replace function public.reset_room_game(p_room_id uuid)
returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare v_players uuid[]; v_player uuid; v_deck jsonb; v_i integer:=0; v_card jsonb;
begin
  select array_agg(id order by seat) into v_players from public.players where room_id=p_room_id;
  delete from public.private_hands where player_id=any(v_players);
  delete from public.room_decks where room_id=p_room_id;
  select jsonb_agg(jsonb_build_object('emoji',g.emoji,'name',g.name) order by random()) into v_deck
  from (values
    ('🧦','Meias'),('🕯️','Vela'),('🪴','Planta'),('🧸','Ursinho'),('🎸','Violão'),('🧁','Cupcake'),('🪞','Espelho'),('🧢','Boné'),
    ('⌚','Relógio'),('📚','Livros'),('🦆','Patinho'),('🎲','Dado'),('🧤','Luvas'),('🍍','Abacaxi'),('🪇','Chocalho'),('🧩','Quebra-cabeça'),
    ('🪁','Pipa'),('🧺','Cesta'),('🪭','Leque'),('🪄','Varinha'),('🧸','Boneca'),('🪙','Moeda'),('🧼','Sabonete'),('🪥','Escova'),
    ('🎺','Trompete'),('🧯','Extintor'),('🪑','Cadeira'),('🧵','Novelo'),('🪆','Matriosca'),('🛎️','Campainha'),('🪅','Piñata'),('🧿','Amuleto')
  ) g(emoji,name);
  insert into public.room_decks(room_id,cards,next_index) values(p_room_id,v_deck,cardinality(v_players));
  foreach v_player in array v_players loop
    v_card:=(v_deck->v_i)||jsonb_build_object('direction',case when random()<0.5 then 'left' else 'right' end);
    insert into public.private_hands(player_id,cards) values(v_player,jsonb_build_array(v_card));
    v_i:=v_i+1;
  end loop;
  update public.game_state set state=jsonb_build_object('status','playing','turn',0,'mistakes','{}'::jsonb,'pending',null,'drawn',null,'message','Nova partida! Todos receberam um presente novo.'),updated_at=now() where room_id=p_room_id;
end $$;
revoke all on function public.reset_room_game(uuid) from public,anon;


-- Inicia a partida e publica temporariamente a primeira carta de cada jogador.
create or replace function public.start_room_game(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path=public,pg_temp
as $$
declare
  v_host uuid;
  v_cards jsonb;
  v_count integer;
begin
  select host_id into v_host from public.rooms where id=p_room_id;
  if v_host is null or v_host<>auth.uid() then
    raise exception 'Somente quem criou a sala pode iniciar a partida.';
  end if;

  select count(*) into v_count from public.players where room_id=p_room_id;
  if v_count<2 then raise exception 'São necessários pelo menos 2 jogadores.'; end if;

  select coalesce(jsonb_agg(jsonb_build_object(
    'player_id',p.id,
    'player_name',p.player_name,
    'emoji',c.card->>'emoji',
    'name',c.card->>'name'
  ) order by p.seat),'[]'::jsonb)
  into v_cards
  from public.players p
  join public.private_hands h on h.player_id=p.id
  cross join lateral (
    select value as card
    from jsonb_array_elements(h.cards) with ordinality x(value,ord)
    where ord=1
  ) c
  where p.room_id=p_room_id;

  if jsonb_array_length(v_cards)<>v_count then
    raise exception 'Nem todos os jogadores receberam a carta inicial. Peça para todos saírem e entrarem novamente na sala.';
  end if;

  update public.game_state
  set state=jsonb_build_object(
    'status','playing',
    'turn',0,
    'mistakes','{}'::jsonb,
    'pending',null,
    'drawn',null,
    'initial_cards',v_cards,
    'message','Partida iniciada! Observem as cartas iniciais.'
  ),updated_at=now()
  where room_id=p_room_id;

  return jsonb_build_object('ok',true,'players',v_count);
end;
$$;

revoke all on function public.start_room_game(uuid) from public,anon;
grant execute on function public.start_room_game(uuid) to authenticated;
