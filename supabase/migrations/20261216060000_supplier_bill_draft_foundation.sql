-- Phase 9.1: supplier bill draft database foundation.
-- Bill capture is non-posting. Approval, AP recognition and GL posting are later steps.

CREATE TABLE public.supplier_bills (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  bill_number text NOT NULL CHECK (length(btrim(bill_number)) BETWEEN 1 AND 40),
  supplier_party_id uuid NOT NULL,
  supplier_invoice_reference text CHECK (
    supplier_invoice_reference IS NULL
    OR length(btrim(supplier_invoice_reference)) BETWEEN 1 AND 120
  ),
  bill_date date NOT NULL DEFAULT current_date,
  due_date date,
  currency_code char(3) NOT NULL DEFAULT 'GHS'
    CHECK (currency_code ~ '^[A-Z]{3}$'),
  exchange_rate numeric(20,10) NOT NULL DEFAULT 1
    CHECK (exchange_rate > 0 AND exchange_rate = round(exchange_rate,10)),
  discount_amount numeric(20,4) NOT NULL DEFAULT 0
    CHECK (discount_amount >= 0 AND discount_amount = round(discount_amount,4)),
  tax_amount numeric(20,4) NOT NULL DEFAULT 0
    CHECK (tax_amount >= 0 AND tax_amount = round(tax_amount,4)),
  status text NOT NULL DEFAULT 'draft'
    CHECK (status IN ('draft','approved','posted','cancelled')),
  notes text CHECK (notes IS NULL OR length(notes) <= 1000),
  created_by uuid NOT NULL DEFAULT auth.uid()
    REFERENCES auth.users(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (company_id,id),
  UNIQUE (company_id,bill_number),
  FOREIGN KEY (company_id,supplier_party_id)
    REFERENCES public.business_parties(company_id,id) ON DELETE RESTRICT,
  CHECK (due_date IS NULL OR due_date >= bill_date),
  CHECK (discount_amount <= 9999999999999999.9999),
  CHECK (tax_amount <= 9999999999999999.9999)
);

CREATE UNIQUE INDEX supplier_bills_supplier_reference_idx
  ON public.supplier_bills(company_id,supplier_party_id,lower(btrim(supplier_invoice_reference)))
  WHERE supplier_invoice_reference IS NOT NULL;

CREATE INDEX supplier_bills_company_supplier_date_idx
  ON public.supplier_bills(company_id,supplier_party_id,bill_date DESC);
CREATE INDEX supplier_bills_company_status_due_idx
  ON public.supplier_bills(company_id,status,due_date);

CREATE TABLE public.supplier_bill_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  bill_id uuid NOT NULL,
  line_number integer NOT NULL CHECK (line_number > 0),
  description text NOT NULL CHECK (length(btrim(description)) BETWEEN 1 AND 500),
  unit text NOT NULL DEFAULT 'item' CHECK (length(btrim(unit)) BETWEEN 1 AND 30),
  quantity numeric NOT NULL
    CHECK (quantity > 0 AND quantity = round(quantity,4) AND quantity <= 9999999999999999.9999),
  unit_rate numeric NOT NULL
    CHECK (unit_rate >= 0 AND unit_rate = round(unit_rate,4) AND unit_rate <= 9999999999999999.9999),
  line_total numeric(20,4)
    GENERATED ALWAYS AS (round(quantity * unit_rate,4)) STORED,
  account_id uuid NOT NULL,
  project_id uuid,
  cost_code_id uuid,
  cost_centre_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (company_id,id),
  UNIQUE (company_id,bill_id,line_number),
  FOREIGN KEY (company_id,bill_id)
    REFERENCES public.supplier_bills(company_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (company_id,account_id)
    REFERENCES public.chart_of_accounts(company_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (company_id,project_id)
    REFERENCES public.projects(company_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (company_id,cost_code_id)
    REFERENCES public.cost_codes(company_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (company_id,cost_centre_id)
    REFERENCES public.cost_centres(company_id,id) ON DELETE RESTRICT,
  CHECK (project_id IS NULL OR cost_centre_id IS NULL)
);

CREATE INDEX supplier_bill_items_company_bill_idx
  ON public.supplier_bill_items(company_id,bill_id,line_number);
CREATE INDEX supplier_bill_items_company_account_idx
  ON public.supplier_bill_items(company_id,account_id);
CREATE INDEX supplier_bill_items_company_project_idx
  ON public.supplier_bill_items(company_id,project_id,cost_code_id)
  WHERE project_id IS NOT NULL;

CREATE TABLE public.supplier_bill_status_history (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  bill_id uuid NOT NULL,
  from_status text CHECK (from_status IS NULL OR from_status IN ('draft','approved','posted','cancelled')),
  to_status text NOT NULL CHECK (to_status IN ('draft','approved','posted','cancelled')),
  note text,
  changed_by uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
  changed_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (company_id,bill_id)
    REFERENCES public.supplier_bills(company_id,id) ON DELETE RESTRICT
);

CREATE INDEX supplier_bill_status_history_bill_idx
  ON public.supplier_bill_status_history(company_id,bill_id,changed_at DESC);

-- Reuse the existing atomic, company-scoped reference generator.
CREATE TRIGGER supplier_bills_assign_reference
BEFORE INSERT ON public.supplier_bills
FOR EACH ROW EXECUTE FUNCTION private.assign_company_reference('bill_number','BILL');

CREATE TRIGGER supplier_bills_touch_updated_at
BEFORE UPDATE ON public.supplier_bills
FOR EACH ROW EXECUTE FUNCTION private.touch_commercial_updated_at();

CREATE OR REPLACE FUNCTION private.validate_supplier_bill_links()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM public.business_parties p
    WHERE p.company_id = NEW.company_id
      AND p.id = NEW.supplier_party_id
      AND p.is_supplier
      AND p.status = 'active'
  ) THEN
    RAISE EXCEPTION 'Bill supplier must be an active supplier in this company'
      USING errcode = '23514';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.validate_supplier_bill_links()
  FROM PUBLIC,anon,authenticated;

CREATE TRIGGER supplier_bills_validate_supplier
BEFORE INSERT OR UPDATE OF company_id,supplier_party_id
ON public.supplier_bills
FOR EACH ROW EXECUTE FUNCTION private.validate_supplier_bill_links();

CREATE OR REPLACE FUNCTION private.guard_supplier_bill_item_write()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_company_id uuid;
  v_bill_id uuid;
BEGIN
  v_company_id := CASE WHEN TG_OP = 'DELETE' THEN OLD.company_id ELSE NEW.company_id END;
  v_bill_id := CASE WHEN TG_OP = 'DELETE' THEN OLD.bill_id ELSE NEW.bill_id END;

  IF NOT EXISTS (
    SELECT 1
    FROM public.supplier_bills b
    WHERE b.company_id = v_company_id
      AND b.id = v_bill_id
      AND b.status = 'draft'
  ) THEN
    RAISE EXCEPTION 'Bill lines can only be changed while the supplier bill is a draft'
      USING errcode = '23514';
  END IF;

  IF TG_OP <> 'DELETE' THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.chart_of_accounts a
      WHERE a.company_id = NEW.company_id
        AND a.id = NEW.account_id
        AND a.is_active
        AND a.is_postable
        AND NOT a.is_control_account
        AND a.account_type IN ('expense','asset')
    ) THEN
      RAISE EXCEPTION 'Bill line account must be an active postable expense or non-control asset account'
        USING errcode = '23514';
    END IF;

    IF NEW.project_id IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.projects p
      WHERE p.company_id = NEW.company_id
        AND p.id = NEW.project_id
        AND p.status <> 'cancelled'
    ) THEN
      RAISE EXCEPTION 'Bill project must be valid and not cancelled'
        USING errcode = '23514';
    END IF;

    IF NEW.cost_code_id IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.cost_codes c
      WHERE c.company_id = NEW.company_id
        AND c.id = NEW.cost_code_id
        AND c.is_active
    ) THEN
      RAISE EXCEPTION 'Bill cost code must be active in this company'
        USING errcode = '23514';
    END IF;

    IF NEW.cost_centre_id IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.cost_centres c
      WHERE c.company_id = NEW.company_id
        AND c.id = NEW.cost_centre_id
        AND c.is_active
    ) THEN
      RAISE EXCEPTION 'Bill cost centre must be active in this company'
        USING errcode = '23514';
    END IF;
  END IF;

  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.guard_supplier_bill_item_write()
  FROM PUBLIC,anon,authenticated;

