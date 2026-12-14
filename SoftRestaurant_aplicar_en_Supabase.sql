-- Ventas importadas de Soft Restaurant® (módulo adicional; no toca registros ni formatos existentes).
-- Los datos los escribe ÚNICAMENTE la función de servidor sr-sync (rol de servicio). Los usuarios solo consultan.

-- Renglones de los reportes del POS. reporte: ventas_dia, horas, productos, grupos, meseros, cortes, turnos,
-- cortesias, descuentos, canc_productos, canc_cuentas. datos: las columnas del reporte tal como las entrega Soft Restaurant.
create table public.sr_datos (
  reporte text not null check (reporte ~ '^[a-z_]{3,30}$'),
  empresa text not null check (length(empresa) between 1 and 20),
  fecha date not null,
  clave text not null check (length(clave) <= 200),
  datos jsonb not null check (jsonb_typeof(datos) = 'object' and pg_column_size(datos) < 20000),
  importado_en timestamptz not null default now(),
  primary key (reporte, empresa, fecha, clave)
);
create index sr_datos_fecha on public.sr_datos (fecha, reporte);

create table public.sr_empresas (
  empresa text primary key,
  nombre text not null,
  actualizado_en timestamptz not null default now()
);

-- Bitácora de cada importación (manual o programada).
create table public.sr_sync_log (
  id bigint generated always as identity primary key,
  iniciado_en timestamptz not null default now(),
  terminado_en timestamptz,
  origen text not null check (origen in ('manual', 'auto')),
  usuario uuid references auth.users(id) on delete set null,
  desde date not null,
  hasta date not null,
  ok boolean,
  filas int,
  mensaje text,
  detalle jsonb
);
create index sr_sync_log_inicio on public.sr_sync_log (iniciado_en desc);

-- Token de la tarea programada. Lo genera la base; nadie lo ve desde la API (RLS sin políticas, sin permisos a usuarios).
create table public.sr_secreto (
  unico boolean primary key default true check (unico),
  token text not null default replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '')
);
insert into public.sr_secreto default values;

alter table public.sr_datos enable row level security;
alter table public.sr_empresas enable row level security;
alter table public.sr_sync_log enable row level security;
alter table public.sr_secreto enable row level security;
revoke all on public.sr_datos, public.sr_empresas, public.sr_sync_log, public.sr_secreto from anon, authenticated;
grant select on public.sr_datos, public.sr_empresas, public.sr_sync_log to authenticated;
revoke all on sequence public.sr_sync_log_id_seq from anon, authenticated;

-- Quién consulta las ventas del POS: información financiera, mismos puestos que ven Ventas diarias (LD-08).
create function public.sr_puede_ver() returns boolean language sql stable security definer set search_path = '' as $$
  select public.usuario_operativo() and public.tengo_rol('super_admin', 'direccion', 'administrador', 'jefe_operaciones', 'analista_contable')
$$;
-- Quién puede lanzar una importación a mano.
create function public.sr_puede_sincronizar() returns boolean language sql stable security definer set search_path = '' as $$
  select public.usuario_operativo() and public.tengo_rol('super_admin', 'direccion', 'administrador')
$$;
revoke all on function public.sr_puede_ver(), public.sr_puede_sincronizar() from public, anon;
grant execute on function public.sr_puede_ver(), public.sr_puede_sincronizar() to authenticated;

create policy sr_datos_ver on public.sr_datos for select to authenticated using ((select public.sr_puede_ver()));
create policy sr_empresas_ver on public.sr_empresas for select to authenticated using ((select public.sr_puede_ver()));
create policy sr_sync_ver on public.sr_sync_log for select to authenticated using ((select public.sr_puede_ver()));

-- Reemplaza, en una sola transacción, los renglones de un reporte y empresa dentro de un periodo.
-- Solo la llama la función de servidor. Si la lectura del portal falla, la función no llega aquí: nunca se borra a ciegas.
create function public.sr_reemplazar(p_reporte text, p_empresa text, p_empresa_nombre text, p_desde date, p_hasta date, p_filas jsonb)
returns int language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  if p_desde is null or p_hasta is null or p_desde > p_hasta or p_hasta - p_desde > 31 then raise exception 'Periodo inválido'; end if;
  if p_filas is null or jsonb_typeof(p_filas) <> 'array' then raise exception 'Renglones inválidos'; end if;
  if p_reporte is null or p_empresa is null then raise exception 'Reporte o empresa inválidos'; end if;
  insert into public.sr_empresas (empresa, nombre) values (p_empresa, coalesce(nullif(p_empresa_nombre, ''), p_empresa))
    on conflict (empresa) do update set nombre = excluded.nombre, actualizado_en = now();
  delete from public.sr_datos where reporte = p_reporte and empresa = p_empresa and fecha between p_desde and p_hasta;
  insert into public.sr_datos (reporte, empresa, fecha, clave, datos)
    select distinct on ((f->>'fecha')::date, f->>'clave') p_reporte, p_empresa, (f->>'fecha')::date, f->>'clave', f->'datos'
    from jsonb_array_elements(p_filas) with ordinality as t(f, pos)
    where (f->>'fecha')::date between p_desde and p_hasta
    order by (f->>'fecha')::date, f->>'clave', pos desc; -- si una llave viene repetida, queda la última
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.sr_reemplazar(text, text, text, date, date, jsonb) from public, anon, authenticated;
grant execute on function public.sr_reemplazar(text, text, text, date, date, jsonb) to service_role;

-- Abre el registro de una importación solo si no hay otra en curso (candado de transacción: dos llamadas simultáneas no pasan ambas).
-- Una importación que quedó sin cerrar deja de bloquear después de p_espera_seg segundos.
create function public.sr_iniciar(p_origen text, p_usuario uuid, p_desde date, p_hasta date, p_espera_seg int default 180)
returns bigint language plpgsql security definer set search_path = '' as $$
declare v bigint;
begin
  perform pg_advisory_xact_lock(hashtext('sr_sync'));
  if exists (select 1 from public.sr_sync_log where terminado_en is null and iniciado_en > now() - make_interval(secs => greatest(coalesce(p_espera_seg, 180), 30))) then return null; end if;
  insert into public.sr_sync_log (origen, usuario, desde, hasta) values (p_origen, p_usuario, p_desde, p_hasta) returning id into v;
  return v;
end $$;
revoke all on function public.sr_iniciar(text, uuid, date, date, int) from public, anon, authenticated;
grant execute on function public.sr_iniciar(text, uuid, date, date, int) to service_role;
-- Importación automática de Soft Restaurant. Solo en Supabase (requiere pg_cron y pg_net).
-- La base llama a la función sr-sync cuatro veces al día; se identifica con el token de public.sr_secreto,
-- que nunca sale de la base ni se muestra. Horas en UTC: 07:15, 13:15, 19:15 y 23:15 de Guadalajara (UTC-6).
create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;

create function public.sr_llamar_sync() returns void language plpgsql security definer set search_path = '' as $$
begin
  perform net.http_post(
    url := 'https://tmqbstekpqoqrnmrkjkh.supabase.co/functions/v1/sr-sync',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-sr-cron', (select token from public.sr_secreto)),
    body := '{}'::jsonb,
    timeout_milliseconds := 140000);
end $$;
revoke all on function public.sr_llamar_sync() from public, anon, authenticated;

select cron.schedule('sr-sync-automatico', '15 13,19 * * *', $$select public.sr_llamar_sync()$$);
select cron.schedule('sr-sync-automatico-noche', '15 1,5 * * *', $$select public.sr_llamar_sync()$$);
