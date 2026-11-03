-- Corrige el guardado de precios del panel /admin.
-- Recrea de forma idempotente las funciones que usa el panel y el sitio para
-- leer y escribir el catálogo. No toca reservas, agenda ni bloqueos.
--
-- Ejecutar UNA vez en el SQL Editor de Supabase (rol postgres), después de
-- 202610190001_booking_backend.sql y 202610290001_panel_integration.sql.
--
-- Motivo: la versión versionada de 202610290001 quedó truncada y el panel podía
-- devolver un error genérico al guardar porque las funciones no coincidían con
-- el contrato actual (p_data / memberships). Esta migración las deja alineadas.

begin;

-- La escritura del panel serializa contra reservas y bloqueos. Si la función
-- existe se reemplaza con la misma definición de la migración base.
create or replace function jc_private.lock_agenda() returns void
language plpgsql volatile security definer set search_path = pg_catalog
as $$ begin
  if current_setting('transaction_isolation') <> 'read committed' then
    raise exception using errcode = '40001', message = 'Reintentá la operación en una transacción READ COMMITTED.';
  end if;
  perform pg_advisory_xact_lock(741932, 1);
end $$;

create table if not exists jc_private.site_settings (
  singleton boolean primary key default true check (singleton),
  memberships jsonb not null default '[]'::jsonb,
  updated_at timestamptz not null default clock_timestamp(),
  constraint site_settings_memberships_array check (jsonb_typeof(memberships) = 'array')
);

insert into jc_private.site_settings(singleton, memberships)
values (true, '[]'::jsonb)
on conflict (singleton) do nothing;

alter table jc_private.site_settings enable row level security;
alter table jc_private.site_settings force row level security;
revoke all on table jc_private.site_settings from public, anon, authenticated;

create or replace function public.public_site_catalog() returns jsonb
language sql stable security definer set search_path = pg_catalog set timezone = 'UTC'
as $$
  select jsonb_build_object(
    'enabled', s.enabled,
    'timezone', s.timezone,
    'horizon_days', s.horizon_days,
    'updated_at', c.updated_at,
    'services', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', v.id,
        'name', v.name,
        'price', v.price,
        'duration_minutes', v.duration_minutes,
        'modes', v.modes
      ) order by v.name, v.id)
      from jc_private.services v
      where v.active and v.price is not null and v.duration_minutes is not null
    ), '[]'::jsonb),
    'memberships', c.memberships
  )
  from jc_private.settings s
  cross join jc_private.site_settings c
  where s.singleton and c.singleton
$$;

create or replace function public.public_blocked_ranges(p_from date, p_to date)
returns table(starts_at timestamptz, ends_at timestamptz)
language plpgsql stable security definer set search_path = pg_catalog set timezone = 'UTC'
as $$ declare lo timestamptz; hi timestamptz; begin
  if p_from is null or p_to is null or not isfinite(p_from) or not isfinite(p_to)
    or p_to < p_from or p_to - p_from > 365 then
    raise exception using errcode = '22023', message = 'Elegí un rango de hasta 366 días inclusive.';
  end if;
  lo := p_from::timestamp at time zone 'America/Argentina/Buenos_Aires';
  hi := (p_to + 1)::timestamp at time zone 'America/Argentina/Buenos_Aires';
  return query
    select a.starts_at, a.ends_at
    from jc_private.agenda a
    where a.kind = 'block' and a.occupied && tstzrange(lo, hi, '[)')
    order by a.starts_at, a.id;
end $$;

create or replace function public.admin_save_site_catalog(p_data jsonb) returns jsonb
language plpgsql volatile security definer set search_path = pg_catalog
as $$ declare item jsonb; begin
  perform jc_private.lock_agenda();
  perform jc_private.require_admin();
  if jsonb_typeof(p_data) is distinct from 'object'
    or jsonb_typeof(p_data->'memberships') is distinct from 'array'
    or jsonb_array_length(p_data->'memberships') > 20 then
    raise exception using errcode = '22023', message = 'Enviá la lista de membresías (hasta 20).';
  end if;
  for item in select value from jsonb_array_elements(p_data->'memberships') loop
    if jsonb_typeof(item) is distinct from 'object'
      or jsonb_typeof(item->'id') is distinct from 'string'
      or jsonb_typeof(item->'name') is distinct from 'string'
      or jsonb_typeof(item->'amount') is distinct from 'number'
      or (item->>'id') !~ '^[a-z0-9][a-z0-9-]{0,39}$'
      or char_length(btrim(item->>'name')) not between 1 and 80
      or (item->>'amount')::numeric < 0
      or (item->>'amount')::numeric > 10000000 then
      raise exception using errcode = '22023', message = 'Revisá el identificador, nombre y precio de cada membresía.';
    end if;
  end loop;
  if exists (
    select 1 from jsonb_array_elements(p_data->'memberships') x
    group by x->>'id' having count(*) > 1
  ) then
    raise exception using errcode = '23505', message = 'Hay membresías duplicadas.';
  end if;
  update jc_private.site_settings
  set memberships = p_data->'memberships', updated_at = clock_timestamp()
  where singleton;
  return jsonb_build_object('success', true);