CREATE TRIGGER supplier_bill_items_draft_only
BEFORE INSERT OR UPDATE OR DELETE ON public.supplier_bill_items
FOR EACH ROW EXECUTE FUNCTION private.guard_supplier_bill_item_write();

CREATE OR REPLACE FUNCTION private.record_supplier_bill_status()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    INSERT INTO public.supplier_bill_status_history(
      company_id,bill_id,from_status,to_status,changed_by
    ) VALUES (NEW.company_id,NEW.id,NULL,NEW.status,auth.uid());
  ELSIF NEW.status IS DISTINCT FROM OLD.status THEN
    INSERT INTO public.supplier_bill_status_history(
      company_id,bill_id,from_status,to_status,changed_by
    ) VALUES (NEW.company_id,NEW.id,OLD.status,NEW.status,auth.uid());
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.record_supplier_bill_status()
  FROM PUBLIC,anon,authenticated;

CREATE TRIGGER supplier_bills_record_status
AFTER INSERT OR UPDATE OF status ON public.supplier_bills
FOR EACH ROW EXECUTE FUNCTION private.record_supplier_bill_status();

CREATE VIEW public.supplier_bill_totals
WITH (security_invoker = true)
AS
SELECT
  b.company_id,
  b.id AS bill_id,
  b.bill_number,
  b.supplier_party_id,
  b.supplier_invoice_reference,
  b.bill_date,
  b.due_date,
  b.currency_code,
  b.exchange_rate,
  b.status,
  COALESCE(sum(li.line_total),0)::numeric(20,4) AS subtotal,
  b.discount_amount,
  b.tax_amount,
  (COALESCE(sum(li.line_total),0) - b.discount_amount + b.tax_amount)::numeric(20,4)
    AS total_amount
