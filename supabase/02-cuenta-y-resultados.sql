-- =====================================================================
--  Cambio 2: "poner a cuenta" + cobro automático semanal + resultados
--  Se puede ejecutar más de una vez.
-- =====================================================================

-- Desde qué semana paga cada participante
alter table public.miembros add column if not exists desde date;
update public.miembros m set desde = p.inicio from public.penas p where p.id = m.pena_id and m.desde is null;
alter table public.miembros alter column desde set default date_trunc('week', current_date)::date;

-- Datos para comprobar jugadas
alter table public.jugadas add column if not exists reintegro int;
alter table public.jugadas add column if not exists fecha_inicio date;

create table if not exists public.resultados (
  id             uuid primary key default gen_random_uuid(),
  pena_id        uuid not null references public.penas(id) on delete cascade,
  sorteo         text not null,
  fecha          date not null,
  numeros        int[] not null,
  complementario int,
  reintegro      int,
  estrellas      int[],
  creado         timestamptz not null default now(),
  unique (pena_id, sorteo, fecha)
);
alter table public.resultados enable row level security;
revoke all on public.resultados from anon, authenticated;

-- Cobra la cuota de cada semana (desde que empezó cada uno hasta la actual) contra su cuenta
create or replace function public.cobrar_semanas(p_codigo text)
returns int language plpgsql security definer set search_path = '' as $$
declare v uuid; q numeric; ini date; cur date := date_trunc('week', current_date)::date;
        m record; w date; n int := 0; k int;
begin
  v := public._pena(p_codigo);
  select cuota, inicio into q, ini from public.penas where id = v;
  for m in select id, coalesce(desde, ini) as d from public.miembros where pena_id = v and activo loop
    w := greatest(date_trunc('week', m.d)::date, ini);
    while w <= cur loop
      insert into public.pagos(pena_id, semana, miembro_id, con_fondo)
      values (v, w, m.id, true) on conflict do nothing;
      get diagnostics k = row_count;
      if k > 0 then
        insert into public.movimientos(pena_id, miembro_id, fecha, importe, concepto, semana_cuota)
        values (v, m.id, w, -q, 'Cuota semana del ' || to_char(w, 'DD/MM'), w);
        n := n + 1;
      end if;
      w := w + 7;
    end loop;
  end loop;
  return n;
end $$;

create or replace function public.estado_pena(p_codigo text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v uuid;
begin
  v := public._pena(p_codigo);
  return jsonb_build_object(
    'pena', (select jsonb_build_object('nombre', nombre, 'cuota', cuota, 'inicio', inicio) from public.penas where id = v),
    'miembros', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre, 'orden', orden, 'activo', activo, 'desde', desde) order by orden)
                            from public.miembros where pena_id = v), '[]'::jsonb),
    'movimientos', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'miembro', miembro_id, 'fecha', fecha, 'importe', importe, 'concepto', concepto, 'cuota', semana_cuota is not null) order by fecha desc, creado desc)
                               from public.movimientos where pena_id = v), '[]'::jsonb),
    'pagos', coalesce((select jsonb_agg(jsonb_build_object('semana', semana, 'miembro', miembro_id, 'con_fondo', con_fondo))
                         from public.pagos where pena_id = v), '[]'::jsonb),
    'jugadas', coalesce((select jsonb_agg(to_jsonb(j) - 'pena_id' order by j.fecha_sorteo desc nulls last, j.creada desc)
                           from public.jugadas j where j.pena_id = v), '[]'::jsonb),
    'resultados', coalesce((select jsonb_agg(to_jsonb(r) - 'pena_id' order by r.fecha desc)
                              from public.resultados r where r.pena_id = v), '[]'::jsonb)
  );
end $$;

