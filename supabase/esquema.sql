-- =====================================================================
--  LA PEÑA DE LA LOTERÍA · base de datos para Supabase
--  Pegar entero en: Supabase > SQL Editor > New query > Run
--  Se puede ejecutar más de una vez sin romper nada.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------- TABLAS ----------
create table if not exists public.penas (
  id          uuid primary key default gen_random_uuid(),
  nombre      text not null,
  cuota       numeric(8,2) not null default 5,
  inicio      date not null,
  codigo_hash text not null unique,
  creada      timestamptz not null default now()
);

create table if not exists public.miembros (
  id      uuid primary key default gen_random_uuid(),
  pena_id uuid not null references public.penas(id) on delete cascade,
  nombre  text not null,
  orden   int  not null default 0,
  activo  boolean not null default true
);

create table if not exists public.pagos (
  pena_id    uuid not null references public.penas(id) on delete cascade,
  semana     date not null,                       -- lunes de la semana
  miembro_id uuid not null references public.miembros(id) on delete cascade,
  pagado_en  timestamptz not null default now(),
  primary key (semana, miembro_id)
);

create table if not exists public.jugadas (
  id           uuid primary key default gen_random_uuid(),
  pena_id      uuid not null references public.penas(id) on delete cascade,
  semana       date not null,
  sorteo       text not null,
  fecha_sorteo date,
  numeros      text not null default '',
  importe      numeric(10,2) not null default 0,
  subido_por   text,
  estado       text not null default 'pendiente' check (estado in ('pendiente','sin premio','premiado')),
  premio       numeric(12,2) not null default 0,
  destino      text not null default 'bote' check (destino in ('bote','repartido')),
  notas        text,
  foto_path    text,
  creada       timestamptz not null default now()
);

-- Fondos: saldo a favor de cada participante (miembro_id) o fondo de premios (miembro_id nulo)
create table if not exists public.movimientos (
  id           uuid primary key default gen_random_uuid(),
  pena_id      uuid not null references public.penas(id) on delete cascade,
  miembro_id   uuid references public.miembros(id) on delete cascade,
  fecha        date not null default current_date,
  importe      numeric(10,2) not null,
  concepto     text not null default '',
  semana_cuota date,                                  -- si es una cuota pagada con el fondo
  creado       timestamptz not null default now()
);
alter table public.pagos   add column if not exists con_fondo  boolean not null default false;
alter table public.jugadas add column if not exists pagado_con text not null default 'cuotas';
do $$ begin
  alter table public.jugadas add constraint jugadas_pagado_con_chk check (pagado_con in ('cuotas','premios'));
exception when duplicate_object then null; end $$;

create index if not exists movimientos_pena_idx on public.movimientos(pena_id);
create index if not exists miembros_pena_idx on public.miembros(pena_id);
create index if not exists pagos_pena_idx    on public.pagos(pena_id);
create index if not exists jugadas_pena_idx  on public.jugadas(pena_id);

-- ---------- SEGURIDAD ----------
-- Nadie toca las tablas directamente: todo pasa por las funciones de abajo,
-- que exigen el código de la peña.
alter table public.penas    enable row level security;
alter table public.miembros enable row level security;
alter table public.pagos    enable row level security;
alter table public.jugadas  enable row level security;
alter table public.movimientos enable row level security;
revoke all on public.penas, public.miembros, public.pagos, public.jugadas, public.movimientos from anon, authenticated;

-- Devuelve el id de la peña a partir de su código (o error si no existe)
create or replace function public._pena(p_codigo text)
returns uuid language plpgsql stable security definer set search_path = '' as $$
declare v uuid;
begin
  select id into v from public.penas
   where codigo_hash = encode(extensions.digest(lower(trim(coalesce(p_codigo,''))), 'sha256'), 'hex');
  if v is null then
    raise exception 'Código de peña incorrecto' using errcode = '28000';
  end if;
  return v;
end $$;
revoke execute on function public._pena(text) from public, anon, authenticated;

-- ---------- FUNCIONES QUE USA LA APP ----------
create or replace function public.crear_pena(p_nombre text, p_cuota numeric, p_inicio date, p_codigo text, p_miembros text[])
returns void language plpgsql security definer set search_path = '' as $$
declare v uuid;
begin
  if length(trim(coalesce(p_codigo,''))) < 8 then
    raise exception 'El código tiene que tener al menos 8 caracteres';
  end if;
  begin
    insert into public.penas(nombre, cuota, inicio, codigo_hash)
    values (coalesce(nullif(trim(p_nombre),''),'La peña'), coalesce(p_cuota,5),
            date_trunc('week', coalesce(p_inicio, current_date))::date,
            encode(extensions.digest(lower(trim(p_codigo)), 'sha256'), 'hex'))
    returning id into v;
  exception when unique_violation then
    raise exception 'Ese código ya está en uso, elige otro';
  end;
  insert into public.miembros(pena_id, nombre, orden)
  select v, trim(n), o::int from unnest(p_miembros) with ordinality as t(n, o)
   where trim(n) <> '';
