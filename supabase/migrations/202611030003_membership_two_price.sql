-- Precio de la membresía de 2 cortes solicitado el 2026-11-03.
begin;
select jc_private.lock_agenda();

update jc_private.site_settings
set memberships = (
  select jsonb_agg(
    case when item->>'id' = 'membresia-2'
      then jsonb_set(item, '{amount}', '32000'::jsonb)
      else item
    end order by position
  )
  from jsonb_array_elements(memberships) with ordinality as entries(item, position)
), updated_at = clock_timestamp()
where singleton
  and memberships @> '[{"id":"membresia-2"}]'::jsonb;

commit;

select item->>'name' as membresia, item->>'amount' as precio
from jc_private.site_settings,
     jsonb_array_elements(memberships) as entries(item)
where singleton and item->>'id' = 'membresia-2';
