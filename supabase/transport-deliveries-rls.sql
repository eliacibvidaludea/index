-- AgroFresh: permisos mínimos para que un transportador actualice sus entregas.
-- Ejecutar en Supabase SQL Editor después de desplegar la integración de transporte.
-- Coordinadores conservan los permisos ALL existentes.

drop policy if exists "Transportador actualiza estado de sus entregas" on public.deliveries;
create policy "Transportador actualiza estado de sus entregas"
on public.deliveries
for update
to authenticated
using (
  exists (
    select 1
    from public.transporters t
    where t.id = deliveries.transporter_id
      and t.profile_id = auth.uid()
  )
)
with check (
  exists (
    select 1
    from public.transporters t
    where t.id = deliveries.transporter_id
      and t.profile_id = auth.uid()
  )
);

create or replace function public.agf_guard_transporter_delivery_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.role() = 'authenticated' and not public.is_agro_coordinator() then
    if not exists (
      select 1 from public.transporters t
      where t.id = old.transporter_id
        and t.profile_id = auth.uid()
    ) then
      raise exception 'No autorizado para modificar esta entrega';
    end if;

    if (to_jsonb(new) - 'status' - 'delivered_at')
       is distinct from
       (to_jsonb(old) - 'status' - 'delivered_at') then
      raise exception 'Solo puedes actualizar el estado de tu entrega';
    end if;

    if not (
      (old.status = 'assigned' and new.status = 'picked_up' and new.delivered_at is not distinct from old.delivered_at)
      or
      (old.status = 'picked_up' and new.status = 'delivered' and new.delivered_at is not null)
    ) then
      raise exception 'Transicion de estado no permitida';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists agf_guard_transporter_delivery_update on public.deliveries;
create trigger agf_guard_transporter_delivery_update
before update on public.deliveries
for each row
execute function public.agf_guard_transporter_delivery_update();