exception
  when unique_violation then
    raise exception using errcode = '23505', message = 'Hay membresías duplicadas.';
  when invalid_text_representation or numeric_value_out_of_range or check_violation then
    raise exception using errcode = '22023', message = 'Revisá los precios de las membresías.';
end $$;

-- Recrea el guardado de servicios y franjas con el contrato actual del panel.
create or replace function public.admin_save_config(p_data jsonb) returns jsonb
language plpgsql volatile security definer set search_path = pg_catalog
as $$ declare s jsonb; item jsonb; sid uuid; hid uuid; v_modes text[]; field text; begin
  perform jc_private.lock_agenda();
  perform jc_private.require_admin();
  s := p_data->'settings';
  if jsonb_typeof(p_data) is distinct from 'object' or jsonb_typeof(s) is distinct from 'object'
    or jsonb_typeof(p_data->'services') is distinct from 'array'
    or jsonb_typeof(p_data->'hours') is distinct from 'array'
    or not (s ?& array['enabled','timezone','break_minutes','travel_before_minutes','travel_after_minutes','slot_step_minutes','horizon_days'])
    or jsonb_array_length(p_data->'services') > 100 or jsonb_array_length(p_data->'hours') > 200 then
    raise exception using errcode = '22023', message = 'Enviá la configuración completa de agenda, servicios y franjas.';
  end if;
  if jsonb_typeof(s->'enabled') is distinct from 'boolean' or jsonb_typeof(s->'timezone') is distinct from 'string'
    or jsonb_typeof(s->'slot_step_minutes') is distinct from 'number'
    or jsonb_typeof(s->'horizon_days') is distinct from 'number' then
    raise exception using errcode = '22023', message = 'Revisá los tipos de los valores de configuración.';
  end if;
  foreach field in array array['break_minutes','travel_before_minutes','travel_after_minutes'] loop
    if jsonb_typeof(s->field) not in ('number','null') then
      raise exception using errcode = '22023', message = 'Descanso y traslados deben ser minutos enteros o null.';
    end if;
  end loop;
  update jc_private.settings set enabled = false, timezone = s->>'timezone',
    break_minutes = (s->>'break_minutes')::integer,
    travel_before_minutes = (s->>'travel_before_minutes')::integer,
    travel_after_minutes = (s->>'travel_after_minutes')::integer,
    slot_step_minutes = (s->>'slot_step_minutes')::integer,
    horizon_days = (s->>'horizon_days')::integer where singleton;
  if exists (select 1 from jsonb_array_elements(p_data->'services') x
    where x->>'id' is not null group by (x->>'id')::uuid having count(*) > 1) then
    raise exception using errcode = '22023', message = 'Hay servicios duplicados.';
  end if;
  update jc_private.services set active = false;
  for item in select value from jsonb_array_elements(p_data->'services') loop
    if jsonb_typeof(item) is distinct from 'object' or not (item ?& array['id','name','price','duration_minutes','modes','active'])
      or jsonb_typeof(item->'modes') is distinct from 'array'
      or jsonb_typeof(item->'name') is distinct from 'string'
      or jsonb_typeof(item->'active') is distinct from 'boolean'
      or jsonb_typeof(item->'price') not in ('number','null')
      or jsonb_typeof(item->'duration_minutes') not in ('number','null') then
      raise exception using errcode = '22023', message = 'Revisá los campos de cada servicio.';
    end if;
    sid := (item->>'id')::uuid;
    select array_agg(value) into v_modes from jsonb_array_elements_text(item->'modes');
    if sid is null then
      insert into jc_private.services(name,price,duration_minutes,modes,active)
      values (btrim(item->>'name'), (item->>'price')::numeric, (item->>'duration_minutes')::integer, v_modes, (item->>'active')::boolean);
    else
      update jc_private.services set name = btrim(item->>'name'), price = (item->>'price')::numeric,
        duration_minutes = (item->>'duration_minutes')::integer, modes = v_modes,
        active = (item->>'active')::boolean where id = sid;
      if not found then raise exception using errcode = '22023', message = 'El servicio indicado no existe.'; end if;
    end if;
  end loop;
  if exists (select 1 from jsonb_array_elements(p_data->'hours') x where x->>'id' is not null
    and not exists (select 1 from jc_private.hours h where h.id = (x->>'id')::uuid)) then
    raise exception using errcode = '22023', message = 'La franja indicada no existe.';
  end if;
  delete from jc_private.hours;
  for item in select value from jsonb_array_elements(p_data->'hours') loop
    if jsonb_typeof(item) is distinct from 'object'
      or not (item ?& array['weekday','mode','start_time','end_time','enabled'])
      or jsonb_typeof(item->'weekday') is distinct from 'number'
      or jsonb_typeof(item->'enabled') is distinct from 'boolean'
      or jsonb_typeof(item->'mode') is distinct from 'string'
      or jsonb_typeof(item->'start_time') is distinct from 'string'
      or jsonb_typeof(item->'end_time') is distinct from 'string'
      or (item->>'start_time') !~ '^([01][0-9]|2[0-3]):[0-5][0-9](:00)?$'
      or (item->>'end_time') !~ '^(([01][0-9]|2[0-3]):[0-5][0-9](:00)?|24:00(:00)?)$' then
      raise exception using errcode = '22023', message = 'Revisá los campos de cada franja.';
    end if;
    hid := coalesce((item->>'id')::uuid, gen_random_uuid());
    insert into jc_private.hours(id,weekday,mode,start_time,end_time,enabled)
    values (hid,(item->>'weekday')::integer,item->>'mode',(item->>'start_time')::time,
      (item->>'end_time')::time,(item->>'enabled')::boolean);
  end loop;
  if exists (select 1 from jc_private.hours a join jc_private.hours b
    on a.id < b.id and a.enabled and b.enabled and a.weekday = b.weekday and a.mode = b.mode
    and a.start_time < b.end_time and b.start_time < a.end_time) then
    raise exception using errcode = '22023', message = 'Las franjas habilitadas de una misma modalidad no pueden superponerse.';
  end if;
  if (s->>'enabled')::boolean and not jc_private.config_ready() then
    raise exception using errcode = '22023', message = 'Para activar completá servicios activos, días habilitados, descanso y traslados; domicilio requiere traslados mayores a cero.';
  end if;
  update jc_private.settings set enabled = (s->>'enabled')::boolean where singleton;
  return jsonb_build_object('success',true);