end $$;

create or replace function public.estado_pena(p_codigo text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v uuid;
begin
  v := public._pena(p_codigo);
  return jsonb_build_object(
    'pena', (select jsonb_build_object('nombre', nombre, 'cuota', cuota, 'inicio', inicio) from public.penas where id = v),
    'miembros', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre, 'orden', orden, 'activo', activo) order by orden)
                            from public.miembros where pena_id = v), '[]'::jsonb),
    'movimientos', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'miembro', miembro_id, 'fecha', fecha, 'importe', importe, 'concepto', concepto, 'cuota', semana_cuota is not null) order by fecha desc, creado desc)
                               from public.movimientos where pena_id = v), '[]'::jsonb),
    'pagos', coalesce((select jsonb_agg(jsonb_build_object('semana', semana, 'miembro', miembro_id, 'con_fondo', con_fondo))
                         from public.pagos where pena_id = v), '[]'::jsonb),
    'jugadas', coalesce((select jsonb_agg(to_jsonb(j) - 'pena_id' order by j.fecha_sorteo desc nulls last, j.creada desc)
                           from public.jugadas j where j.pena_id = v), '[]'::jsonb)
  );
end $$;

drop function if exists public.marcar_pago(text,date,uuid,boolean);
create or replace function public.marcar_pago(p_codigo text, p_semana date, p_miembro uuid, p_pagado boolean, p_con_fondo boolean default false)
returns void language plpgsql security definer set search_path = '' as $$
declare v uuid; w date := date_trunc('week', p_semana)::date; q numeric;
begin
  v := public._pena(p_codigo);
  if not exists (select 1 from public.miembros where id = p_miembro and pena_id = v) then
    raise exception 'Participante no encontrado';
  end if;
  select cuota into q from public.penas where id = v;
  if p_pagado then
    if exists (select 1 from public.pagos where miembro_id = p_miembro and semana = w) then return; end if;
    insert into public.pagos(pena_id, semana, miembro_id, con_fondo) values (v, w, p_miembro, coalesce(p_con_fondo,false));
    if p_con_fondo then
      insert into public.movimientos(pena_id, miembro_id, fecha, importe, concepto, semana_cuota)
      values (v, p_miembro, current_date, -q, 'Cuota semana del ' || to_char(w,'DD/MM'), w);
    end if;
  else
    delete from public.pagos where miembro_id = p_miembro and semana = w;
    delete from public.movimientos where miembro_id = p_miembro and semana_cuota = w;
  end if;
end $$;

-- Meter o sacar dinero de un fondo: p_miembro = participante, o nulo = fondo de premios
create or replace function public.movimiento_fondo(p_codigo text, p_miembro uuid, p_importe numeric, p_concepto text, p_fecha date)
returns void language plpgsql security definer set search_path = '' as $$
declare v uuid;
begin
  v := public._pena(p_codigo);
  if coalesce(p_importe,0) = 0 then raise exception 'Pon un importe'; end if;
  if p_miembro is not null and not exists (select 1 from public.miembros where id = p_miembro and pena_id = v) then
    raise exception 'Participante no encontrado';
  end if;
  insert into public.movimientos(pena_id, miembro_id, fecha, importe, concepto)
  values (v, p_miembro, coalesce(p_fecha, current_date), p_importe, coalesce(nullif(trim(p_concepto),''), case when p_importe > 0 then 'Ingreso' else 'Retirada' end));
end $$;

