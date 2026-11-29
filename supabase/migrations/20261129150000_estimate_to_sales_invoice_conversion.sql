-- Phase 8.3: convert an approved estimate/BOQ into a customer invoice draft.
-- Conversion is atomic and non-posting. One estimate has one converted invoice;
-- later progress claims/staged billings are handled by the construction claims workflow.
ALTER TABLE public.sales_invoices
  ADD CONSTRAINT sales_invoices_estimate_fk
  FOREIGN KEY (company_id, estimate_id)
  REFERENCES public.estimates(company_id, id)
  ON DELETE RESTRICT;

CREATE UNIQUE INDEX sales_invoices_one_per_estimate
  ON public.sales_invoices(company_id, estimate_id)
  WHERE estimate_id IS NOT NULL;

ALTER TABLE public.sales_invoice_items
  ADD COLUMN source_estimate_item_id uuid;

ALTER TABLE public.sales_invoice_items
  ADD CONSTRAINT sales_invoice_items_source_estimate_item_fk
  FOREIGN KEY (company_id, source_estimate_item_id)
  REFERENCES public.estimate_items(company_id, id)
  ON DELETE RESTRICT;

CREATE UNIQUE INDEX sales_invoice_items_source_estimate_item_unique
  ON public.sales_invoice_items(company_id, invoice_id, source_estimate_item_id)
  WHERE source_estimate_item_id IS NOT NULL;

CREATE OR REPLACE FUNCTION private.validate_sales_invoice_item_source()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_estimate_id uuid;
BEGIN
  IF new.source_estimate_item_id IS NULL THEN
    RETURN new;
  END IF;

  SELECT i.estimate_id
    INTO v_estimate_id
  FROM public.sales_invoices i
  WHERE i.company_id = new.company_id
    AND i.id = new.invoice_id;

  IF v_estimate_id IS NULL OR NOT EXISTS (
    SELECT 1
    FROM public.estimate_items ei
    WHERE ei.company_id = new.company_id
      AND ei.estimate_id = v_estimate_id
      AND ei.id = new.source_estimate_item_id
  ) THEN
    RAISE EXCEPTION 'Invoice source BOQ item must belong to the invoice estimate'
      USING errcode = '23514';
  END IF;

  RETURN new;
END;
$$;

REVOKE ALL ON FUNCTION private.validate_sales_invoice_item_source()
  FROM public, anon, authenticated;

CREATE TRIGGER sales_invoice_items_validate_source
BEFORE INSERT OR UPDATE OF company_id, invoice_id, source_estimate_item_id
ON public.sales_invoice_items
FOR EACH ROW
EXECUTE FUNCTION private.validate_sales_invoice_item_source();

CREATE OR REPLACE FUNCTION private.convert_approved_estimate_to_invoice(
  p_company_id uuid,
  p_estimate_id uuid
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_estimate public.estimates%ROWTYPE;
  v_invoice_id uuid;
  v_item_count integer;
  v_subtotal numeric(20,4);
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication is required'
      USING errcode = '28000';
  END IF;

  IF NOT private.has_company_permission(p_company_id, 'sales_invoices.manage') THEN
    RAISE EXCEPTION 'You do not have permission to create customer invoice drafts from estimates'
      USING errcode = '42501';
  END IF;

  -- Serialize every conversion attempt for this estimate. The unique index below
  -- remains the final integrity guard if another write path is introduced later.
  SELECT *
    INTO v_estimate
  FROM public.estimates e
  WHERE e.company_id = p_company_id
    AND e.id = p_estimate_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Approved estimate not found for this company'
      USING errcode = 'P0002';
  END IF;

  SELECT i.id
    INTO v_invoice_id
  FROM public.sales_invoices i
  WHERE i.company_id = p_company_id
    AND i.estimate_id = p_estimate_id;

  IF FOUND THEN
    RETURN v_invoice_id;
  END IF;

  IF v_estimate.status <> 'approved' THEN
    RAISE EXCEPTION 'Only approved estimates can be converted to an invoice'
      USING errcode = '22023';
  END IF;

  SELECT count(*)::integer, coalesce(sum(ei.line_total), 0)::numeric(20,4)
    INTO v_item_count, v_subtotal
  FROM public.estimate_items ei
  WHERE ei.company_id = p_company_id
    AND ei.estimate_id = p_estimate_id;

  IF v_item_count = 0 OR v_subtotal <= 0 THEN
    RAISE EXCEPTION 'Approved estimate must contain at least one priced BOQ item'
      USING errcode = '23514';
  END IF;

  IF v_estimate.discount_amount > v_subtotal THEN
    RAISE EXCEPTION 'Estimate discount cannot exceed the BOQ subtotal'
      USING errcode = '23514';
  END IF;

  INSERT INTO public.sales_invoices (
    company_id,
    customer_party_id,
    project_id,
    project_contract_id,
    estimate_id,
    title,
    invoice_date,
    currency_code,
    discount_amount,
    tax_amount,
    notes,
    created_by
  )
  VALUES (
    v_estimate.company_id,
    v_estimate.customer_party_id,
    v_estimate.project_id,
    v_estimate.project_contract_id,
    v_estimate.id,
    v_estimate.title,
    current_date,
    v_estimate.currency_code,
    v_estimate.discount_amount,
    v_estimate.tax_amount,
    v_estimate.scope_notes,
    auth.uid()
  )
  RETURNING id INTO v_invoice_id;

  INSERT INTO public.sales_invoice_items (
    company_id,
    invoice_id,
    line_number,
    description,
    unit,
    quantity,
    unit_rate,
    source_estimate_item_id
  )
  SELECT
    ei.company_id,
    v_invoice_id,
    row_number() OVER (ORDER BY ei.sort_order, ei.item_number, ei.id)::integer,
    ei.description,
    ei.unit,
    ei.quantity,
    ei.unit_rate,
    ei.id
  FROM public.estimate_items ei
  WHERE ei.company_id = p_company_id
    AND ei.estimate_id = p_estimate_id
  ORDER BY ei.sort_order, ei.item_number, ei.id;

  RETURN v_invoice_id;
END;
$$;

REVOKE ALL ON FUNCTION private.convert_approved_estimate_to_invoice(uuid, uuid)
  FROM public, anon;
GRANT EXECUTE ON FUNCTION private.convert_approved_estimate_to_invoice(uuid, uuid)
  TO authenticated;

CREATE OR REPLACE FUNCTION public.convert_approved_estimate_to_invoice(
  p_company_id uuid,
  p_estimate_id uuid
)
RETURNS uuid
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT private.convert_approved_estimate_to_invoice(p_company_id, p_estimate_id);
$$;

REVOKE ALL ON FUNCTION public.convert_approved_estimate_to_invoice(uuid, uuid)
  FROM public, anon;
GRANT EXECUTE ON FUNCTION public.convert_approved_estimate_to_invoice(uuid, uuid)
  TO authenticated;

COMMENT ON FUNCTION public.convert_approved_estimate_to_invoice(uuid, uuid) IS
  'Atomically converts an approved estimate and its BOQ into one company-scoped, non-posting customer invoice draft. Repeated or concurrent calls return the same invoice.';
COMMENT ON COLUMN public.sales_invoice_items.source_estimate_item_id IS
  'Optional source BOQ item copied during approved-estimate conversion; retained for traceability.';