FROM public.supplier_bills b
LEFT JOIN public.supplier_bill_items li
  ON li.company_id = b.company_id AND li.bill_id = b.id
GROUP BY b.company_id,b.id;

ALTER TABLE public.supplier_bills ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.supplier_bill_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.supplier_bill_status_history ENABLE ROW LEVEL SECURITY;

INSERT INTO public.permissions(code,module,description) VALUES
  ('supplier_bills.read','supplier_bills','View supplier bills, bill details and status history'),
  ('supplier_bills.manage','supplier_bills','Create and maintain draft supplier bills')
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.role_permissions(role_id,permission_id)
SELECT r.id,p.id
FROM public.roles r
JOIN public.permissions p ON
  (p.code='supplier_bills.read' AND r.code IN ('owner','admin','accountant','procurement_officer','project_manager','viewer'))
  OR
  (p.code='supplier_bills.manage' AND r.code IN ('owner','admin','accountant'))
ON CONFLICT DO NOTHING;

CREATE POLICY supplier_bills_read ON public.supplier_bills
FOR SELECT TO authenticated
USING ((SELECT private.has_company_permission(company_id,'supplier_bills.read')));

CREATE POLICY supplier_bills_insert_draft ON public.supplier_bills
FOR INSERT TO authenticated
WITH CHECK (
  status='draft'
  AND created_by=(SELECT auth.uid())
  AND (SELECT private.has_company_permission(company_id,'supplier_bills.manage'))
);

CREATE POLICY supplier_bills_update_draft ON public.supplier_bills
FOR UPDATE TO authenticated
USING (
  status='draft'
  AND (SELECT private.has_company_permission(company_id,'supplier_bills.manage'))
)
WITH CHECK (
  status='draft'
  AND (SELECT private.has_company_permission(company_id,'supplier_bills.manage'))
);

