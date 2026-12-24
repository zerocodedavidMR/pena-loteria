-- =====================================================================
--  Cambio 3: resultados automáticos (sin coste)
--  Cada 30 minutos Supabase mira qué sorteos jugados por la peña no
--  tienen resultado, descarga la página del sorteo de las webs de
--  resultados (loteriabonoloto.info, laprimitiva.info,
--  elgordodelaprimitiva.com.es y euromillones.com.es), saca la
--  combinación y la guarda. La app la comprueba sola al abrirse.
-- =====================================================================

create extension if not exists pg_net with schema extensions;
create extension if not exists pg_cron with schema pg_catalog;

alter table public.resultados add column if not exists origen text not null default 'manual';

create table if not exists public.auto_peticiones (
  request_id bigint primary key,
  sorteo     text not null,
  fecha      date not null,
  creada     timestamptz not null default now()
);
create table if not exists public.auto_log (
  id     bigserial primary key,
  cuando timestamptz not null default now(),
  sorteo text,
  fecha  date,
  estado text
);
alter table public.auto_peticiones enable row level security;
alter table public.auto_log enable row level security;
revoke all on public.auto_peticiones, public.auto_log from anon, authenticated;

-- Sorteos ya celebrados que alguna peña ha jugado y aún no tienen resultado
create or replace function public._auto_pendientes()
returns table (sorteo text, fecha date)
language sql stable security definer set search_path = '' as $$
  with hoy as (select (now() at time zone 'Europe/Madrid') as t)
  select distinct j.sorteo, d::date
  from public.jugadas j
  cross join lateral generate_series(coalesce(j.fecha_inicio, j.fecha_sorteo), j.fecha_sorteo, interval '1 day') d
  cross join hoy
  where j.fecha_sorteo is not null
    and j.sorteo in ('Bonoloto','La Primitiva','Euromillones','El Gordo de la Primitiva')
    and d::date >= (hoy.t)::date - 30
    and (d::date < (hoy.t)::date or (d::date = (hoy.t)::date and extract(hour from hoy.t) >= 22))
    and case j.sorteo
          when 'Bonoloto'     then true
          when 'La Primitiva' then extract(dow from d) in (1,4,6)
          when 'Euromillones' then extract(dow from d) in (2,5)
          else extract(dow from d) = 0
        end
    and not exists (select 1 from public.resultados r
                     where r.pena_id = j.pena_id and r.sorteo = j.sorteo and r.fecha = d::date)
$$;

create or replace function public._auto_url(p_sorteo text, p_fecha date)
returns text language sql immutable set search_path = '' as $$
  select case p_sorteo
    when 'Bonoloto' then 'https://www.loteriabonoloto.info/loteriabonoloto/Sorteo-' || to_char(p_fecha,'DD-MM-YYYY') || '-'
         || (array['domingo','lunes','martes','miercoles','jueves','viernes','sabado'])[extract(dow from p_fecha)::int + 1] || '.html'
    when 'La Primitiva' then 'https://www.laprimitiva.info/loteriaprimitiva/Sorteo-' || to_char(p_fecha,'DD-MM-YYYY') || '-'
         || (array['domingo','lunes','martes','miercoles','jueves','viernes','sabado'])[extract(dow from p_fecha)::int + 1] || '.html'
    when 'El Gordo de la Primitiva' then 'https://www.elgordodelaprimitiva.com.es/gordoprimitiva/Sorteo-' || to_char(p_fecha,'DD-MM-YYYY') || '.html'
    when 'Euromillones' then 'https://www.euromillones.com.es/resultados-anteriores.html'
  end
$$;

-- Saca la combinación de la página. Devuelve null si algo no cuadra (así nunca guarda un resultado dudoso).
create or replace function public._auto_parsear(p_sorteo text, p_fecha date, p_html text,
  out numeros int[], out complementario int, out reintegro int, out estrellas int[])
language plpgsql immutable set search_path = '' as $$
declare
  t text; m text[]; ns int[]; k int; maxn int; need int; fechatxt text; previo text;
  meses text[] := array['enero','febrero','marzo','abril','mayo','junio','julio','agosto','septiembre','octubre','noviembre','diciembre'];