exception
  when unique_violation then raise exception using errcode = '23505', message = 'Hay identificadores o franjas duplicados.';
  when invalid_text_representation or invalid_datetime_format or datetime_field_overflow or numeric_value_out_of_range or check_violation or not_null_violation then
    raise exception using errcode = '22023', message = 'Revisá los valores de configuración.';
end $$;

revoke all on function public.public_site_catalog(),
  public.public_blocked_ranges(date, date),
  public.admin_save_site_catalog(jsonb),
  public.admin_save_config(jsonb) from public, anon, authenticated;

grant execute on function public.public_site_catalog(),
  public.public_blocked_ranges(date, date) to anon, authenticated;
grant execute on function public.admin_save_site_catalog(jsonb),
  public.admin_save_config(jsonb) to authenticated;

-- Precio pedido por el propietario: la membresía de 2 cortes pasa de $30.000 a
-- $32.000. Sólo se aplica si todavía tenía el importe anterior.
update jc_private.site_settings
set memberships = (
  select jsonb_agg(
    case
      when item->>'id' = 'membresia-2' and (item->>'amount')::numeric = 30000
        then jsonb_set(item, '{amount}', '32000'::jsonb)
      else item
    end
    order by ordinal
  )
  from jsonb_array_elements(memberships) with ordinality as t(item, ordinal)
),
updated_at = clock_timestamp()
where singleton
  and memberships @> '[{"id":"membresia-2","amount":30000}]'::jsonb;

notify pgrst, 'reload schema';

commit;