CREATE POLICY supplier_bill_items_read ON public.supplier_bill_items
FOR SELECT TO authenticated
USING ((SELECT private.has_company_permission(company_id,'supplier_bills.read')));

CREATE POLICY supplier_bill_items_insert_draft ON public.supplier_bill_items
FOR INSERT TO authenticated
WITH CHECK (
  (SELECT private.has_company_permission(company_id,'supplier_bills.manage'))
  AND EXISTS (
    SELECT 1 FROM public.supplier_bills b
    WHERE b.company_id=supplier_bill_items.company_id
      AND b.id=supplier_bill_items.bill_id
      AND b.status='draft'
  )
);

CREATE POLICY supplier_bill_items_update_draft ON public.supplier_bill_items
FOR UPDATE TO authenticated
USING (
  (SELECT private.has_company_permission(company_id,'supplier_bills.manage'))
  AND EXISTS (
    SELECT 1 FROM public.supplier_bills b
    WHERE b.company_id=supplier_bill_items.company_id
      AND b.id=supplier_bill_items.bill_id
      AND b.status='draft'
  )
)
WITH CHECK (
  (SELECT private.has_company_permission(company_id,'supplier_bills.manage'))
  AND EXISTS (
    SELECT 1 FROM public.supplier_bills b
    WHERE b.company_id=supplier_bill_items.company_id
      AND b.id=supplier_bill_items.bill_id
      AND b.status='draft'
  )
);

CREATE POLICY supplier_bill_items_delete_draft ON public.supplier_bill_items
FOR DELETE TO authenticated
USING (
  (SELECT private.has_company_permission(company_id,'supplier_bills.manage'))
  AND EXISTS (
    SELECT 1 FROM public.supplier_bills b
    WHERE b.company_id=supplier_bill_items.company_id
      AND b.id=supplier_bill_items.bill_id
      AND b.status='draft'
  )
);

CREATE POLICY supplier_bill_history_read ON public.supplier_bill_status_history
FOR SELECT TO authenticated
USING ((SELECT private.has_company_permission(company_id,'supplier_bills.read')));

REVOKE ALL ON public.supplier_bills,public.supplier_bill_items,
  public.supplier_bill_status_history,public.supplier_bill_totals FROM anon,authenticated;
GRANT SELECT ON public.supplier_bills,public.supplier_bill_items,
  public.supplier_bill_status_history,public.supplier_bill_totals TO authenticated;

GRANT INSERT (
  company_id,supplier_party_id,supplier_invoice_reference,bill_date,due_date,
  currency_code,exchange_rate,discount_amount,tax_amount,notes
) ON public.supplier_bills TO authenticated;
GRANT UPDATE (
  supplier_party_id,supplier_invoice_reference,bill_date,due_date,
  currency_code,exchange_rate,discount_amount,tax_amount,notes
) ON public.supplier_bills TO authenticated;

GRANT INSERT (
  company_id,bill_id,line_number,description,unit,quantity,unit_rate,
  account_id,project_id,cost_code_id,cost_centre_id
) ON public.supplier_bill_items TO authenticated;
GRANT UPDATE (
  line_number,description,unit,quantity,unit_rate,
  account_id,project_id,cost_code_id,cost_centre_id
) ON public.supplier_bill_items TO authenticated;
GRANT DELETE ON public.supplier_bill_items TO authenticated;

REVOKE ALL ON public.supplier_bills,public.supplier_bill_items,
  public.supplier_bill_status_history,public.supplier_bill_totals FROM anon;

COMMENT ON TABLE public.supplier_bills IS
  'Company-scoped supplier bill drafts. Capture is non-posting; approval and accounts-payable recognition are separate controlled workflows.';
COMMENT ON TABLE public.supplier_bill_items IS
  'Supplier bill lines with four-decimal generated totals and expense/asset account plus optional project cost attribution.';
COMMENT ON TABLE public.supplier_bill_status_history IS
  'Append-only supplier bill lifecycle history.';
