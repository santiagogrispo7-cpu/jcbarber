-- Precio del corte general solicitado el 2026-11-04: $20.000.
-- Las reservas existentes conservan sus importes históricos.
begin;
select jc_private.lock_agenda();

update jc_private.services
set price = 20000
where name = 'Corte general' and modes = array['local'];

commit;

select name as servicio, price as precio
from jc_private.services
where active and name = 'Corte general' and modes = array['local'];
