-- =====================================================================
-- PREVESA · Inspección de Mixers — Actualización de base de datos
-- Agrega: empresas del grupo, conductores con usuario (cédula + PIN),
-- lecturas de kilometraje / horómetro, inventario por empresa y
-- fotos opcionales del antes y el después.
--
-- Cómo usarlo: Supabase → SQL Editor → New query → pega todo → Run.
-- Es seguro ejecutarlo más de una vez. No borra ni modifica datos existentes.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------------
-- 1. EMPRESAS DEL GRUPO
-- ---------------------------------------------------------------------
create table if not exists public.empresas (
  id      uuid primary key default gen_random_uuid(),
  nombre  text not null,
  nit     text,
  color   text default '#1F5AA8',
  activo  boolean not null default true,
  creado  timestamptz not null default now()
);
create unique index if not exists empresas_nombre_uk on public.empresas (lower(nombre));

alter table public.vehiculos
  add column if not exists empresa_id uuid references public.empresas(id) on delete set null;
create index if not exists vehiculos_empresa_idx on public.vehiculos(empresa_id);

-- ---------------------------------------------------------------------
-- 2. CONDUCTORES (ingresan con cédula + PIN personal)
-- ---------------------------------------------------------------------
create table if not exists public.conductores (
  id               uuid primary key default gen_random_uuid(),
  nombre           text not null,
  cedula           text not null unique,
  telefono         text,
  empresa_id       uuid references public.empresas(id) on delete set null,
  vehiculo_id      uuid references public.vehiculos(id) on delete set null,
  pin_hash         text not null,
  activo           boolean not null default true,
  intentos         int not null default 0,
  bloqueado_hasta  timestamptz,
  creado           timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- 3. LECTURAS DE KILOMETRAJE Y HORÓMETRO
-- ---------------------------------------------------------------------
create table if not exists public.lecturas (
  id              uuid primary key default gen_random_uuid(),
  vehiculo_id     uuid not null references public.vehiculos(id),
  conductor_id    uuid references public.conductores(id) on delete set null,
  fecha           date not null default current_date,
  km              numeric check (km >= 0),
  horometro       numeric check (horometro >= 0),
  obs             text,
  registrado_por  text,
  creado          timestamptz not null default now(),
  constraint lecturas_algun_valor check (km is not null or horometro is not null)
);
create index if not exists lecturas_veh_idx on public.lecturas(vehiculo_id, fecha desc);

-- ---------------------------------------------------------------------
-- 4. INVENTARIO POR EMPRESA + MOVIMIENTOS
-- ---------------------------------------------------------------------
create table if not exists public.inventario (
  id           uuid primary key default gen_random_uuid(),
  empresa_id   uuid not null references public.empresas(id) on delete restrict,
  nombre       text not null,
  categoria    text,
  unidad       text not null default 'und',
  stock        numeric not null default 0,
  minimo       numeric not null default 0,
  ubicacion    text,
  vehiculo_id  uuid references public.vehiculos(id) on delete set null,
  vence        date,
  notas        text,
  creado       timestamptz not null default now(),
  actualizado  timestamptz not null default now()
);
create index if not exists inventario_empresa_idx on public.inventario(empresa_id);

create table if not exists public.inventario_movs (
  id        uuid primary key default gen_random_uuid(),
  item_id   uuid not null references public.inventario(id) on delete cascade,
  tipo      text not null check (tipo in ('entrada','salida','ajuste')),
  cantidad  numeric not null check (cantidad >= 0),
  saldo     numeric,
  motivo    text,
  usuario   text default (auth.jwt() ->> 'email'),
  creado    timestamptz not null default now()
);
create index if not exists inventario_movs_item_idx on public.inventario_movs(item_id, creado desc);

-- El stock solo cambia a través de movimientos (queda trazabilidad)
create or replace function public._inv_mov() returns trigger
language plpgsql security definer set search_path = public as $$
declare s numeric;
begin
  select stock into s from public.inventario where id = new.item_id for update;
  if not found then raise exception 'item_invalido'; end if;
  if new.tipo = 'entrada' then s := s + new.cantidad;
  elsif new.tipo = 'salida' then
    s := s - new.cantidad;
    if s < 0 then raise exception 'stock_insuficiente'; end if;
  else s := new.cantidad;
  end if;
  new.saldo := s;
  update public.inventario set stock = s, actualizado = now() where id = new.item_id;
  return new;
end $$;

drop trigger if exists inventario_movs_stock on public.inventario_movs;
create trigger inventario_movs_stock before insert on public.inventario_movs
  for each row execute function public._inv_mov();


-- ---------------------------------------------------------------------
-- 4b. EVIDENCIA FOTOGRÁFICA (antes / después) — siempre opcional
-- ---------------------------------------------------------------------
do $$
declare t text;
begin
  select format_type(a.atttypid, a.atttypmod) into t
  from pg_attribute a where a.attrelid = 'public.inspecciones'::regclass and a.attname = 'id';
  execute format($f$
    create table if not exists public.evidencias (
      id             uuid primary key default gen_random_uuid(),
      inspeccion_id  %s not null references public.inspecciones(id) on delete cascade,
      item           text,
      tipo           text not null check (tipo in ('antes','despues')),
      path           text not null,
      subido_por     text,
      creado         timestamptz not null default now()
    )$f$, t);
end $$;
create index if not exists evidencias_insp_idx on public.evidencias(inspeccion_id);

-- Bucket privado (máx. 5 MB por foto, solo imágenes)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('evidencias', 'evidencias', false, 5242880, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public = false,
  file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

-- Inspectores solo pueden SUBIR fotos a la carpeta "antes/" (no ver, ni borrar, ni reemplazar)
drop policy if exists evid_subir_antes on storage.objects;
create policy evid_subir_antes on storage.objects for insert to anon, authenticated
  with check (bucket_id = 'evidencias' and (storage.foldername(name))[1] = 'antes');
-- Administradores: control total del bucket
drop policy if exists evid_admin on storage.objects;
create policy evid_admin on storage.objects for all to authenticated
  using (bucket_id = 'evidencias' and public.es_admin())
  with check (bucket_id = 'evidencias' and public.es_admin());

-- ---------------------------------------------------------------------
-- 5. SEGURIDAD (RLS): solo administradores leen/escriben directamente.
--    Inspectores y conductores pasan por funciones controladas.
-- ---------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['empresas','conductores','lecturas','inventario','inventario_movs','evidencias'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists admin_todo on public.%I', t);
    execute format('create policy admin_todo on public.%I for all to authenticated using (public.es_admin()) with check (public.es_admin())', t);
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 6. FUNCIONES
-- ---------------------------------------------------------------------

-- 6.1 Flota para inspectores (incluye empresa). La app usa la función
--     anterior "inspector_vehiculos" si esta no existe.
create or replace function public.inspector_flota(p_pin text)
returns table(id uuid, placa text, interno text, conductor text, empresa_id uuid, empresa text)
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.config where clave = 'pin_inspectores' and valor = p_pin) then
    raise exception 'pin_invalido';
  end if;
  return query
    select v.id, v.placa::text, v.interno::text, v.conductor::text, v.empresa_id, e.nombre::text
    from public.vehiculos v
    left join public.empresas e on e.id = v.empresa_id
    where coalesce(v.activo, true)
    order by e.nombre nulls last, v.placa;
end $$;
grant execute on function public.inspector_flota(text) to anon, authenticated;

-- 6.2 Validación de conductor (interna). Bloquea 10 min tras 5 intentos fallidos.
create or replace function public._conductor_auth(p_cedula text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare c public.conductores;
begin
  select * into c from public.conductores where cedula = trim(coalesce(p_cedula, ''));
  if not found or not c.activo then
    return jsonb_build_object('error', 'conductor_invalido');
  end if;
  if c.bloqueado_hasta is not null and c.bloqueado_hasta > now() then
    return jsonb_build_object('error', 'conductor_bloqueado');
  end if;
  if c.pin_hash is distinct from crypt(coalesce(p_pin, ''), c.pin_hash) then
    update public.conductores
       set intentos        = case when intentos >= 4 then 0 else intentos + 1 end,
           bloqueado_hasta = case when intentos >= 4 then now() + interval '10 minutes' else null end
     where id = c.id;
    return jsonb_build_object('error', 'conductor_invalido');
  end if;
  if c.intentos > 0 or c.bloqueado_hasta is not null then
    update public.conductores set intentos = 0, bloqueado_hasta = null where id = c.id;
  end if;
  return jsonb_build_object('id', c.id, 'nombre', c.nombre,
                            'empresa_id', c.empresa_id, 'vehiculo_id', c.vehiculo_id);
end $$;
revoke all on function public._conductor_auth(text, text) from public, anon, authenticated;

-- 6.3 Ingreso del conductor: datos, vehículos disponibles e historial propio
create or replace function public.conductor_login(p_cedula text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a jsonb; v_emp uuid; v_veh uuid; v_id uuid;
begin
  a := public._conductor_auth(p_cedula, p_pin);
  if a ? 'error' then return a; end if;
  v_id  := (a->>'id')::uuid;
  v_emp := nullif(a->>'empresa_id', '')::uuid;
  v_veh := nullif(a->>'vehiculo_id', '')::uuid;
  return jsonb_build_object(
    'conductor', jsonb_build_object(
        'id', v_id, 'nombre', a->>'nombre',
        'empresa', (select nombre from public.empresas where id = v_emp)),
    'vehiculos', coalesce((
        select jsonb_agg(x order by x.asignado desc, x.placa)
        from (
          select v.id, v.placa::text as placa, v.interno::text as interno,
                 coalesce(v.id = v_veh, false) as asignado,
                 l.km as ult_km, l.horometro as ult_horometro, l.fecha as ult_fecha
          from public.vehiculos v
          left join lateral (
            select max(km) km, max(horometro) horometro, max(fecha) fecha
            from public.lecturas where vehiculo_id = v.id
          ) l on true
          where coalesce(v.activo, true)
            and (v.id = v_veh or (v_emp is not null and v.empresa_id = v_emp))
        ) x), '[]'::jsonb),
    'historial', coalesce((
        select jsonb_agg(h order by h.creado desc)
        from (
          select l.id, l.fecha, l.km, l.horometro, l.obs, l.creado, v.placa::text as placa
          from public.lecturas l join public.vehiculos v on v.id = l.vehiculo_id
          where l.conductor_id = v_id
          order by l.creado desc limit 15
        ) h), '[]'::jsonb)
  );
end $$;
grant execute on function public.conductor_login(text, text) to anon, authenticated;

-- 6.4 Registro de lectura por el conductor (valida que no retroceda)
create or replace function public.conductor_registrar_lectura(p_cedula text, p_pin text, p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a jsonb; v public.vehiculos; v_km numeric; v_h numeric; lk numeric; lh numeric; f date; rid uuid;
begin
  a := public._conductor_auth(p_cedula, p_pin);
  if a ? 'error' then return a; end if;

  select * into v from public.vehiculos where id = nullif(p->>'vehiculo_id', '')::uuid and coalesce(activo, true);
  if not found or not (
       coalesce(v.id = nullif(a->>'vehiculo_id', '')::uuid, false)
    or coalesce(v.empresa_id = nullif(a->>'empresa_id', '')::uuid, false)) then
    return jsonb_build_object('error', 'vehiculo_invalido');
  end if;

  v_km := nullif(trim(coalesce(p->>'km', '')), '')::numeric;
  v_h  := nullif(trim(coalesce(p->>'horometro', '')), '')::numeric;
  if v_km is null and v_h is null then return jsonb_build_object('error', 'lectura_vacia'); end if;
  if coalesce(v_km, 0) < 0 or coalesce(v_h, 0) < 0 then return jsonb_build_object('error', 'lectura_invalida'); end if;

  f := coalesce(nullif(p->>'fecha', '')::date, current_date);
  if f > current_date + 1 then return jsonb_build_object('error', 'fecha_invalida'); end if;

  select max(km), max(horometro) into lk, lh from public.lecturas where vehiculo_id = v.id;
  if v_km is not null and lk is not null and v_km < lk then
    return jsonb_build_object('error', 'km_menor', 'ultimo', lk);
  end if;
  if v_h is not null and lh is not null and v_h < lh then
    return jsonb_build_object('error', 'horometro_menor', 'ultimo', lh);
  end if;

  insert into public.lecturas (vehiculo_id, conductor_id, fecha, km, horometro, obs, registrado_por)
  values (v.id, (a->>'id')::uuid, f, v_km, v_h, nullif(trim(coalesce(p->>'obs', '')), ''), a->>'nombre')
  returning id into rid;
  return jsonb_build_object('ok', true, 'id', rid);
end $$;
grant execute on function public.conductor_registrar_lectura(text, text, jsonb) to anon, authenticated;

-- 6.5 Crear / editar conductor desde el panel de administración (cifra el PIN)
create or replace function public.admin_guardar_conductor(p jsonb)
returns uuid language plpgsql security definer set search_path = public, extensions as $$
declare rid uuid; v_pin text;
begin
  if not public.es_admin() then raise exception 'no_autorizado'; end if;
  v_pin := nullif(trim(coalesce(p->>'pin', '')), '');
  if v_pin is not null and length(v_pin) < 4 then raise exception 'pin_corto'; end if;

  if nullif(p->>'id', '') is null then
    if v_pin is null then raise exception 'pin_corto'; end if;
    insert into public.conductores (nombre, cedula, telefono, empresa_id, vehiculo_id, pin_hash, activo)
    values (trim(p->>'nombre'), trim(p->>'cedula'), nullif(trim(coalesce(p->>'telefono', '')), ''),
            nullif(p->>'empresa_id', '')::uuid, nullif(p->>'vehiculo_id', '')::uuid,
            crypt(v_pin, gen_salt('bf')), coalesce((p->>'activo')::boolean, true))
    returning id into rid;
  else
    rid := (p->>'id')::uuid;
    update public.conductores set
      nombre          = trim(p->>'nombre'),
      cedula          = trim(p->>'cedula'),
      telefono        = nullif(trim(coalesce(p->>'telefono', '')), ''),
      empresa_id      = nullif(p->>'empresa_id', '')::uuid,
      vehiculo_id     = nullif(p->>'vehiculo_id', '')::uuid,
      activo          = coalesce((p->>'activo')::boolean, activo),
      pin_hash        = case when v_pin is not null then crypt(v_pin, gen_salt('bf')) else pin_hash end,
      intentos        = 0,
      bloqueado_hasta = null
    where id = rid;
  end if;
  return rid;
end $$;
revoke all on function public.admin_guardar_conductor(jsonb) from public, anon;
grant execute on function public.admin_guardar_conductor(jsonb) to authenticated;

-- 6.6 Adjuntar fotos del "antes" a la inspección que el inspector acaba de enviar
create or replace function public.inspector_adjuntar_fotos(p_pin text, p_vehiculo text, p_seccion text, p_fotos jsonb)
returns int language plpgsql security definer set search_path = public as $$
declare v_insp public.inspecciones.id%type; n int;
begin
  if not exists (select 1 from public.config where clave = 'pin_inspectores' and valor = p_pin) then
    raise exception 'pin_invalido';
  end if;
  select id into v_insp from public.inspecciones
   where vehiculo_id::text = p_vehiculo and seccion = p_seccion and creado > now() - interval '20 minutes'
   order by creado desc limit 1;
  if v_insp is null then raise exception 'inspeccion_no_encontrada'; end if;
  insert into public.evidencias (inspeccion_id, item, tipo, path, subido_por)
  select v_insp, nullif(f->>'item', ''), 'antes', f->>'path',
         (select inspector from public.inspecciones where id = v_insp)
  from jsonb_array_elements(coalesce(p_fotos, '[]'::jsonb)) f
  where f->>'path' like 'antes/%' and f->>'path' not like '%..%';
  get diagnostics n = row_count;
  return n;
end $$;
grant execute on function public.inspector_adjuntar_fotos(text, text, text, jsonb) to anon, authenticated;

-- ---------------------------------------------------------------------
-- 7. TIEMPO REAL (el panel se actualiza solo)
-- ---------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['empresas','conductores','lecturas','inventario','inventario_movs','evidencias'] loop
    begin
      execute format('alter publication supabase_realtime add table public.%I', t);
    exception when duplicate_object or undefined_object then null;
    end;
  end loop;
end $$;

notify pgrst, 'reload schema';