begin
  if p_html is null then return; end if;
  t := regexp_replace(p_html, '<[^>]*>', ' ', 'g');
  t := regexp_replace(t, '&#?[a-zA-Z0-9]+;', ' ', 'g');
  t := lower(regexp_replace(t, '\s+', ' ', 'g'));
  fechatxt := '0?' || extract(day from p_fecha)::int || ' de ' || meses[extract(month from p_fecha)::int] || ' de ' || extract(year from p_fecha)::int;
  -- La fecha puede venir como "lunes 21 de diciembre de 2026" o como "21-12-2026"
  previo := case when p_sorteo = 'Euromillones' then 'euromillones - [a-zé]+, ' || fechatxt
                 else 'fecha sorteo: ?(?:[a-zé]+,? )?(?:' || fechatxt || '|' || to_char(p_fecha,'DD-MM-YYYY') || ')' end;
  m := regexp_match(t, previo || '(.{0,200})');
  if m is null then return; end if;
  select array_agg(q.a[1]::int order by q.o) into ns
    from regexp_matches(m[1], '\d+', 'g') with ordinality as q(a, o);
  case p_sorteo
    when 'Bonoloto' then k := 6; maxn := 49; need := 8;
    when 'La Primitiva' then k := 6; maxn := 49; need := 8;
    when 'El Gordo de la Primitiva' then k := 5; maxn := 54; need := 6;
    when 'Euromillones' then k := 5; maxn := 50; need := 7;
    else return;
  end case;
  if coalesce(array_length(ns,1),0) < need then return; end if;
  if (select count(distinct v) from unnest(ns[1:k]) v where v between 1 and maxn) <> k then return; end if;
  if p_sorteo in ('Bonoloto','La Primitiva') then
    if ns[k+1] not between 1 and 49 or ns[k+1] = any(ns[1:k]) or ns[k+2] not between 0 and 9 then return; end if;
    numeros := ns[1:k]; complementario := ns[k+1]; reintegro := ns[k+2];
  elsif p_sorteo = 'El Gordo de la Primitiva' then
    if ns[k+1] not between 0 and 9 then return; end if;
    numeros := ns[1:k]; complementario := ns[k+1];
  else
    if ns[k+1] not between 1 and 12 or ns[k+2] not between 1 and 12 or ns[k+1] = ns[k+2] then return; end if;
    numeros := ns[1:k]; estrellas := ns[k+1:k+2];
  end if;
end $$;

-- Pide las páginas de los sorteos que faltan (respuesta asíncrona)
create or replace function public.auto_pedir()
returns int language plpgsql security definer set search_path = '' as $$
declare x record; n int := 0; rid bigint;
begin
  for x in select * from public._auto_pendientes() loop
    continue when exists (select 1 from public.auto_peticiones a where a.sorteo = x.sorteo and a.fecha = x.fecha);
    continue when (select count(*) from public.auto_log l where l.sorteo = x.sorteo and l.fecha = x.fecha) >= 40;
    select net.http_get(url := public._auto_url(x.sorteo, x.fecha),
                        headers := '{"User-Agent":"Mozilla/5.0 (pena-loteria)"}'::jsonb,
                        timeout_milliseconds := 20000) into rid;
    insert into public.auto_peticiones(request_id, sorteo, fecha) values (rid, x.sorteo, x.fecha);
    n := n + 1;
  end loop;
  return n;
end $$;

-- Lee las respuestas y guarda los resultados en todas las peñas que jugaron ese sorteo
create or replace function public.auto_procesar()
returns int language plpgsql security definer set search_path = '' as $$
declare p record; res record; n int := 0;
begin
  for p in select a.request_id, a.sorteo, a.fecha, a.creada, h.status_code, h.content, h.error_msg
             from public.auto_peticiones a left join net._http_response h on h.id = a.request_id loop
    if p.status_code is null and p.error_msg is null and p.creada > now() - interval '15 minutes' then
      continue;  -- aún no ha llegado
    end if;
    if p.status_code = 200 then
      res := public._auto_parsear(p.sorteo, p.fecha, p.content);
      if res.numeros is not null then
        insert into public.resultados(pena_id, sorteo, fecha, numeros, complementario, reintegro, estrellas, origen)
        select distinct j.pena_id, p.sorteo, p.fecha, res.numeros, res.complementario, res.reintegro, res.estrellas, 'auto'
          from public.jugadas j
         where j.sorteo = p.sorteo and j.fecha_sorteo is not null
           and p.fecha between coalesce(j.fecha_inicio, j.fecha_sorteo) and j.fecha_sorteo
        on conflict (pena_id, sorteo, fecha) do nothing;
        insert into public.auto_log(sorteo, fecha, estado) values (p.sorteo, p.fecha, 'ok ' || array_to_string(res.numeros, '-'));
        n := n + 1;
      else
        insert into public.auto_log(sorteo, fecha, estado) values (p.sorteo, p.fecha, 'aún no publicado o formato distinto');
      end if;
    else
      insert into public.auto_log(sorteo, fecha, estado)
      values (p.sorteo, p.fecha, coalesce('http ' || p.status_code, p.error_msg, 'sin respuesta'));
    end if;
    delete from public.auto_peticiones where request_id = p.request_id;
  end loop;
  delete from public.auto_log where cuando < now() - interval '60 days';
  return n;
end $$;

revoke execute on function public._auto_pendientes(), public.auto_pedir(), public.auto_procesar(),
  public._auto_parsear(text,date,text), public._auto_url(text,date) from public, anon, authenticated;

-- Cada 30 minutos pide lo que falta; 4 minutos después guarda lo que haya llegado
select cron.unschedule(jobname) from cron.job where jobname in ('pena-pedir-resultados','pena-guardar-resultados');
select cron.schedule('pena-pedir-resultados',   '0,30 * * * *', 'select public.auto_pedir()');
select cron.schedule('pena-guardar-resultados', '4,34 * * * *', 'select public.auto_procesar()');
