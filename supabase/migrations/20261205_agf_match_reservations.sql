-- AgroFresh: reserva y liberación transaccional de inventario
-- Ejecutar una sola vez en Supabase SQL Editor.

CREATE OR REPLACE FUNCTION public.agf_manage_match_reservation(
  p_listing_id uuid,
  p_order_id uuid,
  p_quantity_kg numeric DEFAULT NULL,
  p_action text DEFAULT 'reserve'
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_listing public.listings%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_match public.matches%ROWTYPE;
  v_available numeric;
  v_reserved numeric;
  v_new_available numeric;
  v_match_id uuid;
  v_has_match boolean := false;
BEGIN
  IF auth.uid() IS NULL OR auth.role() <> 'authenticated' THEN
    RAISE EXCEPTION 'Debes iniciar sesión para gestionar una reserva';
  END IF;

  IF p_action NOT IN ('reserve', 'cancel') THEN
    RAISE EXCEPTION 'Acción no válida';
  END IF;

  SELECT * INTO v_listing
  FROM public.listings
  WHERE id = p_listing_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'La publicación ya no existe';
  END IF;

  SELECT * INTO v_order
  FROM public.orders
  WHERE id = p_order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'El pedido ya no existe';
  END IF;

  IF NOT (
    public.is_agro_coordinator()
    OR v_listing.producer_id = auth.uid()
    OR v_order.buyer_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'No tienes permiso para gestionar esta reserva';
  END IF;

  IF v_listing.product_id <> v_order.product_id THEN
    RAISE EXCEPTION 'La publicación y el pedido corresponden a productos diferentes';
  END IF;

  SELECT * INTO v_match
  FROM public.matches
  WHERE listing_id = p_listing_id AND order_id = p_order_id
  FOR UPDATE;
  v_has_match := FOUND;

  IF p_action = 'reserve' THEN
    IF v_order.status IN ('cancelled', 'delivered', 'in_transit') THEN
      RAISE EXCEPTION 'El pedido ya no admite nuevas reservas';
    END IF;

    IF v_has_match AND v_match.status = 'accepted' THEN
      RETURN v_match.id;
    END IF;

    IF p_quantity_kg IS NULL OR p_quantity_kg <= 0 THEN
      RAISE EXCEPTION 'La cantidad a reservar debe ser mayor que cero';
    END IF;

    v_available := COALESCE(v_listing.available_kg, v_listing.quantity_kg);

    SELECT COALESCE(SUM(quantity_kg), 0) INTO v_reserved
    FROM public.matches
    WHERE order_id = p_order_id AND status = 'accepted'
      AND NOT (listing_id = p_listing_id);

    IF p_quantity_kg > v_available THEN
      RAISE EXCEPTION 'Solo quedan % kg disponibles en esta publicación', v_available;
    END IF;

    IF p_quantity_kg > v_order.quantity_kg - v_reserved THEN
      RAISE EXCEPTION 'La cantidad supera los kilos que faltan por cubrir del pedido';
    END IF;

    v_new_available := v_available - p_quantity_kg;

    IF v_has_match THEN
      UPDATE public.matches
      SET quantity_kg = p_quantity_kg,
          agreed_price_per_kg = v_listing.price_per_kg,
          status = 'accepted'
      WHERE id = v_match.id
      RETURNING id INTO v_match_id;
    ELSE
      INSERT INTO public.matches
        (listing_id, order_id, quantity_kg, agreed_price_per_kg, status)
      VALUES
        (p_listing_id, p_order_id, p_quantity_kg, v_listing.price_per_kg, 'accepted')
      RETURNING id INTO v_match_id;
    END IF;

    UPDATE public.listings
    SET available_kg = v_new_available,
        status = CASE WHEN v_new_available <= 0 THEN 'reserved' ELSE 'available' END
    WHERE id = p_listing_id;

    SELECT COALESCE(SUM(quantity_kg), 0) INTO v_reserved
    FROM public.matches
    WHERE order_id = p_order_id AND status = 'accepted';

    UPDATE public.orders
    SET status = CASE
      WHEN v_reserved >= quantity_kg THEN 'accepted'
      ELSE 'matched'
    END
    WHERE id = p_order_id;

    RETURN v_match_id;
  END IF;

  -- Cancelación: solo antes de que el transportador recoja el pedido.
  IF NOT v_has_match OR v_match.status <> 'accepted' THEN
    RAISE EXCEPTION 'No existe una reserva activa para liberar';
  END IF;

  IF v_order.status IN ('in_transit', 'delivered', 'cancelled') OR EXISTS (
    SELECT 1 FROM public.deliveries
    WHERE order_id = p_order_id AND status IN ('picked_up', 'delivered')
  ) THEN
    RAISE EXCEPTION 'No se puede liberar una reserva después del despacho';
  END IF;

  UPDATE public.listings
  SET available_kg = LEAST(
        quantity_kg,
        COALESCE(available_kg, 0) + v_match.quantity_kg
      ),
      status = 'available'
  WHERE id = p_listing_id;

  UPDATE public.matches
  SET status = 'cancelled'
  WHERE id = v_match.id;

  SELECT COALESCE(SUM(quantity_kg), 0) INTO v_reserved
  FROM public.matches
  WHERE order_id = p_order_id AND status = 'accepted';

  UPDATE public.orders
  SET status = CASE
    WHEN v_reserved = 0 THEN 'open'
    WHEN v_reserved >= quantity_kg THEN 'accepted'
    ELSE 'matched'
  END
  WHERE id = p_order_id;

  RETURN v_match.id;
END;
$function$;

REVOKE ALL ON FUNCTION public.agf_manage_match_reservation(uuid, uuid, numeric, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.agf_manage_match_reservation(uuid, uuid, numeric, text) TO authenticated;
