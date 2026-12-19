-- Fix: Supabase's pg-safeupdate rejects the bare UPDATE/DELETE inside
-- public.admin_save_config when it is called through PostgREST. The SQL editor
-- runs as postgres and does not reproduce the error, but the panel does
-- (SQLSTATE 21000: UPDATE requires a WHERE clause).
--
-- This migration patches the deployed function definition in place, adding
-- WHERE true to the two full-table statements, then applies the two prices
-- requested by the owner.

do $$
declare
  def text;
  fixed text;
begin
  def := pg_get_functiondef('public.admin_save_config(jsonb)'::regprocedure);

  fixed := regexp_replace(
    def,
    '(update\s+jc_private\.services\s+set\s+active\s*=\s*false)\s*;',
    '\1 where true;',
    'i'
  );
  fixed := regexp_replace(
    fixed,
    '(delete\s+from\s+jc_private\.hours)\s*;',
    '\1 where true;',
    'i'
  );

  if fixed = def
     or fixed !~* 'update\s+jc_private\.services\s+set\s+active\s*=\s*false\s+where\s+true'
     or fixed !~* 'delete\s+from\s+jc_private\.hours\s+where\s+true' then
    raise exception 'No se pudo parchear admin_save_config: revisar su definicion actual.';
  end if;

  execute fixed;
end $$;

update jc_private.services
set price = 20000
where name in ('Corte general', 'Corte a domicilio');

notify pgrst, 'reload schema';
