-- Cupom de 10% para nota 1-3: uso único, vale 30 dias, no máximo um a cada 60 dias por cliente.
-- É um resgate de 0 pontos (reward_id 'encuesta10'), então o caixa valida como qualquer outro cupom.

create or replace function public.fid_expire_coupons(p_slug text) returns integer
language plpgsql security definer set search_path to 'public','extensions' as $$
declare r public.restaurants; x public.redemptions; n integer := 0;
begin
  r := public.fid_rest(p_slug);
  for x in
    select * from public.redemptions
     where restaurant_id = r.id and status = 'pendiente' and expires_at is not null and expires_at < now()
     for update skip locked
  loop
    update public.redemptions set status = 'vencido' where id = x.id;
    if x.points > 0 then
      update public.customers set points = points + x.points where id = x.customer_id;
      insert into public.ledger (restaurant_id, customer_id, points, type, note)
        values (r.id, x.customer_id, x.points, 'reembolso', 'Cupón vencido: ' || x.name);
    end if;
    n := n + 1;
  end loop;
  return n;
end $$;

create or replace function public.fid_kiosk_claim(p_slug text, p_customer uuid, p_reward text) returns jsonb
language plpgsql security definer set search_path to 'public','extensions' as $$
declare r public.restaurants; c public.customers; rw jsonb; red public.redemptions; v_code text; v_min integer;
begin
  r := public.fid_rest(p_slug);
  perform public.fid_expire_coupons(p_slug);
  select * into c from public.customers where id = p_customer and restaurant_id = r.id for update;
  if not found then raise exception 'E|customer|Cliente no encontrado'; end if;
  -- o cupom de desconto da pesquisa não bloqueia o resgate de prêmios
  if exists (select 1 from public.redemptions where customer_id = c.id and status = 'pendiente' and reward_id <> 'encuesta10' and expires_at is not null and expires_at > now()) then
    raise exception 'E|active|Ya tenés un cupón activo. Mostralo en la caja o esperá a que venza.';
  end if;
  select x into rw from jsonb_array_elements(coalesce(r.config->'rewards', '[]'::jsonb)) x where x->>'id' = p_reward limit 1;
  if rw is null then raise exception 'E|reward|Premio no disponible'; end if;
  if c.points < (rw->>'pts')::int then raise exception 'E|points|Te faltan % puntos', (rw->>'pts')::int - c.points; end if;
  v_min := greatest(5, least(1440, coalesce((r.config->>'couponMinutes')::int, 30)));
  loop
    v_code := 'P' || (100000 + (('x' || encode(extensions.gen_random_bytes(4), 'hex'))::bit(32)::bigint & 2147483647) % 900000)::text;
    exit when not exists (select 1 from public.redemptions rd where rd.restaurant_id = r.id and rd.code = v_code);
  end loop;
  update public.customers set points = points - (rw->>'pts')::int where id = c.id;
  insert into public.redemptions (restaurant_id, customer_id, reward_id, name, points, code, expires_at)
    values (r.id, c.id, p_reward, rw->>'name', (rw->>'pts')::int, v_code, now() + make_interval(mins => v_min))
    returning * into red;
  insert into public.ledger (restaurant_id, customer_id, points, type, note)
    values (r.id, c.id, -(rw->>'pts')::int, 'canje', rw->>'name');
  return jsonb_build_object('id', red.id, 'code', red.code, 'name', red.name, 'pts', red.points,
                            'status', red.status, 'createdAt', red.created_at, 'expiresAt', red.expires_at,
                            'points', c.points - (rw->>'pts')::int);
end $$;

create or replace function public.fid_submit_survey(p_slug text, p_token text, p_rating integer, p_comment text)
returns jsonb
language plpgsql security definer set search_path to 'public','extensions' as $$
declare
  r public.restaurants; s public.surveys; c public.customers; red public.redemptions;
  comment_text text; bonus_points integer; low_rating boolean; v_code text; coupon jsonb;
begin
  if p_rating is null or p_rating < 1 or p_rating > 5 then
    raise exception 'E|rating|Calificación inválida';
  end if;
  if length(coalesce(p_token, '')) < 20 or length(p_token) > 100 then
    raise exception 'E|survey|Encuesta no válida o expirada';
  end if;
  r := public.fid_rest(p_slug);
  select * into s from public.surveys where restaurant_id = r.id and token = p_token for update;
  if not found then raise exception 'E|survey|Encuesta no válida o expirada'; end if;
  if s.created_at < now() - interval '30 days' then
    raise exception 'E|survey|El plazo para responder esta encuesta venció';
  end if;
  if s.reviewed_at is not null or s.response is not null then
    raise exception 'E|survey|Encuesta ya respondida';
  end if;
  select * into c from public.customers where id = s.customer_id and restaurant_id = r.id for update;
  if not found then raise exception 'E|customer|Cliente no encontrado'; end if;

  comment_text := nullif(left(btrim(coalesce(p_comment, '')), 500), '');
  low_rating := p_rating <= 3;
  bonus_points := greatest(0, coalesce(nullif(r.config->'bonus'->>'review', '')::integer, 100));

  update public.surveys set response = comment_text, rating = p_rating, reviewed_at = now() where id = s.id;

  if bonus_points > 0 then
    update public.customers set points = points + bonus_points, lifetime = lifetime + bonus_points where id = c.id;
    insert into public.ledger (restaurant_id, customer_id, points, type, note)
      values (r.id, c.id, bonus_points, 'encuesta', 'Bono por completar la encuesta privada');
  end if;

  if low_rating and not exists (
    select 1 from public.redemptions
     where customer_id = c.id and reward_id = 'encuesta10' and created_at > now() - interval '60 days'
  ) then
    loop
      v_code := 'P' || (100000 + (('x' || encode(extensions.gen_random_bytes(4), 'hex'))::bit(32)::bigint & 2147483647) % 900000)::text;
      exit when not exists (select 1 from public.redemptions rd where rd.restaurant_id = r.id and rd.code = v_code);
    end loop;
    insert into public.redemptions (restaurant_id, customer_id, reward_id, name, points, code, expires_at)
      values (r.id, c.id, 'encuesta10', '10% de descuento', 0, v_code, now() + interval '30 days')
      returning * into red;
    coupon := jsonb_build_object('code', red.code, 'name', red.name, 'expiresAt', red.expires_at);
  end if;

  insert into public.message_log (restaurant_id, customer_id, kind, meta)
  values (r.id, c.id,
    case when low_rating then 'survey_low_rating' else 'survey_submitted' end,
    jsonb_build_object('rating', p_rating, 'comment', comment_text, 'survey_id', s.id));

  return jsonb_build_object(
    'message', case when low_rating
      then 'Gracias por contarnos. Queremos mejorar tu experiencia.'
      else '¡Gracias por tu opinión!' end,
    'rating', p_rating,
    'reviewUrl', r.config->>'reviewUrl',
    'pointsAwarded', bonus_points,
    'coupon', coupon
  );
end $$;
