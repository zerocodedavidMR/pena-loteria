-- No dejar subir dos veces el mismo boleto: mismas apuestas, mismo juego y sorteos que se solapan
create or replace function public._huella(t text) returns text language sql immutable set search_path = '' as $$
  select coalesce(string_agg(l, '|' order by l collate "C"), '') from (
    select array_to_string(array(select (m.v[1])::int::text from regexp_matches(line, '\d+', 'g') with ordinality m(v, i) order by m.i), '-') l
    from regexp_split_to_table(coalesce(t, ''), E'[\\n/;]') line) x
  where l <> '' $$;
create or replace function public._jugada_no_repetida() returns trigger language plpgsql set search_path = '' as $$
begin
  if new.fecha_sorteo is null or public._huella(new.numeros) = '' then return new; end if;
  if exists (select 1 from public.jugadas j
             where j.pena_id = new.pena_id and j.id <> new.id and j.sorteo = new.sorteo and j.fecha_sorteo is not null
               and coalesce(j.fecha_inicio, j.fecha_sorteo) <= new.fecha_sorteo
               and coalesce(new.fecha_inicio, new.fecha_sorteo) <= j.fecha_sorteo
               and public._huella(j.numeros) = public._huella(new.numeros)) then
    raise exception 'Este boleto ya está subido: tiene las mismas apuestas para los mismos sorteos';
  end if;
  return new;
end $$;
drop trigger if exists jugada_no_repetida on public.jugadas;
create trigger jugada_no_repetida before insert or update of numeros, sorteo, fecha_sorteo, fecha_inicio on public.jugadas
  for each row execute function public._jugada_no_repetida();
