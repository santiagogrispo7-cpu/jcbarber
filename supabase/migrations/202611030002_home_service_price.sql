-- Precio base de domicilio solicitado el 2026-11-03.
-- Las reservas existentes conservan sus importes históricos.
begin;
select jc_private.lock_agenda();

update jc_private.services
set price = 20000
where name = 'Corte a domicilio' and modes = array['home'];

commit;
