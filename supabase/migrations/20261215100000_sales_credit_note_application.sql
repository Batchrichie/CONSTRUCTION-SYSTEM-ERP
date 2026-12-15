-- Phase 8.6 Step 3: apply issued customer credit notes to invoice balances.
-- This is a subledger application only. Credit-note issue already posts the
-- accounting reduction; application must never create a second journal entry.

CREATE TABLE public.sales_credit_note_allocations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  credit_note_id uuid NOT NULL,
  invoice_id uuid NOT NULL,
  amount numeric(20,4) NOT NULL CHECK (amount > 0 AND amount = round(amount,4)),
  idempotency_key text NOT NULL CHECK (length(btrim(idempotency_key)) BETWEEN 8 AND 120),
  request_hash text NOT NULL CHECK (length(request_hash)=32),
  allocated_by uuid NOT NULL REFERENCES auth.users(id) ON DELETE RESTRICT,
  allocated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(company_id,id),
  UNIQUE(company_id,idempotency_key),
  FOREIGN KEY(company_id,credit_note_id)
    REFERENCES public.sales_credit_notes(company_id,id) ON DELETE RESTRICT,
  FOREIGN KEY(company_id,invoice_id)
    REFERENCES public.sales_invoices(company_id,id) ON DELETE RESTRICT
);

CREATE INDEX sales_credit_note_allocations_credit_note_idx
  ON public.sales_credit_note_allocations(company_id,credit_note_id);
CREATE INDEX sales_credit_note_allocations_invoice_idx
  ON public.sales_credit_note_allocations(company_id,invoice_id);

ALTER TABLE public.sales_credit_note_allocations ENABLE ROW LEVEL SECURITY;

INSERT INTO public.permissions(code,module,description) VALUES
  ('sales_credit_notes.apply','sales_credit_notes','Apply issued customer credit notes to their original invoices')
ON CONFLICT(code) DO NOTHING;

INSERT INTO public.role_permissions(role_id,permission_id)
SELECT r.id,p.id
FROM public.roles r
JOIN public.permissions p ON p.code='sales_credit_notes.apply'
WHERE r.code='accountant'
ON CONFLICT DO NOTHING;

CREATE POLICY sales_credit_note_allocations_read ON public.sales_credit_note_allocations
FOR SELECT TO authenticated
USING (
  (SELECT private.has_company_permission(company_id,'sales_credit_notes.read'))
  AND (SELECT private.has_company_permission(company_id,'sales_invoices.read'))
);

REVOKE ALL ON public.sales_credit_note_allocations FROM anon,authenticated;
GRANT SELECT ON public.sales_credit_note_allocations TO authenticated;

CREATE OR REPLACE FUNCTION private.guard_sales_credit_note_allocation_immutable()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Customer credit-note allocations are immutable'
    USING errcode='42501';
END;
$$;

REVOKE ALL ON FUNCTION private.guard_sales_credit_note_allocation_immutable()
  FROM public,anon,authenticated;

CREATE TRIGGER sales_credit_note_allocations_immutable
BEFORE UPDATE OR DELETE ON public.sales_credit_note_allocations
FOR EACH ROW EXECUTE FUNCTION private.guard_sales_credit_note_allocation_immutable();

