-- =====================================================================
--  Cambio 4: un administrador y el resto solo lectura
--  · El código de siempre (el del enlace) sirve para VER.
--  · El código de administrador sirve para ver y CAMBIAR.
--  · Mientras no se cree el código de administrador, todo sigue como antes.
-- =====================================================================

alter table public.penas add column if not exists codigo_admin_hash text;

create or replace function public._hash_codigo(p text)
returns text language sql immutable set search_path = '' as $$
  select encode(extensions.digest(lower(trim(coalesce(p,''))), 'sha256'), 'hex')
$$;
revoke execute on function public._hash_codigo(text) from public, anon, authenticated;

-- Para leer: vale cualquiera de los dos códigos
create or replace function public._pena_lectura(p_codigo text)
returns uuid language plpgsql stable security definer set search_path = '' as $$
declare v uuid; h text := public._hash_codigo(p_codigo);
begin
  select id into v from public.penas where codigo_hash = h or codigo_admin_hash = h;
  if v is null then raise exception 'Código de peña incorrecto' using errcode = '28000'; end if;
  return v;
end $$;
revoke execute on function public._pena_lectura(text) from public, anon, authenticated;

-- Para cambiar: solo el código de administrador (todas las funciones que modifican usan _pena)
create or replace function public._pena(p_codigo text)
returns uuid language plpgsql stable security definer set search_path = '' as $$
declare v uuid; h text := public._hash_codigo(p_codigo);
begin
  select id into v from public.penas
   where codigo_admin_hash = h or (codigo_admin_hash is null and codigo_hash = h);
  if v is null then
    if exists (select 1 from public.penas where codigo_hash = h) then
      raise exception 'Solo el administrador puede hacer cambios: tu código es de solo lectura' using errcode = '42501';
    end if;
    raise exception 'Código de peña incorrecto' using errcode = '28000';
  end if;
  return v;
end $$;
revoke execute on function public._pena(text) from public, anon, authenticated;

-- El cobro semanal lo puede disparar cualquiera al abrir la app (no cambia nada que no tocara ya)
create or replace function public.cobrar_semanas(p_codigo text)
returns int language plpgsql security definer set search_path = '' as $$
declare v uuid; q numeric; ini date; cur date := date_trunc('week', current_date)::date;
        m record; w date; n int := 0; k int;
begin
  v := public._pena_lectura(p_codigo);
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
declare v uuid; h text := public._hash_codigo(p_codigo); adm text;
begin
  v := public._pena_lectura(p_codigo);
  select codigo_admin_hash into adm from public.penas where id = v;
  return jsonb_build_object(
    'es_admin', (adm = h) or adm is null,
    'hay_admin', adm is not null,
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

-- Se crea una sola vez desde la app (Ajustes). Después, para cambiarlo, solo desde Supabase.
create or replace function public.crear_codigo_admin(p_codigo text, p_nuevo text)
returns void language plpgsql security definer set search_path = '' as $$
declare v uuid; h text := public._hash_codigo(p_nuevo);
begin
  v := public._pena_lectura(p_codigo);
  if (select codigo_admin_hash from public.penas where id = v) is not null then
    raise exception 'Esta peña ya tiene administrador';
  end if;
  if length(trim(coalesce(p_nuevo,''))) < 8 then
    raise exception 'El código de administrador tiene que tener al menos 8 caracteres';
  end if;
  if h = (select codigo_hash from public.penas where id = v) then
    raise exception 'Tiene que ser distinto del código que tiene todo el mundo';
  end if;
  update public.penas set codigo_admin_hash = h where id = v;
end $$;

revoke execute on function public.crear_codigo_admin(text,text) from public;
grant execute on function public.crear_codigo_admin(text,text), public.estado_pena(text), public.cobrar_semanas(text) to anon, authenticated;