create or replace function public.guardar_jugada(p_codigo text, p_id uuid, p_datos jsonb)
returns uuid language plpgsql security definer set search_path = '' as $$
declare v uuid; r uuid; f date; fi date; s date;
begin
  v := public._pena(p_codigo);
  f  := nullif(p_datos->>'fecha_sorteo','')::date;
  fi := nullif(p_datos->>'fecha_inicio','')::date;
  s := coalesce(date_trunc('week', coalesce(fi, f))::date, date_trunc('week', nullif(p_datos->>'semana','')::date)::date, date_trunc('week', current_date)::date);
  if p_id is null then
    insert into public.jugadas(pena_id, semana, sorteo, fecha_sorteo, fecha_inicio, numeros, reintegro, importe, subido_por, estado, premio, destino, notas, foto_path, pagado_con)
    values (v, s, coalesce(p_datos->>'sorteo','Otro'), f, fi, coalesce(p_datos->>'numeros',''), nullif(p_datos->>'reintegro','')::int,
            coalesce(nullif(p_datos->>'importe','')::numeric,0), nullif(p_datos->>'subido_por',''),
            coalesce(p_datos->>'estado','pendiente'), coalesce(nullif(p_datos->>'premio','')::numeric,0),
            coalesce(p_datos->>'destino','bote'), nullif(p_datos->>'notas',''), nullif(p_datos->>'foto_path',''),
            coalesce(nullif(p_datos->>'pagado_con',''),'cuotas'))
    returning id into r;
  else
    update public.jugadas set
      semana = s, sorteo = coalesce(p_datos->>'sorteo', sorteo), fecha_sorteo = f, fecha_inicio = fi,
      numeros = coalesce(p_datos->>'numeros',''), reintegro = nullif(p_datos->>'reintegro','')::int,
      importe = coalesce(nullif(p_datos->>'importe','')::numeric,0),
      subido_por = nullif(p_datos->>'subido_por',''), estado = coalesce(p_datos->>'estado', estado),
      premio = coalesce(nullif(p_datos->>'premio','')::numeric,0), destino = coalesce(p_datos->>'destino', destino),
      notas = nullif(p_datos->>'notas',''), foto_path = coalesce(nullif(p_datos->>'foto_path',''), foto_path),
      pagado_con = coalesce(nullif(p_datos->>'pagado_con',''), pagado_con)
    where id = p_id and pena_id = v
    returning id into r;
    if r is null then raise exception 'Jugada no encontrada'; end if;
  end if;
  return r;
end $$;

create or replace function public.guardar_resultado(p_codigo text, p_sorteo text, p_fecha date, p_numeros int[], p_complementario int, p_reintegro int, p_estrellas int[])
returns void language plpgsql security definer set search_path = '' as $$
declare v uuid;
begin
  v := public._pena(p_codigo);
  if p_fecha is null or coalesce(array_length(p_numeros,1),0) < 5 then
    raise exception 'Faltan la fecha o los números del sorteo';
  end if;
  insert into public.resultados(pena_id, sorteo, fecha, numeros, complementario, reintegro, estrellas)
  values (v, p_sorteo, p_fecha, p_numeros, p_complementario, p_reintegro, p_estrellas)
  on conflict (pena_id, sorteo, fecha) do update
    set numeros = excluded.numeros, complementario = excluded.complementario,
        reintegro = excluded.reintegro, estrellas = excluded.estrellas;
end $$;

create or replace function public.borrar_resultado(p_codigo text, p_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare v uuid;
begin
  v := public._pena(p_codigo);
  delete from public.resultados where id = p_id and pena_id = v;
end $$;

revoke execute on function public.cobrar_semanas(text), public.guardar_resultado(text,text,date,int[],int,int,int[]),
  public.borrar_resultado(text,uuid) from public;
grant execute on function public.cobrar_semanas(text), public.estado_pena(text), public.guardar_jugada(text,uuid,jsonb),
  public.guardar_resultado(text,text,date,int[],int,int,int[]), public.borrar_resultado(text,uuid) to anon, authenticated;

-- Datos que faltaban en las dos Bonoloto de la semana del 21/12
update public.jugadas set reintegro = 0, fecha_inicio = '2026-12-21'
 where sorteo = 'Bonoloto' and fecha_sorteo = '2026-12-27' and notas like '%reintegro 0%' and reintegro is null;
update public.jugadas set reintegro = 7, fecha_inicio = '2026-12-21'
 where sorteo = 'Bonoloto' and fecha_sorteo = '2026-12-27' and notas like '%reintegro 7%' and reintegro is null;