CREATE OR REPLACE FUNCTION private.allocate_sales_credit_note(
  p_company_id uuid,
  p_credit_note_id uuid,
  p_amount numeric,
  p_idempotency_key text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_credit_note public.sales_credit_notes%ROWTYPE;
  v_invoice public.sales_invoices%ROWTYPE;
  v_existing public.sales_credit_note_allocations%ROWTYPE;
  v_credit_total numeric(20,4);
  v_credit_allocated numeric(20,4);
  v_invoice_total numeric(20,4);
  v_receipt_allocated numeric(20,4);
  v_invoice_credit_allocated numeric(20,4);
  v_request_hash text;
  v_allocation_id uuid;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication is required' USING errcode='28000';
  END IF;
  IF NOT private.has_company_permission(p_company_id,'sales_credit_notes.apply')
     OR NOT private.has_company_permission(p_company_id,'accounting.post') THEN
    RAISE EXCEPTION 'You do not have permission to apply customer credit notes for this company'
      USING errcode='42501';
  END IF;
  IF p_amount IS NULL OR p_amount<=0 OR p_amount<>round(p_amount,4) THEN
    RAISE EXCEPTION 'Credit-note application amount must be positive and contain no more than four decimal places'
      USING errcode='22023';
  END IF;
  IF p_idempotency_key IS NULL OR length(btrim(p_idempotency_key))<8
     OR length(btrim(p_idempotency_key))>120 THEN
    RAISE EXCEPTION 'A unique application request key between 8 and 120 characters is required'
      USING errcode='22023';
  END IF;

  PERFORM pg_advisory_xact_lock(
    hashtextextended(p_company_id::text||':'||btrim(p_idempotency_key),0)
  );

  -- The credit note is tied to its original invoice; lock the invoice before
  -- reading either balance so receipt and credit-note allocations serialize.
  SELECT i.* INTO v_invoice
  FROM public.sales_invoices i
  JOIN public.sales_credit_notes cn
    ON cn.company_id=i.company_id AND cn.invoice_id=i.id
  WHERE cn.company_id=p_company_id AND cn.id=p_credit_note_id
  FOR UPDATE OF i;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Customer credit note not found for this company' USING errcode='P0002';
  END IF;

  SELECT * INTO v_credit_note
  FROM public.sales_credit_notes cn
  WHERE cn.company_id=p_company_id AND cn.id=p_credit_note_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Customer credit note not found for this company' USING errcode='P0002';
  END IF;

  v_request_hash := md5(jsonb_build_object(
    'company_id',p_company_id,'credit_note_id',p_credit_note_id,'amount',p_amount
  )::text);

  SELECT * INTO v_existing
  FROM public.sales_credit_note_allocations a
  WHERE a.company_id=p_company_id AND a.idempotency_key=btrim(p_idempotency_key);
  IF FOUND THEN
    IF v_existing.request_hash IS DISTINCT FROM v_request_hash THEN
      RAISE EXCEPTION 'Credit-note application key was already used with a different payload'
        USING errcode='23505';
    END IF;
    RETURN v_existing.id;
  END IF;

  IF v_credit_note.status<>'issued' THEN
    RAISE EXCEPTION 'Only issued customer credit notes can be applied' USING errcode='22023';
  END IF;
  IF v_invoice.status<>'issued' THEN
    RAISE EXCEPTION 'The original customer invoice must remain issued to receive a credit-note application'
      USING errcode='22023';
  END IF;
  IF v_credit_note.customer_party_id IS DISTINCT FROM v_invoice.customer_party_id
     OR v_credit_note.currency_code IS DISTINCT FROM v_invoice.currency_code THEN
    RAISE EXCEPTION 'Credit note and original invoice customer and currency must match'
      USING errcode='23514';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.journal_entries j
    WHERE j.company_id=p_company_id
      AND j.id=v_credit_note.issued_journal_entry_id
      AND j.status='posted'
  ) THEN
    RAISE EXCEPTION 'Issued credit note must have a posted issue journal before application'
      USING errcode='23514';
  END IF;

  SELECT (coalesce(sum(li.line_total),0)-v_credit_note.discount_amount+v_credit_note.tax_amount)::numeric(20,4)
  INTO v_credit_total
  FROM public.sales_credit_note_items li
  WHERE li.company_id=p_company_id AND li.credit_note_id=p_credit_note_id;
  IF v_credit_total<=0 THEN
    RAISE EXCEPTION 'Issued credit note has no positive total to apply' USING errcode='23514';
  END IF;

  SELECT coalesce(sum(a.amount),0)::numeric(20,4)
  INTO v_credit_allocated
  FROM public.sales_credit_note_allocations a
  WHERE a.company_id=p_company_id AND a.credit_note_id=p_credit_note_id;
  IF p_amount > v_credit_total-v_credit_allocated THEN
    RAISE EXCEPTION 'Application exceeds the credit note unapplied balance'
      USING errcode='23514';
  END IF;

  SELECT (coalesce(sum(li.line_total),0)-v_invoice.discount_amount+v_invoice.tax_amount)::numeric(20,4)
  INTO v_invoice_total
  FROM public.sales_invoice_items li
  WHERE li.company_id=p_company_id AND li.invoice_id=v_invoice.id;

  SELECT coalesce(sum(a.amount),0)::numeric(20,4)
  INTO v_receipt_allocated
  FROM public.sales_receipt_allocations a
  WHERE a.company_id=p_company_id AND a.invoice_id=v_invoice.id;

  SELECT coalesce(sum(a.amount),0)::numeric(20,4)
  INTO v_invoice_credit_allocated
  FROM public.sales_credit_note_allocations a
  WHERE a.company_id=p_company_id AND a.invoice_id=v_invoice.id;

  IF p_amount > v_invoice_total-v_receipt_allocated-v_invoice_credit_allocated THEN
    RAISE EXCEPTION 'Application exceeds the original invoice outstanding balance'
      USING errcode='23514';
  END IF;

  INSERT INTO public.sales_credit_note_allocations(
    company_id,credit_note_id,invoice_id,amount,idempotency_key,request_hash,allocated_by
  ) VALUES (
    p_company_id,p_credit_note_id,v_invoice.id,p_amount,btrim(p_idempotency_key),
    v_request_hash,v_user_id
  ) RETURNING id INTO v_allocation_id;

  INSERT INTO public.audit_logs(
    company_id,actor_user_id,action,entity_table,entity_id,old_values,new_values
  ) VALUES (
    p_company_id,v_user_id,'sales_credit_note.applied',
    'sales_credit_note_allocations',v_allocation_id::text,
    jsonb_build_object('credit_note_id',p_credit_note_id,'invoice_id',v_invoice.id),
    jsonb_build_object('credit_note_id',p_credit_note_id,'invoice_id',v_invoice.id,
      'amount',p_amount,'currency',v_credit_note.currency_code,
      'credit_note_unapplied_after',v_credit_total-v_credit_allocated-p_amount,
      'invoice_outstanding_after',v_invoice_total-v_receipt_allocated-v_invoice_credit_allocated-p_amount)
  );

  RETURN v_allocation_id;
