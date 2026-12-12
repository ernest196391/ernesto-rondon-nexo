-- 12-dic-2026 (Zaymi, cierre de turno): «debería haber» siempre trae USD y CUP (con 0 si no hubo nada), para que la
-- pantalla de cierre tenga siempre dónde contar. Antes un turno abierto sin fondo y sin cobros en efectivo devolvía []
-- y la app pedía «Falta el conteo de USD» sin dejar casilla. Rollback: store_shift_expected.BACKUP.sql
CREATE OR REPLACE FUNCTION nexo_business.store_shift_expected(p_business text, p_session text, p_web jsonb DEFAULT '[]'::jsonb, p_closed_orders jsonb DEFAULT '[]'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v JSONB;
BEGIN
  WITH members AS (SELECT DISTINCT shift_id FROM nexo_business.store_shifts WHERE business_id = p_business AND store_shift_id = p_session),
  floats AS (
    SELECT upper(f->>'currency') AS currency, sum((f->>'amount_minor')::BIGINT) AS m
      FROM nexo_business.store_shifts s, jsonb_array_elements(s.floats) f
     WHERE s.business_id = p_business AND s.store_shift_id = p_session AND s.role IN ('opener', 'legacy') AND NOT s.merged
     GROUP BY 1),
  ev AS (
    SELECT e.operation_type AS op, e.envelope->'payload' AS p FROM nexo_business.sync_events e
     WHERE e.business_id = p_business AND e.envelope->'payload'->>'shift_id' IN (SELECT shift_id FROM members)
       AND e.operation_type IN ('sale.completed', 'sale.returned', 'cash_movement.recorded')),
  sales AS (
    SELECT upper(pe->>'currency') AS currency, sum((pe->>'amount_minor')::BIGINT) AS m
      FROM ev, jsonb_array_elements(coalesce(ev.p->'payments', '[]'::jsonb)) pe
     WHERE ev.op = 'sale.completed' AND (pe->>'rail' = 'cash' OR (pe->>'rail' IS NULL AND pe->>'method' = 'cash'))
     GROUP BY 1),
  mv_rows AS (
    SELECT upper(p->>'currency') AS currency, p->>'direction' AS dir, coalesce(p->>'category', '') AS cat,
           coalesce(p->>'source_type', '') AS st, p->>'source_id' AS sid, (p->>'amount_minor')::BIGINT AS amt
      FROM ev WHERE op = 'cash_movement.recorded'),
  moves AS (
    SELECT currency,
           sum(CASE WHEN dir = 'in' AND st NOT IN ('web_order', 'web_order_change') THEN amt ELSE 0 END) AS m_in,
           sum(CASE WHEN dir = 'in' AND st = 'web_order' THEN amt ELSE 0 END) AS m_web,
           sum(CASE WHEN dir = 'out' AND st <> 'web_order_change' THEN amt ELSE 0 END) AS m_out,
           sum(CASE WHEN dir = 'out' AND st = 'web_order_change' THEN amt ELSE 0 END) AS v_out,
           sum(CASE WHEN dir = 'in' AND st = 'web_order_change' THEN amt ELSE 0 END) AS v_back
      FROM mv_rows GROUP BY 1),
  charged AS (
    SELECT sid FROM mv_rows WHERE st = 'web_order' AND dir = 'in'
    UNION SELECT x #>> '{}' FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_closed_orders) = 'array' THEN p_closed_orders ELSE '[]'::jsonb END) x),
  -- Vuelto aún en la calle de pedidos ya cobrados: vuelve solo al fondo.
  v_auto AS (
    SELECT currency, sum(greatest(left_minor, 0)) AS m FROM (
      SELECT currency, sid, sum(CASE WHEN dir = 'out' THEN amt ELSE -amt END) AS left_minor
        FROM mv_rows WHERE st = 'web_order_change' AND sid IN (SELECT sid FROM charged) GROUP BY 1, 2) t GROUP BY 1),
  refunds AS (
    SELECT upper(coalesce(p->>'currency', 'USD')) AS currency, sum((p->>'refund_minor')::BIGINT) AS m
      FROM ev WHERE op = 'sale.returned' AND p->>'refund_rail' = 'cash' GROUP BY 1),
  web AS (
    SELECT upper(w->>'currency') AS currency, sum((w->>'amountMinor')::BIGINT) AS m
      FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_web) = 'array' THEN p_web ELSE '[]'::jsonb END) w GROUP BY 1),
  cur AS (SELECT currency FROM floats UNION SELECT currency FROM sales UNION SELECT currency FROM moves
          UNION SELECT currency FROM refunds UNION SELECT currency FROM web
          UNION SELECT 'USD' UNION SELECT 'CUP')
  SELECT coalesce(jsonb_agg(jsonb_build_object(
      'currency', c.currency,
      'openingFloatMinor', coalesce(f.m, 0), 'salesCashMinor', coalesce(s.m, 0),
      'webInCajaMinor', coalesce(mv.m_web, 0), 'webInVentasMinor', coalesce(w.m, 0),
      'otherInMinor', coalesce(mv.m_in, 0), 'outMinor', coalesce(mv.m_out, 0) + coalesce(r.m, 0),
      'vueltoOutMinor', coalesce(mv.v_out, 0), 'vueltoBackMinor', coalesce(mv.v_back, 0) + coalesce(va.m, 0),
      'expectedMinor', coalesce(f.m, 0) + coalesce(s.m, 0) + coalesce(mv.m_web, 0) + coalesce(w.m, 0) + coalesce(mv.m_in, 0)
                       - coalesce(mv.m_out, 0) - coalesce(r.m, 0)
                       - coalesce(mv.v_out, 0) + coalesce(mv.v_back, 0) + coalesce(va.m, 0)) ORDER BY c.currency), '[]'::jsonb)
    INTO v
    FROM cur c LEFT JOIN floats f USING (currency) LEFT JOIN sales s USING (currency) LEFT JOIN moves mv USING (currency)
    LEFT JOIN refunds r USING (currency) LEFT JOIN web w USING (currency) LEFT JOIN v_auto va USING (currency);
  RETURN v;
END;
$function$
;
