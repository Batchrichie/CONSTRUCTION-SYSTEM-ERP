-- Phase 9.2: controlled supplier bill approval and accounts-payable posting.
-- Approval and journal posting occur atomically; no live database migration is run here.

ALTER TABLE public.supplier_bills
  ADD COLUMN approved_by uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
  ADD COLUMN approved_at timestamptz,
  ADD COLUMN posted_journal_entry_id uuid;

ALTER TABLE public.supplier_bills
  ADD CONSTRAINT supplier_bills_posted_journal_fk
    FOREIGN KEY (company_id,posted_journal_entry_id)
    REFERENCES public.journal_entries(company_id,id) ON DELETE RESTRICT,
  ADD CONSTRAINT supplier_bills_approval_metadata_check
    CHECK (
      (status='draft' AND approved_by IS NULL AND approved_at IS NULL AND posted_journal_entry_id IS NULL)
      OR (status='cancelled' AND posted_journal_entry_id IS NULL)
      OR (status IN ('approved','posted') AND approved_by IS NOT NULL AND approved_at IS NOT NULL)
    );

CREATE UNIQUE INDEX supplier_bills_posted_journal_unique
  ON public.supplier_bills(company_id,posted_journal_entry_id)
  WHERE posted_journal_entry_id IS NOT NULL;

INSERT INTO public.permissions(code,module,description) VALUES
  ('supplier_bills.approve','supplier_bills','Approve supplier bills and recognise trade payables')
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.role_permissions(role_id,permission_id)
SELECT r.id,p.id
FROM public.roles r
JOIN public.permissions p ON p.code='supplier_bills.approve'
WHERE r.code='accountant'
ON CONFLICT DO NOTHING;