END;
$$;

REVOKE ALL ON FUNCTION private.allocate_sales_credit_note(uuid,uuid,numeric,text)
  FROM public,anon,authenticated;
GRANT EXECUTE ON FUNCTION private.allocate_sales_credit_note(uuid,uuid,numeric,text)
  TO authenticated;

CREATE OR REPLACE FUNCTION public.allocate_sales_credit_note(
  p_company_id uuid,
  p_credit_note_id uuid,
  p_amount numeric,
  p_idempotency_key text
)
RETURNS uuid
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT private.allocate_sales_credit_note(
    p_company_id,p_credit_note_id,p_amount,p_idempotency_key
  );
$$;

REVOKE ALL ON FUNCTION public.allocate_sales_credit_note(uuid,uuid,numeric,text)
  FROM public,anon;
GRANT EXECUTE ON FUNCTION public.allocate_sales_credit_note(uuid,uuid,numeric,text)
  TO authenticated;

CREATE OR REPLACE VIEW public.sales_invoice_balances
WITH (security_invoker=true)
AS
SELECT
  i.company_id,i.id AS invoice_id,i.invoice_number,i.customer_party_id,
  i.invoice_date,i.due_date,i.currency_code,i.status,
  (coalesce(t.subtotal,0)-i.discount_amount+i.tax_amount)::numeric(20,4) AS invoice_total,
  coalesce(ra.allocated_amount,0)::numeric(20,4) AS allocated_amount,
  ((coalesce(t.subtotal,0)-i.discount_amount+i.tax_amount)
    -coalesce(ra.allocated_amount,0)-coalesce(ca.applied_credit_amount,0))::numeric(20,4)
    AS outstanding_amount,
  coalesce(ca.applied_credit_amount,0)::numeric(20,4) AS applied_credit_amount
FROM public.sales_invoices i
LEFT JOIN (
  SELECT li.company_id,li.invoice_id,sum(li.line_total)::numeric(20,4) AS subtotal
  FROM public.sales_invoice_items li GROUP BY li.company_id,li.invoice_id
) t ON t.company_id=i.company_id AND t.invoice_id=i.id
LEFT JOIN (
  SELECT a.company_id,a.invoice_id,sum(a.amount)::numeric(20,4) AS allocated_amount
  FROM public.sales_receipt_allocations a GROUP BY a.company_id,a.invoice_id
) ra ON ra.company_id=i.company_id AND ra.invoice_id=i.id
LEFT JOIN (
  SELECT a.company_id,a.invoice_id,sum(a.amount)::numeric(20,4) AS applied_credit_amount
  FROM public.sales_credit_note_allocations a GROUP BY a.company_id,a.invoice_id
) ca ON ca.company_id=i.company_id AND ca.invoice_id=i.id;