create or replace function public.borrar_movimiento(p_codigo text, p_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare v uuid;
begin
  v := public._pena(p_codigo);
  delete from public.movimientos where id = p_id and pena_id = v and semana_cuota is null;
end $$;

create or replace function public.guardar_jugada(p_codigo text, p_id uuid, p_datos jsonb)
returns uuid language plpgsql security definer set search_path = '' as $$
declare v uuid; r uuid; f date; s date;
begin
  v := public._pena(p_codigo);
  f := nullif(p_datos->>'fecha_sorteo','')::date;
  s := coalesce(date_trunc('week', f)::date, date_trunc('week', nullif(p_datos->>'semana','')::date)::date, date_trunc('week', current_date)::date);
  if p_id is null then
    insert into public.jugadas(pena_id, semana, sorteo, fecha_sorteo, numeros, importe, subido_por, estado, premio, destino, notas, foto_path, pagado_con)
    values (v, s, coalesce(p_datos->>'sorteo','Otro'), f, coalesce(p_datos->>'numeros',''),
            coalesce(nullif(p_datos->>'importe','')::numeric,0), nullif(p_datos->>'subido_por',''),
            coalesce(p_datos->>'estado','pendiente'), coalesce(nullif(p_datos->>'premio','')::numeric,0),
            coalesce(p_datos->>'destino','bote'), nullif(p_datos->>'notas',''), nullif(p_datos->>'foto_path',''),
            coalesce(nullif(p_datos->>'pagado_con',''),'cuotas'))
    returning id into r;
  else
    update public.jugadas set
      semana = s, sorteo = coalesce(p_datos->>'sorteo', sorteo), fecha_sorteo = f,
      numeros = coalesce(p_datos->>'numeros',''), importe = coalesce(nullif(p_datos->>'importe','')::numeric,0),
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

create or replace function public.borrar_jugada(p_codigo text, p_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare v uuid;
begin
  v := public._pena(p_codigo);
  delete from public.jugadas where id = p_id and pena_id = v;
end $$;

create or replace function public.guardar_pena(p_codigo text, p_nombre text, p_cuota numeric, p_inicio date)
returns void language plpgsql security definer set search_path = '' as $$
declare v uuid;
begin
  v := public._pena(p_codigo);
  update public.penas set
    nombre = coalesce(nullif(trim(p_nombre),''), nombre),
    cuota  = coalesce(p_cuota, cuota),
    inicio = coalesce(date_trunc('week', p_inicio)::date, inicio)
  where id = v;
end $$;

create or replace function public.guardar_miembro(p_codigo text, p_id uuid, p_nombre text)
returns void language plpgsql security definer set search_path = '' as $$
declare v uuid;
begin
  v := public._pena(p_codigo);
  if trim(coalesce(p_nombre,'')) = '' then raise exception 'Escribe un nombre'; end if;
  if p_id is null then
    insert into public.miembros(pena_id, nombre, orden)
    values (v, trim(p_nombre), coalesce((select max(orden)+1 from public.miembros where pena_id = v), 1));
  else
    update public.miembros set nombre = trim(p_nombre), activo = true where id = p_id and pena_id = v;
  end if;
end $$;

-- Quitar no borra: el participante deja de salir, pero sus pagos siguen contando en el bote
create or replace function public.quitar_miembro(p_codigo text, p_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare v uuid;
begin
  v := public._pena(p_codigo);
  update public.miembros set activo = false where id = p_id and pena_id = v;
end $$;

revoke execute on function public.crear_pena(text,numeric,date,text,text[]),
  public.estado_pena(text), public.marcar_pago(text,date,uuid,boolean,boolean),
  public.movimiento_fondo(text,uuid,numeric,text,date), public.borrar_movimiento(text,uuid),
  public.guardar_jugada(text,uuid,jsonb), public.borrar_jugada(text,uuid),
  public.guardar_pena(text,text,numeric,date), public.guardar_miembro(text,uuid,text),
  public.quitar_miembro(text,uuid) from public;
grant execute on function public.crear_pena(text,numeric,date,text,text[]),
  public.estado_pena(text), public.marcar_pago(text,date,uuid,boolean,boolean),
  public.movimiento_fondo(text,uuid,numeric,text,date), public.borrar_movimiento(text,uuid),
  public.guardar_jugada(text,uuid,jsonb), public.borrar_jugada(text,uuid),
  public.guardar_pena(text,text,numeric,date), public.guardar_miembro(text,uuid,text),
  public.quitar_miembro(text,uuid) to anon, authenticated;

-- ---------- FOTOS DE DÉCIMOS Y BOLETOS ----------
-- Carpeta pública de solo imágenes (máx. 5 MB). Se puede subir, pero no borrar ni cambiar.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('boletos', 'boletos', true, 5242880, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public = true, file_size_limit = 5242880,
  allowed_mime_types = array['image/jpeg','image/png','image/webp'];

drop policy if exists "pena subir fotos" on storage.objects;
create policy "pena subir fotos" on storage.objects
  for insert to anon, authenticated
  with check (bucket_id = 'boletos');