CREATE OR REPLACE FUNCTION private.record_supplier_bill_status()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_note text;
BEGIN
  IF TG_OP='INSERT' THEN
    v_note := 'Supplier bill draft created';
    INSERT INTO public.supplier_bill_status_history(
      company_id,bill_id,from_status,to_status,note,changed_by
    ) VALUES(NEW.company_id,NEW.id,NULL,NEW.status,v_note,auth.uid());
  ELSIF NEW.status IS DISTINCT FROM OLD.status THEN
    v_note := CASE NEW.status
      WHEN 'approved' THEN 'Supplier bill approved'
      WHEN 'posted' THEN 'Supplier bill posted to the general ledger'
      WHEN 'cancelled' THEN 'Supplier bill cancelled'
      ELSE 'Supplier bill status changed'
    END;
    INSERT INTO public.supplier_bill_status_history(
      company_id,bill_id,from_status,to_status,note,changed_by
    ) VALUES(NEW.company_id,NEW.id,OLD.status,NEW.status,v_note,auth.uid());
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.record_supplier_bill_status()
  FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION private.approve_and_post_supplier_bill(
  p_company_id uuid,
  p_bill_id uuid
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_bill public.supplier_bills%ROWTYPE;
  v_company_currency char(3);
  v_period_id uuid;
  v_payables_account_id uuid;
  v_line_count integer;
  v_subtotal numeric(20,4);
  v_journal_id uuid;
  v_journal_number text;
  v_existing_hash text;
  v_request_hash text;
  v_lines jsonb;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication is required' USING errcode='28000';
  END IF;
  IF NOT private.has_company_permission(p_company_id,'supplier_bills.approve')
     OR NOT private.has_company_permission(p_company_id,'accounting.post') THEN
    RAISE EXCEPTION 'You do not have permission to approve supplier bills for this company'
      USING errcode='42501';
  END IF;

  SELECT * INTO v_bill
  FROM public.supplier_bills b
  WHERE b.company_id=p_company_id AND b.id=p_bill_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Supplier bill not found for this company' USING errcode='P0002';
  END IF;

  IF v_bill.status='posted' THEN
    SELECT j.journal_number INTO v_journal_number
    FROM public.journal_entries j
    WHERE j.company_id=p_company_id AND j.id=v_bill.posted_journal_entry_id
      AND j.status IN ('posted','reversed');
    IF v_journal_number IS NULL THEN
      RAISE EXCEPTION 'Posted supplier bill is missing its linked journal entry';
    END IF;
    RETURN v_journal_number;
  END IF;
  IF v_bill.status NOT IN ('draft','approved') THEN
    RAISE EXCEPTION 'Only draft or approved supplier bills can be posted' USING errcode='22023';
  END IF;

  SELECT c.base_currency INTO v_company_currency
  FROM public.companies c WHERE c.id=p_company_id;
  IF v_bill.currency_code<>v_company_currency THEN
    RAISE EXCEPTION 'Supplier bill currency must match the company base currency until foreign-currency payables are supported'
      USING errcode='22023';
  END IF;
  IF v_bill.tax_amount<>0 THEN
    RAISE EXCEPTION 'Tax-bearing supplier bills cannot be posted until effective-dated tax configuration and input-tax account mapping are available'
      USING errcode='22023';
  END IF;
  IF v_bill.discount_amount<>0 THEN
    RAISE EXCEPTION 'Supplier bill discounts cannot be posted until discount allocation rules are configured'
      USING errcode='22023';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.business_parties p
    WHERE p.company_id=p_company_id AND p.id=v_bill.supplier_party_id
      AND p.is_supplier AND p.status='active'
  ) THEN
    RAISE EXCEPTION 'Supplier must remain active in this company' USING errcode='23514';
  END IF;

  SELECT count(*)::integer,coalesce(sum(li.line_total),0)::numeric(20,4)
  INTO v_line_count,v_subtotal
  FROM public.supplier_bill_items li
  WHERE li.company_id=p_company_id AND li.bill_id=p_bill_id;
  IF v_line_count=0 OR v_subtotal<=0 THEN
    RAISE EXCEPTION 'Supplier bill must contain at least one priced line and a positive total' USING errcode='23514';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.supplier_bill_items li
    LEFT JOIN public.chart_of_accounts a
      ON a.company_id=li.company_id AND a.id=li.account_id
    WHERE li.company_id=p_company_id AND li.bill_id=p_bill_id
      AND (a.id IS NULL OR NOT a.is_active OR NOT a.is_postable
        OR a.is_control_account OR a.account_type NOT IN ('expense','asset'))
  ) THEN
    RAISE EXCEPTION 'Every bill line must use an active postable expense or non-control asset account'
      USING errcode='23514';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.supplier_bill_items li
    JOIN public.chart_of_accounts a
      ON a.company_id=li.company_id AND a.id=li.account_id
    WHERE li.company_id=p_company_id AND li.bill_id=p_bill_id
      AND a.account_type='expense'
      AND li.project_id IS NULL AND li.cost_centre_id IS NULL
  ) THEN
    RAISE EXCEPTION 'Every expense bill line must be allocated to a project or overhead cost centre'
      USING errcode='23514';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.supplier_bill_items li
    LEFT JOIN public.projects p
      ON p.company_id=li.company_id AND p.id=li.project_id
    WHERE li.company_id=p_company_id AND li.bill_id=p_bill_id
      AND li.project_id IS NOT NULL
      AND (p.id IS NULL OR p.status='cancelled')
  ) THEN
    RAISE EXCEPTION 'Supplier bill contains an invalid or cancelled project' USING errcode='23514';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.supplier_bill_items li
    LEFT JOIN public.cost_codes c
      ON c.company_id=li.company_id AND c.id=li.cost_code_id
    WHERE li.company_id=p_company_id AND li.bill_id=p_bill_id
      AND li.cost_code_id IS NOT NULL
      AND (c.id IS NULL OR NOT c.is_active)
  ) THEN
    RAISE EXCEPTION 'Supplier bill contains an inactive or invalid cost code' USING errcode='23514';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.supplier_bill_items li
    LEFT JOIN public.cost_centres c
      ON c.company_id=li.company_id AND c.id=li.cost_centre_id
    WHERE li.company_id=p_company_id AND li.bill_id=p_bill_id
      AND li.cost_centre_id IS NOT NULL
      AND (c.id IS NULL OR NOT c.is_active)
  ) THEN
    RAISE EXCEPTION 'Supplier bill contains an inactive or invalid cost centre' USING errcode='23514';
  END IF;

  SELECT p.id INTO v_period_id
  FROM public.accounting_periods p
  JOIN public.fiscal_years fy
    ON fy.company_id=p.company_id AND fy.id=p.fiscal_year_id
  WHERE p.company_id=p_company_id
    AND v_bill.bill_date BETWEEN p.start_date AND p.end_date
    AND p.status='open' AND fy.status='open'
  LIMIT 1;
  IF v_period_id IS NULL THEN
    RAISE EXCEPTION 'No open accounting period covers the supplier bill date';
  END IF;

  SELECT a.id INTO v_payables_account_id
  FROM public.chart_of_accounts a
  WHERE a.company_id=p_company_id AND a.account_code='2110'
    AND a.account_type='liability' AND a.account_subtype='trade_payables'
    AND a.is_control_account AND a.is_active AND a.is_postable;
  IF v_payables_account_id IS NULL THEN
    RAISE EXCEPTION 'Active Trade Payables control account (2110) is not configured';
  END IF;

  SELECT jsonb_agg(jsonb_build_object(
    'line_number',li.line_number,'description',li.description,
    'quantity',li.quantity,'unit_rate',li.unit_rate,'line_total',li.line_total,
    'account_id',li.account_id,'project_id',li.project_id,
    'cost_code_id',li.cost_code_id,'cost_centre_id',li.cost_centre_id
  ) ORDER BY li.line_number)
  INTO v_lines
  FROM public.supplier_bill_items li
  WHERE li.company_id=p_company_id AND li.bill_id=p_bill_id;

  v_request_hash := md5(jsonb_build_object(
    'bill_id',p_bill_id,'bill_number',v_bill.bill_number,
    'bill_date',v_bill.bill_date,'supplier_id',v_bill.supplier_party_id,
    'currency',v_bill.currency_code,'subtotal',v_subtotal,
    'payables_account',v_payables_account_id,'lines',v_lines
  )::text);

  SELECT j.id,j.request_hash,j.journal_number
  INTO v_journal_id,v_existing_hash,v_journal_number
  FROM public.journal_entries j
  WHERE j.company_id=p_company_id
    AND j.idempotency_key='supplier-bill-post:'||p_bill_id::text;

  IF v_journal_id IS NOT NULL THEN
    IF v_existing_hash IS DISTINCT FROM v_request_hash THEN
      RAISE EXCEPTION 'Supplier bill posting idempotency key conflicts with a different journal payload'
        USING errcode='23505';
    END IF;
    IF v_journal_number IS NULL THEN
      v_journal_number := private.post_journal_entry(v_journal_id);
    END IF;
  ELSE
    INSERT INTO public.journal_entries(
      company_id,fiscal_period_id,journal_date,description,reference,
      source_module,source_type,source_id,currency_code,exchange_rate,
      total_debit,total_credit,status,idempotency_key,request_hash,created_by
    ) VALUES (
      p_company_id,v_period_id,v_bill.bill_date,
      'Supplier bill '||v_bill.bill_number,
      coalesce(v_bill.supplier_invoice_reference,v_bill.bill_number),
      'supplier_bills','supplier_bill_posting',p_bill_id,
      v_bill.currency_code,1,v_subtotal,v_subtotal,'draft',
      'supplier-bill-post:'||p_bill_id::text,v_request_hash,v_user_id
    ) RETURNING id INTO v_journal_id;

    INSERT INTO public.journal_lines(
      company_id,journal_entry_id,account_id,line_number,description,debit,credit
    )
    SELECT p_company_id,v_journal_id,li.account_id,li.line_number,
      left(li.description||' - '||v_bill.bill_number,500),li.line_total,0
    FROM public.supplier_bill_items li
    WHERE li.company_id=p_company_id AND li.bill_id=p_bill_id
    ORDER BY li.line_number;

    INSERT INTO public.journal_lines(
      company_id,journal_entry_id,account_id,line_number,description,debit,credit
    ) VALUES (
      p_company_id,v_journal_id,v_payables_account_id,v_line_count+1,
      'Trade Payables - '||v_bill.bill_number,0,v_subtotal
    );

  END IF;

  IF v_journal_number IS NULL THEN
    INSERT INTO public.journal_line_cost_allocations(
      company_id,journal_line_id,attribution_scope,project_id,cost_code_id,
      cost_centre_id,allocation_side,amount,description,created_by
    )
    SELECT
      p_company_id,jl.id,
      CASE WHEN li.project_id IS NOT NULL THEN 'project' ELSE 'overhead' END,
      li.project_id,li.cost_code_id,li.cost_centre_id,'debit',
      li.line_total,
      'Supplier bill '||v_bill.bill_number||' - '||li.description,
      v_user_id
    FROM public.supplier_bill_items li
    JOIN public.chart_of_accounts a
      ON a.company_id=li.company_id AND a.id=li.account_id
    JOIN public.journal_lines jl
      ON jl.company_id=li.company_id
     AND jl.journal_entry_id=v_journal_id
     AND jl.line_number=li.line_number
    WHERE li.company_id=p_company_id AND li.bill_id=p_bill_id
      AND a.account_type='expense' AND li.line_total>0;

    v_journal_number := private.post_journal_entry(v_journal_id);
  END IF;

  IF v_bill.status='draft' THEN
    UPDATE public.supplier_bills
    SET status='approved',approved_by=v_user_id,approved_at=now(),updated_at=now()
    WHERE company_id=p_company_id AND id=p_bill_id AND status='draft';
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Supplier bill status changed while approval was being recorded';
    END IF;
  END IF;

  UPDATE public.supplier_bills
  SET status='posted',posted_journal_entry_id=v_journal_id,updated_at=now()
  WHERE company_id=p_company_id AND id=p_bill_id AND status='approved';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Supplier bill status changed while posting was being recorded';
  END IF;

  INSERT INTO public.audit_logs(
    company_id,actor_user_id,action,entity_table,entity_id,old_values,new_values
  ) VALUES (
    p_company_id,v_user_id,'supplier_bill.approved_and_posted',
    'supplier_bills',p_bill_id::text,
    jsonb_build_object('status',v_bill.status),
    jsonb_build_object('status','posted','journal_entry_id',v_journal_id,
      'journal_number',v_journal_number,'total',v_subtotal,'currency',v_bill.currency_code)
  );

  RETURN v_journal_number;
END;
$$;

REVOKE ALL ON FUNCTION private.approve_and_post_supplier_bill(uuid,uuid)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION private.approve_and_post_supplier_bill(uuid,uuid)
  TO authenticated;

CREATE OR REPLACE FUNCTION public.approve_and_post_supplier_bill(
  p_company_id uuid,
  p_bill_id uuid
)
RETURNS text
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT private.approve_and_post_supplier_bill(p_company_id,p_bill_id);
$$;

REVOKE ALL ON FUNCTION public.approve_and_post_supplier_bill(uuid,uuid)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.approve_and_post_supplier_bill(uuid,uuid)
  TO authenticated;

COMMENT ON FUNCTION public.approve_and_post_supplier_bill(uuid,uuid) IS
  'Approves and posts a supplier bill atomically, debiting classified expense/asset lines and crediting Trade Payables. Tax, discounts and foreign currency remain blocked pending configuration.';