CREATE VIEW public.sales_credit_note_balances
WITH (security_invoker=true)
AS
SELECT
  t.company_id,t.credit_note_id,t.credit_note_number,t.invoice_id,
  t.customer_party_id,t.credit_note_date,t.currency_code,t.status,
  t.total_amount,
  coalesce(a.applied_amount,0)::numeric(20,4) AS applied_amount,
  (t.total_amount-coalesce(a.applied_amount,0))::numeric(20,4) AS unapplied_amount
FROM public.sales_credit_note_totals t
LEFT JOIN (
  SELECT company_id,credit_note_id,sum(amount)::numeric(20,4) AS applied_amount
  FROM public.sales_credit_note_allocations
  GROUP BY company_id,credit_note_id
) a ON a.company_id=t.company_id AND a.credit_note_id=t.credit_note_id;

-- Net customer receivable includes unapplied receipts and unapplied issued
-- credit notes as customer credits. This makes subledger totals reconcile to
-- the AR control balance even when cash/credit is not yet matched to an invoice.
CREATE VIEW public.sales_customer_receivable_balances
WITH (security_invoker=true)
AS
WITH invoice_totals AS (
  SELECT company_id,customer_party_id,currency_code,
    sum(outstanding_amount)::numeric(20,4) AS invoice_outstanding
  FROM public.sales_invoice_balances
  WHERE status='issued'
  GROUP BY company_id,customer_party_id,currency_code
), receipt_credits AS (
  SELECT company_id,customer_party_id,currency_code,
    sum(unallocated_amount)::numeric(20,4) AS unapplied_receipts
  FROM public.sales_receipt_balances
  WHERE status='posted'
  GROUP BY company_id,customer_party_id,currency_code
), note_credits AS (
  SELECT company_id,customer_party_id,currency_code,
    sum(unapplied_amount)::numeric(20,4) AS unapplied_credit_notes
  FROM public.sales_credit_note_balances
  WHERE status='issued'
  GROUP BY company_id,customer_party_id,currency_code
), keys AS (
  SELECT company_id,customer_party_id,currency_code FROM invoice_totals
  UNION SELECT company_id,customer_party_id,currency_code FROM receipt_credits
  UNION SELECT company_id,customer_party_id,currency_code FROM note_credits
)
SELECT k.company_id,k.customer_party_id,k.currency_code,
  coalesce(i.invoice_outstanding,0)::numeric(20,4) AS invoice_outstanding,
  coalesce(r.unapplied_receipts,0)::numeric(20,4) AS unapplied_receipts,
  coalesce(n.unapplied_credit_notes,0)::numeric(20,4) AS unapplied_credit_notes,
  (coalesce(i.invoice_outstanding,0)-coalesce(r.unapplied_receipts,0)
    -coalesce(n.unapplied_credit_notes,0))::numeric(20,4) AS net_receivable
FROM keys k
LEFT JOIN invoice_totals i USING(company_id,customer_party_id,currency_code)
LEFT JOIN receipt_credits r USING(company_id,customer_party_id,currency_code)
LEFT JOIN note_credits n USING(company_id,customer_party_id,currency_code);

REVOKE ALL ON public.sales_invoice_balances,public.sales_credit_note_balances,
  public.sales_customer_receivable_balances FROM anon,authenticated;
GRANT SELECT ON public.sales_invoice_balances,public.sales_credit_note_balances,
  public.sales_customer_receivable_balances TO authenticated;

COMMENT ON TABLE public.sales_credit_note_allocations IS
  'Immutable subledger applications of issued customer credit notes to their original invoices. Application creates no journal entry.';
COMMENT ON FUNCTION public.allocate_sales_credit_note(uuid,uuid,numeric,text) IS
  'Applies part of an issued credit note to its original invoice. The issue journal is not repeated; row locks, balances and idempotency prevent duplicate or excessive application.';
